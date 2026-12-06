import Foundation
import TermDownCore

struct OpenFailure: Error, CustomStringConvertible {
  let description: String
}

enum OpenCommand {
  static func run(_ arguments: OpenArguments) -> Never {
    do {
      // A `--server` that turns out to be this Mac's own server takes the ordinary local path below.
      if arguments.server != nil, try openRemote(arguments, notice: nil) { exit(0) }
      let local = OpenArguments(file: arguments.file, choice: arguments.choice)
      let prepared = try prepare(arguments.server == nil ? arguments : local)
      _ = try OpenLock.holding(prepared.paths.openLock) { try open(prepared, requiresBlock: false) }
      exit(0)
    } catch {
      fail("\(error)", status: 1)
    }
  }

  /// The labels `rex hosts` lists, for reading `HOST:PATH`; empty when they cannot be read.
  static func knownHosts() -> [String] {
    guard let rex = rexExecutable(), let result = try? ProcessRunner(timeout: 5).run(rex, ["hosts", "--json"]),
      result.status == 0
    else { return [] }
    return RexServerLocator.candidateLabels(hostsJSON: result.stdout)
  }

  /// The hosts to match `HOST:PATH` against: read only when an argument has a colon.
  static func knownHosts(for arguments: [String]) -> [String] {
    arguments.contains { $0.contains(":") } ? knownHosts() : []
  }

  struct Prepared {
    var arguments: OpenArguments
    var file: URL
    var runner: ProcessRunner
    var paths: SupportPaths
    var config: Config?
    var rex: String
    var termDown: String
    var viewerIsCurrent: Bool
    var target: PaneTarget
  }

  static func prepare(_ arguments: OpenArguments) throws -> Prepared {
    guard let file = validatedMarkdownFile(arguments.file) else {
      throw OpenFailure(description: "not a Markdown, PDF or HTML file: \(arguments.file)")
    }
    let runner = ProcessRunner()
    let paths = currentPaths()
    let config = try? ConfigStore.load(paths)
    guard let rex = config?.rexPath ?? locateExecutable("rex") else { throw OpenFailure(description: "rex not found") }
    let termDown = config?.termdownPath ?? ownExecutable().path
    let viewerIsCurrent = isSameExecutable(termDown, ownExecutable().path)

    let environment = ProcessInfo.processInfo.environment
    let caller = CallerPane.locate(environment: environment, runner: runner, rex: rex)
    let target = try openTarget(
      environment: caller?.environment(environment) ?? environment,
      inspectBlock: { try? rexJSON(runner, rex, ["block", "inspect", $0, "--json"]) },
      focusedTarget: { try focusedTarget(runner, rex) })
    return Prepared(
      arguments: arguments, file: file, runner: runner, paths: paths, config: config, rex: rex, termDown: termDown,
      viewerIsCurrent: viewerIsCurrent, target: target)
  }

  static func open(_ prepared: Prepared, requiresBlock: Bool) throws -> String? {
    let (file, runner, paths, rex, target) = (
      prepared.file, prepared.runner, prepared.paths, prepared.rex, prepared.target
    )
    var previews: [PreviewPane] = []
    if let window = target.window {
      let blocks = try rexJSON(runner, rex, ["block", "ls", "-s", target.session, "--json"])
      previews = reachablePreviews(previewBlocks(blockListJSON: blocks, window: window)) {
        ViewerSocketClient.query(paths.viewerSocket(block: $0))
      }
    }
    let knownPreviews =
      requiresBlock
      ? previewBlockIDs(
        blockListJSON: (try? rexJSON(runner, rex, ["block", "ls", "-s", target.session, "--json"])) ?? Data())
      : []

    let origin =
      prepared.viewerIsCurrent ? ViewerOrigin(themeSourceBlock: target.block, opener: target.block) : ViewerOrigin()
    let outcome = resolveOpen(
      target: target, file: file, previews: previews,
      policy: prepared.arguments.policy(prepared.config?.previewMode ?? .perFile)
    ) { ViewerSocketClient.send(path: $1, to: paths.viewerSocket(block: $0)) }
    var runJSON: Data?
    switch outcome {
    case .reused:
      break
    case .split(let placement):
      runJSON = try rexJSON(
        runner, rex,
        splitArguments(placement: placement, file: file, termDown: prepared.termDown, origin: origin))
    case .newTab(let session):
      runJSON = try rexJSON(
        runner, rex, tabArguments(session: session, file: file, termDown: prepared.termDown, origin: origin))
    }
    guard requiresBlock else { return nil }
    return openedPreviewBlock(outcome: outcome, runJSON: runJSON, knownPreviews: knownPreviews) {
      try? rexJSON(runner, rex, ["block", "ls", "-s", target.session, "--json"])
    }
  }

