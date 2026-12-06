import Foundation

public enum RexForwardError: Error, Equatable, CustomStringConvertible {
  case failed(host: String, message: String)

  public var description: String {
    switch self {
    case .failed(let host, let message): return "termdown: could not open a tunnel to \(host): \(message)"
    }
  }
}

/// A `rex forward share` child that carries a port on this Mac to a port on the remote host's server.
public final class RexForward: @unchecked Sendable {
  /// The port the host listens on, as `forward share` reported it.
  public let remotePort: Int
  public let pid: Int32
  /// The forward's id (its tunnel block), filled in by `identify(runner:)`.
  public var id: String?

  private let process: Process
  private let rex: String
  private let server: RexServer
  private let session: String
  private let exited: DispatchSemaphore

  private init(
    process: Process, exited: DispatchSemaphore, rex: String, server: RexServer, session: String, remotePort: Int
  ) {
    self.process = process
    self.exited = exited
    self.rex = rex
    self.server = server
    self.session = session
    self.remotePort = remotePort
    self.pid = process.processIdentifier
  }

  /// `localhost:41234` and `127.0.0.1:41234` give 41234.
  public static func parsePort(_ line: String) -> Int? {
    let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
    for prefix in ["localhost:", "127.0.0.1:"] where text.hasPrefix(prefix) {
      return Int(text.dropFirst(prefix.count))
    }
    return nil
  }

  /// The `block_id` of the forward whose `listen` ends in `:<remotePort>`.
  public static func forwardID(listJSON: Data, remotePort: Int) -> String? {
    guard let object = (try? JSONSerialization.jsonObject(with: listJSON)) as? [String: Any],
      let forwards = object["forwards"] as? [[String: Any]]
    else { return nil }
    return forwards.first { ($0["listen"] as? String)?.hasSuffix(":\(remotePort)") == true }?["block_id"] as? String
  }

  /// What `forward ls -s <session> --json` says about one forward.
  public enum Listing: Equatable, Sendable {
    /// Not listed. A session that is gone ("session target … not found") is an answer too: the forward lived in it.
    /// termdown kills its `termdown` session when its last preview closes, so this is the usual case once a leftover
    /// forward has been closed.
    case gone
    /// Still listed, as the tunnel block `id`.
    case listed(id: String)
    /// The host answered with forwards, but nothing recorded tells which one is this forward's.
    case unmatched
    /// The host did not answer.
    case noAnswer
  }

  /// Reads `forward ls -s <session> --json` for the forward listening on `remotePort`, or, when that is not known yet
  /// (the forward was still starting), the one connecting to `localPort` on this Mac. With neither, an empty list is
  /// `.gone` and any other list `.unmatched`.
  public static func listing(status: Int32, stdout: Data, stderr: Data, remotePort: Int?, localPort: Int?) -> Listing {
    if status != 0 {
      let message = String(decoding: stderr, as: UTF8.self).lowercased()
      return message.contains("session target") && message.contains("not found") ? .gone : .noAnswer
    }
    guard let object = (try? JSONSerialization.jsonObject(with: stdout)) as? [String: Any],
      let forwards = object["forwards"] as? [[String: Any]]
    else { return .noAnswer }
    let match: [String: Any]?
    if let remotePort {
      match = forwards.first { ($0["listen"] as? String)?.hasSuffix(":\(remotePort)") == true }
    } else if let localPort {
      match = forwards.first { ($0["connect"] as? String) == "127.0.0.1:\(localPort)" }
    } else {
      return forwards.isEmpty ? .gone : .unmatched
    }
    guard let match else { return .gone }
    guard let id = match["block_id"] as? String else { return .unmatched }
    return .listed(id: id)
  }

  /// How long a failed start's cleanup (`forward ls` and `forward close`) may take, on its own runner.
  static let startCleanup: TimeInterval = 1.5

