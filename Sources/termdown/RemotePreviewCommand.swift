import Foundation
import TermDownCore

/// `termdown remote-preview --id <id> --server <label> --endpoint <url> --session <session> --anchor <block>
/// --file <path> [--notice <text>] [--deadline <uptime>]`: the long-lived process behind one preview of a file on another Rex server. It
/// mirrors the file, runs `termdown view` on a pty and relays the pty to the helper in a pane beside `--anchor`.
/// `termdown open --server` starts it detached and reads `ready` or `error <message>` from its fd 3. Not for people to
/// run, so it is left out of the usage text.
enum RemotePreviewCommand {
  static let command = "remote-preview"
  static let usage =
    "usage: termdown remote-preview --id <id> --server <label> --endpoint <url> --session <session>"
    + " --anchor <block> --file <path> [--notice <text>] [--deadline <uptime>]"

  static func run(_ arguments: [String]) -> Never {
    signal(SIGPIPE, SIG_IGN)
    _ = fcntl(RemotePreview.readyDescriptor, F_SETFD, FD_CLOEXEC)
    var options: [String: String] = [:]
    var index = 0
    while index + 1 < arguments.count, arguments[index].hasPrefix("--") {
      options[String(arguments[index].dropFirst(2))] = arguments[index + 1]
      index += 2
    }
    let required = ["id", "server", "endpoint", "session", "anchor", "file"]
    guard index == arguments.count, required.allSatisfy({ !(options[$0] ?? "").isEmpty }),
      Set(options.keys).isSubset(of: Set(required + ["notice", "deadline"])),
      options["deadline"].map({ TimeInterval($0) != nil }) ?? true,
      options["id"]!.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") })
    else {
      RemotePreview.writeReady("error \(usage)")
      fail(usage, status: 64)
    }
    guard let rex = OpenCommand.rexExecutable() else {
      RemotePreview.writeReady("error termdown: rex was not found")
      exit(1)
    }
    let preview = RemotePreview(options: options, rex: rex)
    RemotePreview.current = preview
    atexit { RemotePreview.current?.teardown() }
    signals = ExitSignals { _ in preview.interrupt() }
    preview.start()
  }

  nonisolated(unsafe) private static var signals: ExitSignals?
}

/// One remote preview: its listener, forward, relay pane, mirror, viewer and pump, and their teardown.
final class RemotePreview: @unchecked Sendable {
  static let readyDescriptor: Int32 = 3
  nonisolated(unsafe) static var current: RemotePreview?
  nonisolated(unsafe) private static var readySent = false
  private static let readyLock = NSLock()

  private struct Failure: Error, CustomStringConvertible { let description: String }

  private let id: String, label: String, session: String, anchor: String, file: String, notice: String?
  private let rex: String
  private let server: RexServer
  private let runner = ProcessRunner(timeout: 10)
  /// Everything before the readiness line ends by `--deadline`, which `open` sets just before it stops waiting, so a
  /// failure reaches the person as termdown's message. Counted from when the process starts, never more than 11 s; it
  /// no longer applies once `ready` is written.
  private let budget: RemoteBudget
  /// `runner` capped by `budget`, for the calls made before `ready`.
  private let setup: ProcessRunning
  private let paths = currentPaths()
  private let log: ViewerLog
  private let mirror: RemoteMirror
  private let helpers: HelperSession
  private let sync: RemoteMirrorSync

  private let lock = NSLock()
  private let teardownLock = NSLock()
  private var tornDown = false
  private var cancelled = false
  private var listener: RelayListener?
  private var record: RemotePreviewRecord
  private var termdownSession: String?
  /// The local folder the token was staged in; `installIfNeeded` removes it, unless the process ends mid-copy.
  private var staging: URL?
  private var forward: RexForward?
  private var relay: RelayPane?
  private var socket: Int32 = -1
  private var master: Int32 = -1
  private var viewerPID: pid_t?
  private var viewerReaped = false
  private var pump: RelayPump?
  private var pumpRunning = false

  /// The serial queue `sync` runs on, so `rex cp` never stalls the pump.
  private let work = DispatchQueue(label: "termdown.remote-preview.mirror")
  private var mirrorClosed = false