  /// The rex executable, from the config or the PATH.
  static func rexExecutable() -> String? {
    (try? ConfigStore.load(currentPaths()))?.rexPath ?? locateExecutable("rex")
  }

  /// The previews in the caller's own tab (its live pane's window), or nil when that tab cannot be read. Only this tab
  /// counts: a preview elsewhere is never the one beside the caller.
  static func callerTabPreviews(callerBlock: String?) -> [PreviewPane]? {
    guard let block = callerBlock, !block.isEmpty else { return nil }
    let runner = ProcessRunner()
    let paths = currentPaths()
    guard let rex = rexExecutable(),
      let inspect = try? rexJSON(runner, rex, ["block", "inspect", block, "--json"]),
      let target = callerTarget(blockInspectJSON: inspect), let window = target.window,
      let blocks = try? rexJSON(runner, rex, ["block", "ls", "-s", target.session, "--json"])
    else { return nil }
    return reachablePreviews(previewBlocks(blockListJSON: blocks, window: window)) {
      ViewerSocketClient.query(paths.viewerSocket(block: $0))
    }
  }

  private static func focusedTarget(_ runner: ProcessRunning, _ rex: String) throws -> PaneTarget {
    let clients = try rexJSON(runner, rex, ["client", "ls", "--json"])
    let sessions = try rexJSON(runner, rex, ["ls", "--json"])
    guard
      let session = selectSession(
        lastFocused: readLastFocusedSession(), clientListJSON: clients, sessionListJSON: sessions)
    else { fail("no Rex session found", status: 1) }
    let inspect = try rexJSON(runner, rex, ["session", "inspect", session, "--json"])
    return resolveTarget(sessionInspectJSON: inspect, session: session)
  }

  private static func validatedMarkdownFile(_ argument: String) -> URL? {
    let url = URL(fileURLWithPath: argument).standardizedFileURL
    let shown =
      ["md", "markdown"].contains(url.pathExtension.lowercased()) || [.pdf, .html].contains(DocumentKind(url: url))
    guard shown else {
      return nil
    }
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
      !isDirectory.boolValue
    else { return nil }
    return url
  }

  private struct RexFailure: Error, CustomStringConvertible {
    let description: String
  }