  /// Bounds on stopping a child after a failed start: its waits after SIGINT and SIGKILL, and `total`, which covers
  /// those waits and the `forward ls` and `forward close` that follow, counted from when the stop begins.
  public struct StopLimits: Equatable, Sendable {
    public var interruptWait: TimeInterval
    public var killWait: TimeInterval
    public var total: TimeInterval

    public init(interruptWait: TimeInterval, killWait: TimeInterval, total: TimeInterval) {
      self.interruptWait = interruptWait
      self.killWait = killWait
      self.total = total
    }

    /// 1 s after SIGINT, 1 s after SIGKILL, then `startCleanup` for the listing and close.
    public static let standard = StopLimits(interruptWait: 1, killWait: 1, total: 2 + startCleanup)
  }

  /// Starts `rex forward share` and waits for it to print the remote port. The child stays running until `stop`.
  /// `spawned` gets the child's pid as soon as it runs, before the wait, so the caller can record it. `cleanup` runs
  /// the `forward close` after a failed start; give it a runner that a spent setup budget does not refuse.
  /// `stopLimits` bounds the whole stop after a failed start, so a caller can count it in its own budget.
  public static func start(
    rex: String, server: RexServer, session: String, localPort: Int,
    timeout: TimeInterval = RelayProtocol.forwardDeadline, runner: ProcessRunning = ProcessRunner(),
    cleanup: ProcessRunning? = nil, stopLimits: StopLimits = .standard, spawned: ((Int32) -> Void)? = nil
  ) throws -> RexForward {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: rex)
    process.arguments = server.rexArguments([
      "forward", "share", "--port", "0", "-s", session, "127.0.0.1:\(localPort)",
    ])
    let outPipe = Pipe()
    let errPipe = Pipe()
    process.standardOutput = outPipe
    process.standardError = errPipe
    process.standardInput = FileHandle.nullDevice
    let exited = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in exited.signal() }
    func failure(_ message: String) -> RexForwardError { .failed(host: server.label, message: message) }
    do {
      try process.run()
    } catch {
      throw failure("cannot launch \(rex): \(error.localizedDescription)")
    }
    spawned?(process.processIdentifier)

    let line = LineBox()
    let stderrText = LineBox()
    let reader = Thread {
      var buffer = Data()
      while true {
        let chunk = outPipe.fileHandleForReading.availableData
        if chunk.isEmpty { break }
        buffer.append(chunk)
        if let newline = buffer.firstIndex(of: 0x0A) {
          line.set(String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self))
          break
        }
      }
      line.set("")  // end of output without a line; ignored when a line was already set
      // Keep draining so the child never blocks on a full pipe.
      while !outPipe.fileHandleForReading.availableData.isEmpty {}
    }
    let errorReader = Thread {
      stderrText.set(String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    }
    reader.start()
    errorReader.start()

    let gotLine = line.wait(timeout: timeout)
    if let text = gotLine, let port = parsePort(text) {
      return RexForward(process: process, exited: exited, rex: rex, server: server, session: session, remotePort: port)
    }
    let timedOut = gotLine == nil
    // Everything from here to the return, the stderr wait included, ends within `stopLimits.total`.
    let stopEnds = ProcessInfo.processInfo.systemUptime + stopLimits.total
    func left(_ wait: TimeInterval) -> TimeInterval {
      max(0, min(wait, stopEnds - ProcessInfo.processInfo.systemUptime))
    }
    if process.isRunning {
      // As `stop` does: an interrupted `forward share` closes its tunnel block.
      kill(process.processIdentifier, SIGINT)
      if exited.wait(timeout: .now() + left(stopLimits.interruptWait)) == .timedOut {
        // SIGKILL leaves the forward and its tunnel block behind, and no port was reported to match on, so match
        // the forward that connects back to the local port.
        kill(process.processIdentifier, SIGKILL)
        _ = exited.wait(timeout: .now() + left(stopLimits.killWait))
        let closing = RemoteBudget(total: left(.infinity), reserve: 0).capping(cleanup ?? runner)
        closeForward(rex: rex, server: server, session: session, runner: closing) {
          ($0["connect"] as? String) == "127.0.0.1:\(localPort)"
        }
      }
    }
    // The child has exited by now, so its stderr is at its end; the wait only covers the reader finishing.
    _ = stderrText.wait(timeout: max(left(1), 0.05))
    let said = (stderrText.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    if !said.isEmpty { throw failure(said) }
    if timedOut { throw failure("no answer within \(RemoteBudget.seconds((timeout * 10).rounded() / 10))") }
    let first = (gotLine ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    throw failure(first.isEmpty ? "rex exited without opening a forward" : first)
  }

  /// Looks the forward up in `forward ls` so `stop` can close it if the child has to be killed.
  public func identify(runner: ProcessRunning) {
    let arguments = server.rexArguments(["forward", "ls", "-s", session, "--json"])
    guard let result = try? runner.run(rex, arguments, timeout: nil), result.status == 0 else { return }
    id = Self.forwardID(listJSON: result.stdout, remotePort: remotePort)
  }

  /// Interrupts the child, which removes its forward on a clean exit. A child that had to be killed, or had died
  /// already, may have left its forward behind, so `stop` closes it if it is still listed. `interruptWait` and
  /// `killWait` bound the waits after SIGINT and SIGKILL.
  public func stop(runner: ProcessRunning, interruptWait: TimeInterval = 2, killWait: TimeInterval = 1) {
    if process.isRunning {
      kill(pid, SIGINT)
      if exited.wait(timeout: .now() + interruptWait) == .success { return }
      kill(pid, SIGKILL)
      _ = exited.wait(timeout: .now() + killWait)
    }
    let port = remotePort
    Self.closeForward(rex: rex, server: server, session: session, runner: runner) {
      ($0["listen"] as? String)?.hasSuffix(":\(port)") == true
    }
  }

  /// Closes the listed forward that `matches`, if there is one.
  private static func closeForward(
    rex: String, server: RexServer, session: String, runner: ProcessRunning,
    matching matches: ([String: Any]) -> Bool
  ) {
    let listing = server.rexArguments(["forward", "ls", "-s", session, "--json"])
    guard let listed = try? runner.run(rex, listing, timeout: nil), listed.status == 0,
      let object = (try? JSONSerialization.jsonObject(with: listed.stdout)) as? [String: Any],
      let forward = (object["forwards"] as? [[String: Any]])?.first(where: matches)?["block_id"] as? String
    else { return }
    _ = try? runner.run(rex, server.rexArguments(["forward", "close", forward, "-s", session]), timeout: nil)
  }
}

/// A string set once from a reader thread and waited on from another.
private final class LineBox: @unchecked Sendable {
  private let lock = NSLock()
  private let signal = DispatchSemaphore(value: 0)
  private var stored: String?

  var value: String? { lock.withLock { stored } }

  func set(_ text: String) {
    let first = lock.withLock { () -> Bool in
      if stored != nil { return false }
      stored = text
      return true
    }
    if first { signal.signal() }
  }

  func wait(timeout: TimeInterval) -> String? {
    if signal.wait(timeout: .now() + timeout) == .timedOut { return nil }
    return value
  }
}

/// The `termdown` session on a host. Its detached blocks run the helper's `check` and `probe` with no window.
public struct HelperSession: @unchecked Sendable {
  public static let sessionLabel = "termdown"
  public static let blockLabel = "termdown-helper"

  private let rex: String
  private let server: RexServer
  private let runner: ProcessRunning

  public init(rex: String, server: RexServer, runner: ProcessRunning) {
    self.rex = rex
    self.server = server
    self.runner = runner
  }

  private struct Failure: Error, CustomStringConvertible {
    let description: String
  }

  private func call(_ arguments: [String]) throws -> (status: Int32, stdout: Data, stderr: Data) {
    try runner.run(rex, server.rexArguments(arguments), timeout: nil)
  }

  private func object(_ data: Data) -> [String: Any]? {
    (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  }

  private func fail(_ what: String, _ result: (status: Int32, stdout: Data, stderr: Data)) -> Failure {
    let said = String(decoding: result.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    return Failure(description: said.isEmpty ? "\(what) failed" : "\(what) failed: \(said)")
  }

  private func findSession() throws -> String? {
    let listed = try call(["ls", "--json"])
    guard listed.status == 0 else { throw fail("listing sessions", listed) }
    let sessions = (object(listed.stdout)?["sessions"] as? [[String: Any]]) ?? []
    return sessions.first(where: { $0["label"] as? String == Self.sessionLabel })?["session_id"] as? String
  }

  /// The id of the session labelled `termdown`, created when the host has none.
  public func ensure() throws -> String {
    if let found = try findSession() { return found }
    let created = try call(["api", "call", "session.create", "{\"label\":\"\(Self.sessionLabel)\"}"])
    guard created.status == 0, let id = object(created.stdout)?["session_id"] as? String else {
      if created.status == 0, let stray = try? findSession() { _ = try? call(["kill", stray]) }
      throw fail("creating the termdown session", created)
    }
    return id
  }

  /// Starts `command` in a detached block and returns the block id. With `keepOpen` the block stays after the
  /// command exits so `result` can read its exit code and output.
  public func runHelper(_ command: [String], session: String, keepOpen: Bool) throws -> String {
    var options: [String: Any] = ["command": command]
    if keepOpen { options["exit"] = ["on_completion": false] }
    let request: [String: Any] = [
      "session_id": session, "flavor": "com.superlogical.terminal.shell", "label": Self.blockLabel,
      "options": options,
    ]
    let json = String(
      decoding: try JSONSerialization.data(withJSONObject: request, options: [.sortedKeys]), as: UTF8.self)
    let made = try call(["api", "call", "session.new_block", json])
    guard made.status == 0, let block = object(made.stdout)?["block_id"] as? String else {
      throw fail("starting the helper", made)
    }
    return block
  }

  /// Waits for a `keepOpen` block, reads its output, and closes it (also when waiting or reading fails).
  public func result(block: String, session: String) throws -> (status: Int32, output: String) {
    func close() { _ = try? call(["block", "close", block, "-s", session]) }
    defer { close() }
    let waited = try call(["wait", block, "-s", session, "--json"])
    guard let code = object(waited.stdout)?["exit_code"] as? Int else { throw fail("waiting for the helper", waited) }
    let captured = try call(["capture", "-b", block, "--trim", "--unwrap"])
    guard captured.status == 0 else { throw fail("reading the helper's output", captured) }
    return (Int32(code), String(decoding: captured.stdout, as: UTF8.self))
  }

  /// Kills the `termdown` session when no helper block other than `block` and no forward is left in it. Each
  /// listing is retried once. Returns false when a listing or the kill failed, so the session could not be
  /// confirmed idle and was left in place.
  @discardableResult
  public func releaseIfIdle(_ session: String, ignoring block: String?) -> Bool {
    func listing(_ arguments: [String]) -> Data? {
      for _ in 0..<2 {
        if let result = try? call(arguments), result.status == 0 { return result.stdout }
      }
      return nil
    }
    guard let blocks = listing(["block", "ls", "-s", session, "--json", "--short=false"]),
      let forwards = listing(["forward", "ls", "-s", session, "--json"])
    else { return false }
    let helpers = (object(blocks)?["blocks"] as? [[String: Any]]) ?? []
    let busy = helpers.contains {
      $0["label"] as? String == Self.blockLabel && $0["block_id"] as? String != block
    }
    let tunnels = (object(forwards)?["forwards"] as? [[String: Any]]) ?? []
    guard !busy, tunnels.isEmpty else { return true }
    guard let killed = try? call(["kill", session]) else { return false }
    return killed.status == 0
  }
}