  init(options: [String: String], rex: String) {
    id = options["id"]!
    label = options["server"]!
    session = options["session"]!
    anchor = options["anchor"]!
    file = options["file"]!
    notice = options["notice"]
    budget = RemoteOpen.Clock.previewBudget(deadline: options["deadline"].flatMap { TimeInterval($0) })
    self.rex = rex
    server = RexServer(
      label: label, endpoint: options["endpoint"]!, instanceID: "", hostID: nil,
      apiRevision: RexServer.minimumAPIRevision, isLocal: false)
    log = ViewerLog(url: paths.viewerLog)
    mirror = RemoteMirror(root: paths.mirrorRoot, id: id)
    helpers = HelperSession(rex: rex, server: server, runner: runner)
    setup = budget.capping(runner)
    sync = RemoteMirrorSync(rex: rex, server: server, mirror: mirror, document: file, runner: runner)
    record = RemotePreviewRecord(
      id: id, pid: getpid(), started: Int(Date().timeIntervalSince1970), server: label, endpoint: server.endpoint,
      session: session, anchor: anchor, relay: nil, file: file, forward: nil, viewerPID: nil,
      mirror: mirror.directory.path)
    let (log, id) = (log, id)
    sync.log = { log.write("remote-preview \(id): \($0)") }
  }

  // MARK: - The sequence