  private static func rexJSON(_ runner: ProcessRunning, _ rex: String, _ arguments: [String]) throws
    -> Data
  {
    let result = try runner.run(rex, arguments)
    guard result.status == 0 else {
      let message = String(decoding: result.stderr, as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      throw RexFailure(description: message.isEmpty ? "rex exited with \(result.status)" : message)
    }
    return result.stdout
  }
}

// MARK: - Files on another Rex server

extension OpenCommand {
  /// Opens `arguments.file`, a path on the Rex server `arguments.server`, in a preview beside the named pane.
  /// Returns false, having done nothing, when that server is this Mac's own: the caller then takes the ordinary
  /// local path. `notice` is shown in the preview's bar.
  @discardableResult
  static func openRemote(_ arguments: OpenArguments, notice: String?) throws -> Bool {
    guard let label = arguments.server, !label.isEmpty else { return false }
    guard let rex = rexExecutable() else { throw OpenFailure(description: "termdown: rex not found") }
    let paths = currentPaths()
    // One clock for the whole command (`RemoteOpen.Clock`): the work, then the release, then the last checks before
    // the spawn, then `remote-preview`'s setup, all end before the Lua action's limit.
    let clock = RemoteOpen.Clock()
    var budget = clock.work
    let plain = ProcessRunner(timeout: 10)
    var runner = budget.capping(plain)
    func friendly(_ error: Error) -> Error {
      if error is RemoteBudget.Spent || budget.isSpent {
        return OpenFailure(description: RemoteProbeError.outOfTime(host: label, after: budget.total).description)
      }
      return error
    }

    let server: RexServer
    do {
      server = try RexServerLocator(
        rex: rex, runner: runner, cache: paths.serverCache, lock: paths.serverCacheLock
      ).identify(label: label)
    } catch {
      throw friendly(error)
    }
    if server.isLocal {
      if let note = RemoteOpen.localFallbackNote(host: label, block: arguments.block, session: arguments.session) {
        FileHandle.standardError.write(Data((note + "\n").utf8))
      }
      return false
    }

    /// The output of a `rex` call on the server; nil when it fails.
    func remote(_ rest: [String]) throws -> Data? {
      do {
        let result = try runner.run(rex, server.rexArguments(rest))
        return result.status == 0 ? result.stdout : nil
      } catch {
        throw friendly(error)
      }
    }

    // The pane to open beside.
    let anchor: PaneTarget
    if let block = arguments.block {
      let query = jsonString(block)
      let resolved = try remote(["api", "call", "target.resolve", "{\"kinds\":[\"block\"],\"queries\":[\(query)]}"])
      guard let resolved, blockResolved(resolved),
        let inspect = try remote(["block", "inspect", block, "--json"]),
        let target = callerTarget(blockInspectJSON: inspect)
      else { throw OpenFailure(description: "termdown: \(block) is not on \(label)") }
      anchor = target
    } else if let session = arguments.session {
      guard let inspect = try remote(["session", "inspect", session, "--json"]) else {
        throw OpenFailure(description: "termdown: \(session) is not on \(label)")
      }
      anchor = resolveTarget(sessionInspectJSON: inspect, session: session)
      guard anchor.block != nil else {
        throw OpenFailure(description: "termdown: no pane to open beside in \(session) on \(label)")
      }
    } else {
      throw OpenFailure(description: openUsage)
    }
    guard let block = anchor.block else { throw OpenFailure(description: "termdown: no pane on \(label)") }
    let session = anchor.session

    // The absolute path, from the anchor's home and working directory.
    func blockCall(_ method: String) throws -> [String: Any]? {
      guard let data = try remote(["block", "call", "-s", session, "-b", block, method, "{}"]) else { return nil }
      return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
    let wantsHome = arguments.file == "~" || arguments.file.hasPrefix("~/")
    let wantsDirectory = !wantsHome && !arguments.file.hasPrefix("/")
    let home = wantsHome ? (try blockCall("process"))?["home"] as? String : nil
    let directory =
      wantsDirectory
      ? (try blockCall("pwd"))?["pwd"].flatMap { $0 as? String }.flatMap { URL(string: $0)?.path } : nil
    guard
      let path = RemotePath.absolute(
        arguments.file, home: home.flatMap { $0.isEmpty ? nil : $0 },
        directory: directory.flatMap { $0.isEmpty ? nil : $0 })
    else {
      throw OpenFailure(
        description: "termdown: could not read the \(wantsHome ? "home" : "working") directory of \(block) on \(label)")
    }
    if let refusal = RemotePath.refusal(path, host: label) { throw OpenFailure(description: refusal) }

    // The helper, installed and checked before any pane is split.
    let id = UUID().uuidString.lowercased()
    let host = RexRemoteProbeHost(
      rex: rex, server: server, anchor: block, session: session, runner: plain, cache: paths.serverCache,
      cacheLock: paths.serverCacheLock)
    host.budget = budget
    host.log = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }
    let signals = ExitSignals { _ in
      host.release()
      exit(1)
    }
    do {
      try host.installHelper(token: nil, id: id)
      _ = try host.checkHelper()
    } catch {
      host.release()
      signals.cancel()
      throw friendly(error)
    }
    // The `check` block and its session are gone before `remote-preview` starts its own use of the session.
    host.release()
    signals.cancel()
    // The release used the reserve; the steps left before the spawn run until the preview's floor.
    budget = clock.beforeSpawn
    runner = budget.capping(plain)

    // The file must exist.
    let name = (path as NSString).lastPathComponent
    let parent = (path as NSString).deletingLastPathComponent
    let listing = try remote(
      [
        "block", "call", "-s", session, "-b", block, "list_dir",
        jsonObject(["path": parent, "prefix": name, "files": true]),
      ])
    let entries =
      listing.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }?["entries"]
      as? [[String: Any]]
    guard !name.isEmpty,
      entries?.contains(where: { $0["name"] as? String == name && $0["file"] as? Bool != false }) == true
    else { throw OpenFailure(description: "termdown: no such file on \(label): \(path)") }