  func start() -> Never {
    RemotePreviewRecord.sweepDeadMirrors(records: paths.remoteRecordsDirectory, mirrorRoot: paths.mirrorRoot)
    do {
      // `rex cp` takes the remote path as an argument; a control character in it cannot be copied faithfully.
      if file.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) {
        throw Failure(description: "termdown: the path of the file on \(label) has a control character in it")
      }
      try mirror.create()
      try record.save(in: paths.remoteRecordsDirectory)
      let listener = try RelayListener(host: label)
      lock.withLock { self.listener = listener }
      try checkpoint()
      let forward = try startForward(localPort: listener.port)
      try checkpoint()
      let token = RemoteProbe.newToken()
      try RemoteHelper.installIfNeeded(
        rex: rex, server: server, anchor: anchor, session: session, runner: setup, token: token, id: id,
        staged: { [self] staging in lock.withLock { self.staging = staging } })
      try checkpoint()
      let relay = try split(remotePort: forward.remotePort)
      try checkpoint()
      let accepted = try accept(listener, relay: relay, token: token)
      lock.withLock { socket = accepted.socket }
      try checkpoint()
      try mirrorDocument(accepted.hello)
      try checkpoint()
      try startViewer(accepted.hello, relay: relay.block)
      try checkpoint()
      // Under the lock `interrupt` reads, so a signal either cancels setup or finds the preview ready.
      try lock.withLock {
        if cancelled { throw Failure(description: stoppedMessage) }
        Self.writeReady("ready")
      }
    } catch {
      // A step cut short by the spent budget (the forward's port wait, for one) reports the budget, not the step.
      let message = error is RemoteBudget.Spent || (error is RexForwardError && budget.isSpent) ? outOfTime : "\(error)"
      Self.writeReady("error " + (message.hasPrefix("termdown:") ? message : "termdown: \(message)"))
      teardown()
      exit(1)
    }
    let end = runPump()
    log.write("remote-preview \(id): ended (\(end))")
    teardown()
    exit(0)
  }

  private var stoppedMessage: String { "termdown: the preview of a file on \(label) was stopped before it was ready" }

  private var outOfTime: String {
    RemoteProbeError.outOfTime(host: label, after: budget.total).description
  }

  /// Between setup steps: a stop signal or a spent budget ends setup through the normal error path, so whatever the
  /// last step made is already stored for the teardown.
  private func checkpoint() throws {
    if lock.withLock({ cancelled }) { throw Failure(description: stoppedMessage) }
    if budget.isSpent { throw Failure(description: outOfTime) }
  }

  private func startForward(localPort: Int) throws -> RexForward {
    let helperSession: String
    do {
      helperSession = try HelperSession(rex: rex, server: server, runner: setup).ensure()
    } catch let spent as RemoteBudget.Spent {
      throw spent
    } catch {
      throw Failure(description: "termdown: could not open a tunnel to \(label): \(error)")
    }
    lock.withLock { termdownSession = helperSession }
    try checkpoint()
    let forward = try RexForward.start(
      rex: rex, server: server, session: helperSession, localPort: localPort,
      timeout: budget.cap(RelayProtocol.forwardDeadline), runner: setup, cleanup: runner,
      spawned: { [self] pid in
        // Recorded before the port wait, so `doctor` finds the child and its session if this process dies there.
        updateRecord {
          $0.forward = .init(id: nil, port: nil, pid: pid, session: helperSession, localPort: localPort)
        }
      })
    lock.withLock { self.forward = forward }
    forward.identify(runner: setup)
    updateRecord {
      $0.forward = .init(
        id: forward.id, port: forward.remotePort, pid: forward.pid, session: helperSession, localPort: localPort)
    }
    return forward
  }

  private func split(remotePort: Int) throws -> RelayPane {
    let launch = RemoteHelper.launchCommand(
      mode: "relay", arguments: ["--id", id, "--port", String(remotePort), "--file", file])
    let arguments = server.rexArguments(
      [
        "run", "-s", session, "-b", anchor, "--split", "right", "--ratio", "45", "--label", "termdown",
        "--focus=false", "--json", "--",
      ] + launch)
    let result = try setup.run(rex, arguments)
    let object = (try? JSONSerialization.jsonObject(with: result.stdout)) as? [String: Any]
    guard result.status == 0,
      let block = (object?["block_ids"] as? [String])?.first ?? object?["block_id"] as? String
    else {
      let said = String(decoding: result.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
      throw Failure(
        description: "termdown: could not open the preview pane on \(label)" + (said.isEmpty ? "" : ": \(said)"))
    }
    let pane = RelayPane(rex: rex, server: server, session: session, block: block, runner: runner)
    lock.withLock { relay = pane }
    updateRecord { $0.relay = block }
    return pane
  }

  /// Accepts until the helper passes the handshake, while a watcher checks every 2 s that the relay pane is still
  /// there and its helper still running; when it is not, the accept is cancelled with the pane's last line.
  private func accept(_ listener: RelayListener, relay: RelayPane, token: String) throws -> RelayListener.Accepted {
    final class Watch: @unchecked Sendable {
      let lock = NSLock()
      var done = false
      var lastLine: String?
    }
    let watch = Watch()
    Thread {
      if case .ended(let line) = relay.waitForEnd(interval: 2, isDone: { watch.lock.withLock { watch.done } }) {
        watch.lock.withLock { watch.lastLine = line }
        listener.cancel()
      }
    }.start()
    defer { watch.lock.withLock { watch.done = true } }
    do {
      return try listener.accept(
        expecting: RelayExpectation(id: id, role: "relay", token: token),
        deadline: budget.cap(RelayProtocol.previewAcceptDeadline),
        log: { [self] in
          log.write(
            "remote-preview \(id): " + $0.replacingOccurrences(of: "connection (", with: "connection from \(label) ("))
        })
    } catch let failure as RelayListener.AcceptFailure {
      try checkpoint()
      throw Failure(
        description: RemotePreviewRecord.acceptFailureMessage(
          failure, host: label, lastLine: watch.lock.withLock { watch.lastLine },
          protocolSeen: listener.refusedProtocol))
    }
  }

  private func mirrorDocument(_ hello: RelayHello) throws {
    if hello.file?.exists == false { throw Failure(description: "termdown: no such file on \(label): \(file)") }
    let first = RemoteMirrorSync(rex: rex, server: server, mirror: mirror, document: file, runner: setup)
    if let message = first.pullDocument() {
      if budget.isSpent { throw Failure(description: outOfTime) }
      throw Failure(description: "termdown: could not copy \(file) from \(label): \(message)")
    }
    work.sync { sync.begin(stamp: hello.file) }
  }

  private func startViewer(_ hello: RelayHello, relay: String) throws {
    var size = winsize(
      ws_row: UInt16(clamping: hello.rows ?? 24), ws_col: UInt16(clamping: hello.cols ?? 80),
      ws_xpixel: UInt16(clamping: hello.xpx ?? 0), ws_ypixel: UInt16(clamping: hello.ypx ?? 0))
    var master: Int32 = -1
    var slave: Int32 = -1
    guard openpty(&master, &slave, nil, nil, &size) == 0 else {
      throw Failure(description: "termdown: could not open a pty: \(String(cString: strerror(errno)))")
    }
    _ = fcntl(master, F_SETFD, FD_CLOEXEC)
    lock.withLock { self.master = master }
    defer { close(slave) }

    var environment = ProcessInfo.processInfo.environment.filter {
      !$0.key.hasPrefix("REX_") && !$0.key.hasPrefix("SSH_")
    }
    environment["REX_SERVER"] = server.endpoint
    environment["REX_SESSION"] = session
    environment["REX_BLOCK"] = relay
    environment["TERM"] = hello.term ?? "xterm-256color"
    environment["TERMDOWN_TRANSPORT"] = "direct"
    var arguments = [
      ownExecutable().path, "view", "--theme-source-block", anchor, "--opener-block", anchor, "--remote-host", label,
      "--remote-path", file,
    ]
    if let notice { arguments += ["--notice", notice] }
    arguments.append(mirror.localPath(forRemote: file).path)
    guard let pid = Self.spawn(arguments, environment: environment.map { "\($0.key)=\($0.value)" }, tty: slave)
    else { throw Failure(description: "termdown: could not start the viewer") }
    lock.withLock { viewerPID = pid }
    updateRecord { $0.viewerPID = pid }
  }

  /// Starts `arguments` in a session of its own with `tty` as its stdio, default signal handling, and no other
  /// descriptor of this process.
  private static func spawn(_ arguments: [String], environment: [String], tty: Int32) -> pid_t? {
    var attributes: posix_spawnattr_t?
    posix_spawnattr_init(&attributes)
    defer { posix_spawnattr_destroy(&attributes) }
    posix_spawnattr_setflags(
      &attributes,
      Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
    var defaults = sigset_t()
    sigemptyset(&defaults)
    for signalNumber in [SIGTERM, SIGINT, SIGHUP, SIGPIPE] { sigaddset(&defaults, signalNumber) }
    posix_spawnattr_setsigdefault(&attributes, &defaults)
    var empty = sigset_t()
    sigemptyset(&empty)
    posix_spawnattr_setsigmask(&attributes, &empty)
    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    for descriptor in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] {
      posix_spawn_file_actions_adddup2(&actions, tty, descriptor)
    }
    let argv = arguments.map { strdup($0) } + [nil]
    let envp = environment.map { strdup($0) } + [nil]
    defer { for pointer in argv + envp { free(pointer) } }
    var pid: pid_t = 0
    guard posix_spawn(&pid, arguments[0], &actions, &attributes, argv, envp) == 0 else { return nil }
    return pid
  }

  private func runPump() -> RelayPump.End {
    let (socket, master) = lock.withLock { (self.socket, self.master) }
    let pump = RelayPump(socket: socket, pty: master)
    pump.onControl = { [self] control in
      switch control {
      case .resize(let rows, let cols, let xpx, let ypx): resize(rows: rows, cols: cols, xpx: xpx, ypx: ypx)
      case .changed, .gone: work.async { self.apply(control) }
      default: break  // `bye` ends `run`, which reports it.
      }
    }
    pump.send(.watch(paths: work.sync { sync.watchPaths }))
    lock.withLock {
      self.pump = pump
      pumpRunning = true
    }
    // Ends the pump when the viewer exits without closing the pty (a child holding it) or the forward child dies.
    Thread { [self] in
      while lock.withLock({ pumpRunning }) {
        Thread.sleep(forTimeInterval: 1)
        // Reaped only while the pump runs, so the teardown's own wait never races this one.
        let viewerGone = lock.withLock { () -> Bool in
          guard pumpRunning, let pid = viewerPID, !viewerReaped, waitpid(pid, nil, WNOHANG) == pid else {
            return viewerReaped
          }
          viewerReaped = true
          return true
        }
        let forwardGone = lock.withLock { forward.map { kill($0.pid, 0) != 0 && errno == ESRCH } ?? false }
        if viewerGone || forwardGone { pump.stop(bye: "closed", message: nil) }
      }
    }.start()
    let end = pump.run()
    lock.withLock { pumpRunning = false }
    return end
  }

  // MARK: - Control messages

  private func resize(rows: Int, cols: Int, xpx: Int, ypx: Int) {
    lock.withLock {
      guard master >= 0, let pid = viewerPID, !viewerReaped else { return }
      var size = winsize(
        ws_row: UInt16(clamping: rows), ws_col: UInt16(clamping: cols), ws_xpixel: UInt16(clamping: xpx),
        ws_ypixel: UInt16(clamping: ypx))
      _ = ioctl(master, TIOCSWINSZ, &size)
      kill(pid, SIGWINCH)
    }
  }

  /// Runs on `work`.
  private func apply(_ control: RelayControl) {
    guard !mirrorClosed else { return }
    let (relay, pump) = lock.withLock { (self.relay?.block ?? "", self.pump) }
    let socketPath = paths.viewerSocket(block: relay)
    for effect in sync.handle(control) {
      switch effect {
      case .watch(let paths): pump?.send(.watch(paths: paths))
      case .notice(let text): _ = ViewerSocketClient.sendNotice(text, to: socketPath)
      case .clearNotice: _ = ViewerSocketClient.clearNotice(to: socketPath)
      case .schedulePull:
        // Images the helper reports together arrive within one read; pull them as one batch.
        work.asyncAfter(deadline: .now() + 0.1) { [self] in
          if !mirrorClosed { sync.pullPending() }
        }
      }
    }
  }

  // MARK: - Ending

  private func updateRecord(_ change: (inout RemotePreviewRecord) -> Void) {
    let snapshot = lock.withLock { () -> RemotePreviewRecord in
      change(&record)
      return record
    }
    do {
      try snapshot.save(in: paths.remoteRecordsDirectory)
    } catch {
      log.write("remote-preview \(id): could not save its record: \(error)")
    }
  }

  /// Writes the one readiness line for `termdown open` and closes fd 3. Later calls do nothing.
  static func writeReady(_ line: String) {
    readyLock.lock()
    defer { readyLock.unlock() }
    guard !readySent else { return }
    readySent = true
    guard fcntl(readyDescriptor, F_GETFD) != -1 else { return }
    // `termdown open` reads exactly one line.
    let oneLine = line.split(whereSeparator: \.isNewline).joined(separator: " ")
    let data = Data((oneLine + "\n").utf8)
    data.withUnsafeBytes { _ = write(readyDescriptor, $0.baseAddress, $0.count) }
    close(readyDescriptor)
  }

  private static var isReady: Bool { readyLock.withLock { readySent } }

  /// SIGTERM, SIGINT or SIGHUP, once. Before the readiness line it only cancels: the main thread notices at its next
  /// step and takes the error path, so nothing a step was making is missed. After it, the full teardown runs here.
  func interrupt() {
    let wasReady = lock.withLock { () -> Bool in
      if Self.isReady { return true }
      cancelled = true
      return false
    }
    guard wasReady else {
      lock.withLock { listener }?.cancel()
      return
    }
    lock.withLock { pump }?.stop(bye: "closed", message: nil)
    teardown()
    _exit(0)
  }

  /// Undoes everything, once; a second call waits for the first to finish. Safe whatever stage was reached.
  func teardown() {
    teardownLock.lock()
    defer { teardownLock.unlock() }
    guard !tornDown else { return }
    tornDown = true
    Self.writeReady("error termdown: the preview ended before it was ready")
    let (pump, socket, master, viewer, forward, helperSession, relay, staging) = lock.withLock {
      (
        self.pump, self.socket, self.master, viewerReaped ? nil : viewerPID, self.forward, termdownSession,
        self.relay, self.staging
      )
    }

    pump?.stop(bye: "closed", message: nil)
    if socket >= 0 { close(socket) }
    if master >= 0 { close(master) }
    if let viewer { stopViewer(viewer) }
    if let relay { closeRelay(relay, waitForHelper: pump != nil) }
    // The spec's teardown: 2 s after SIGINT, then SIGKILL and a `forward close`.
    forward?.stop(runner: runner, interruptWait: 2, killWait: 1)
    if let helperSession, !helpers.releaseIfIdle(helperSession, ignoring: nil) {
      log.write("remote-preview \(id): could not confirm the termdown session on \(label) was idle; left it in place")
    }
    if let staging { try? FileManager.default.removeItem(at: staging) }
    work.sync { mirrorClosed = true }  // waits for a pull in progress
    mirror.remove()
    record.remove(in: paths.remoteRecordsDirectory)
  }

  private func stopViewer(_ pid: pid_t) {
    kill(pid, SIGTERM)
    for _ in 0..<20 {
      let waited = waitpid(pid, nil, WNOHANG)
      if waited == pid || (waited < 0 && errno == ECHILD) { return }
      Thread.sleep(forTimeInterval: 0.1)
    }
    kill(pid, SIGKILL)
    _ = waitpid(pid, nil, 0)
  }

  /// After a `bye` the helper exits and its pane closes by itself; it gets up to 2 s before the pane is closed here.
  private func closeRelay(_ relay: RelayPane, waitForHelper: Bool) {
    if waitForHelper {
      let end = ProcessInfo.processInfo.systemUptime + 2
      while ProcessInfo.processInfo.systemUptime < end {
        if relay.state() == .gone { return }
        Thread.sleep(forTimeInterval: 0.25)
      }
    }
    relay.close()
  }
}