    let config = try? ConfigStore.load(paths)
    let policy = arguments.policy(config?.previewMode ?? .perFile)
    try OpenLock.holding(paths.openLock) { () throws -> Void in
      // A preview in the anchor's window that already shows this file is focused instead of opening another.
      var shown: [String: ViewerState] = [:]
      if let window = anchor.window, let list = try remote(["block", "ls", "-s", session, "--json"]) {
        for pane in reachablePreviews(
          previewBlocks(blockListJSON: list, window: window),
          probe: { ViewerSocketClient.query(paths.viewerSocket(block: $0)) })
        {
          if let state = pane.state { shown[pane.block] = state }
        }
      }
      if let existing = RemoteOpen.reusablePreview(states: shown, host: label, path: path, policy: policy),
        try RemoteOpen.reuse(
          existing, notice: notice, focus: { try remote(["focus", $0]) != nil },
          sendNotice: { ViewerSocketClient.sendNotice($0, to: paths.viewerSocket(block: $1)) })
      {
        return
      }
      if policy == .replace, shown.values.contains(where: { $0.remoteHost == label }) {
        FileHandle.standardError.write(Data((RemoteOpen.replaceNote(host: label) + "\n").utf8))
      }

      var command = [
        ownExecutable().path, "remote-preview", "--id", id, "--server", label, "--endpoint", server.endpoint,
        "--session", session, "--anchor", block, "--file", path,
      ]
      if let notice { command += ["--notice", notice] }
      command += ["--deadline", String(clock.previewDeadline)]
      guard let child = spawnWithReadiness(command) else {
        throw OpenFailure(description: "termdown: could not start the preview of a file on \(label)")
      }
      defer { close(child.readiness) }
      let stop = ExitSignals { _ in
        kill(child.pid, SIGTERM)
        exit(1)
      }
      defer { stop.cancel() }
      guard let line = readLine(from: child.readiness, within: clock.readyWait()) else {
        // Stopped with SIGTERM, not SIGKILL: it cleans up through `ExitSignals`.
        kill(child.pid, SIGTERM)
        throw OpenFailure(
          description:
            "termdown: the preview of a file on \(label) did not start (after \(Int(RemoteOpen.Clock.total))s)")
      }
      if let failure = RemoteOpen.readiness(line) { throw OpenFailure(description: failure.description) }
    }
    return true
  }

  // MARK: Helpers

  private static func jsonString(_ value: String) -> String {
    (try? JSONEncoder.unescapedSlashes.encode(value)).flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
  }

  private static func jsonObject(_ value: [String: Any]) -> String {
    (try? JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes, .sortedKeys]))
      .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
  }

  /// Whether the first result of `target.resolve` found its target.
  private static func blockResolved(_ data: Data) -> Bool {
    let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    return ((object?["results"] as? [[String: Any]])?.first?["status"] as? String) == "resolved"
  }

  /// Starts `command` detached (its own session, no stdio) with the write end of a pipe as its fd 3. Returns the
  /// process and the read end.
  private static func spawnWithReadiness(_ command: [String]) -> (pid: pid_t, readiness: Int32)? {
    var pipes: [Int32] = [0, 0]
    guard pipe(&pipes) == 0 else { return nil }
    // Both ends: the child gets the write end only as its fd 3, through the dup2 below, which clears the flag on the
    // copy. A write end that already is fd 3 keeps no flag, since a dup2 onto itself may leave it set.
    _ = fcntl(pipes[0], F_SETFD, FD_CLOEXEC)
    if pipes[1] != RemotePreview.readyDescriptor { _ = fcntl(pipes[1], F_SETFD, FD_CLOEXEC) }
    var attributes: posix_spawnattr_t?
    posix_spawnattr_init(&attributes)
    defer { posix_spawnattr_destroy(&attributes) }
    posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID))
    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    for descriptor in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] {
      posix_spawn_file_actions_addopen(
        &actions, descriptor, "/dev/null", descriptor == STDIN_FILENO ? O_RDONLY : O_WRONLY, 0)
    }
    posix_spawn_file_actions_adddup2(&actions, pipes[1], RemotePreview.readyDescriptor)
    let argv = command.map { strdup($0) } + [nil]
    defer { for pointer in argv { free(pointer) } }
    var pid: pid_t = 0
    let status = posix_spawn(&pid, command[0], &actions, &attributes, argv, environ)
    close(pipes[1])
    guard status == 0 else {
      close(pipes[0])
      return nil
    }
    return (pid, pipes[0])
  }

  /// One line from `descriptor`; "" when it closes first; nil when `wait` runs out.
  private static func readLine(from descriptor: Int32, within wait: TimeInterval) -> String? {
    let deadline = Date().addingTimeInterval(wait)
    var data = [UInt8]()
    var buffer = [UInt8](repeating: 0, count: 1024)
    while !data.contains(10), data.count < 65_536 {
      let remaining = deadline.timeIntervalSinceNow
      if remaining <= 0 { return nil }
      var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
      let ready = poll(&poller, 1, Int32((min(remaining, 1) * 1000).rounded(.up)))
      if ready < 0, errno == EINTR { continue }
      if ready < 0 { break }
      if ready == 0 { continue }
      let count = read(descriptor, &buffer, buffer.count)
      if count < 0, errno == EINTR { continue }
      if count <= 0 { break }
      data += buffer[0..<count]
    }
    return String(decoding: data.prefix { $0 != 10 }, as: UTF8.self)
  }
}

extension JSONEncoder {
  fileprivate static var unescapedSlashes: JSONEncoder {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.withoutEscapingSlashes]
    return encoder
  }
}
