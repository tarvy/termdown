import Foundation
import Security

/// Why a probe of a remote pane's files got no answer from the helper.
public enum RemoteProbeError: Error, Equatable, CustomStringConvertible {
  /// No connection passed the handshake before the deadline, or the connection cap was reached.
  case notConnected(host: String, reason: String)
  /// The helper speaks another protocol version.
  case protocolMismatch(host: String, version: Int)
  /// The helper connected but sent no `probe-result` in time.
  case noAnswer(host: String)
  /// The helper closed the connection, or said `bye`, before answering.
  case ended(host: String, message: String?)
  /// The command's budget (`RemoteBudget`) ran out before the host finished.
  case outOfTime(host: String, after: TimeInterval)

  public var description: String {
    switch self {
    case .notConnected(let host, let reason):
      return "termdown: the helper on \(host) could not connect to this Mac (\(reason)). Try again."
    case .protocolMismatch(let host, let version):
      return
        "termdown: the helper on \(host) speaks protocol \(version); this termdown speaks \(RelayProtocol.version)."
        + " Run termdown setup and try again."
    case .noAnswer(let host):
      return "termdown: the helper on \(host) did not answer the probe"
    case .ended(let host, let message):
      return "termdown: the helper on \(host) closed the connection before answering"
        + (message.map { " (\($0))" } ?? "")
    case .outOfTime(let host, let after):
      return "termdown: \(host) did not answer in time (after \(RemoteBudget.seconds(after)))"
    }
  }
}

/// The time the remote path of `pane-files` has, counted from when the budget is made: `total` in all, of which the
/// last `reserve` is kept for `release`. It ends before the Lua action's 12 s limit, so termdown, not Rex, reports the
/// failure, and cleans up.
public struct RemoteBudget: Sendable {
  public static let total: TimeInterval = 11
  /// `RexRemoteProbeHost.forwardRelease` plus `.sessionRelease`.
  public static let releaseReserve: TimeInterval = 3

  public let total: TimeInterval
  public let reserve: TimeInterval
  private let end: TimeInterval

  public init(
    total: TimeInterval = RemoteBudget.total, reserve: TimeInterval = RemoteBudget.releaseReserve,
    start: TimeInterval = ProcessInfo.processInfo.systemUptime
  ) {
    self.total = total
    self.reserve = reserve
    self.end = start + total
  }

  /// The time left for work, before the reserve.
  public var left: TimeInterval { max(0, end - reserve - ProcessInfo.processInfo.systemUptime) }
  public var isSpent: Bool { left <= 0 }

  /// `wait`, or less when less is left.
  public func cap(_ wait: TimeInterval) -> TimeInterval { min(wait, left) }

  /// Thrown by a capped runner once the budget is spent, instead of starting the call.
  public struct Spent: Error, CustomStringConvertible {
    public let total: TimeInterval
    public var description: String { "termdown: the Rex servers did not answer in time (after \(seconds(total)))" }
  }

  /// `runner` with every call's timeout capped to the time left; nothing is started once it is spent.
  public func capping(_ runner: ProcessRunning) -> ProcessRunning { Capped(base: runner, budget: self) }

  /// `11s`, `0.5s`.
  static func seconds(_ value: TimeInterval) -> String {
    value == value.rounded() ? "\(Int(value))s" : "\(value)s"
  }

  private struct Capped: ProcessRunning {
    let base: ProcessRunning
    let budget: RemoteBudget

    func run(_ executable: String, _ arguments: [String], timeout: TimeInterval?) throws -> (
      status: Int32, stdout: Data, stderr: Data
    ) {
      let left = budget.left
      guard left > 0 else { throw Spent(total: budget.total) }
      return try base.run(executable, arguments, timeout: min(timeout ?? left, left))
    }
  }
}

/// The side-effecting steps of a probe, so the flow can be tested without a remote host.
public protocol RemoteProbeHost: AnyObject {
  /// The host's name in messages.
  var label: String { get }
  /// Opens a forward from the host to `localPort` on this Mac and returns the port the host listens on.
  func startForward(localPort: Int) throws -> Int
  /// Puts the helper on the host if it lacks this build, and the token when there is one.
  func installHelper(token: String?, id: String) throws
  /// The host's Python version, or why it cannot run the helper.
  func checkHelper() throws -> String
  /// Starts the helper in `mode` and returns its block id.
  func runHelper(mode: String, arguments: [String]) throws -> String
  /// Undoes what the other steps left running. Safe to call when some of them never ran.
  func release()
}

/// Runs the helper once in probe mode on a remote host and returns its answer about a pane's files.
public struct RemoteProbe {
  /// How long the helper has to connect and pass the handshake.
  public var acceptDeadline: TimeInterval = RelayProtocol.probeAcceptDeadline
  /// How long the helper has to answer once connected: its search is bounded by `PaneFiles.searchTime`.
  public var answerDeadline: TimeInterval = 3
  /// How long to wait for the helper's `bye` after its answer before closing.
  public var byeGrace: TimeInterval = 1
  /// Where refused connections are noted.
  public var log: (String) -> Void = { _ in }
  /// Caps every wait here; the production caller shares it with the host's runner.
  public var budget = RemoteBudget()

  private let host: RemoteProbeHost
  private let listener: () throws -> RelayListener
  private let token: () -> String
  private let id: () -> String

  public init(
    host: RemoteProbeHost, listener: @escaping () throws -> RelayListener,
    token: @escaping () -> String = RemoteProbe.newToken,
    id: @escaping () -> String = { UUID().uuidString.lowercased() }
  ) {
    self.host = host
    self.listener = listener
    self.token = token
    self.id = id
  }

  /// 32 random bytes as 64 lowercase hex digits.
  public static func newToken() -> String {
    var bytes = [UInt8](repeating: 0, count: 32)
    let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
    precondition(status == errSecSuccess, "SecRandomCopyBytes failed: \(status)")
    return bytes.map { String(format: "%02x", $0) }.joined()
  }

  /// Releases the host on every path. Once the budget is spent, a failure that is not the host's own answer (Python
  /// missing or too old, a protocol mismatch, the helper's `bye`) is reported as `outOfTime`.
  public func run(_ request: RemoteProbeRequest) throws -> RemoteProbeResult {
    defer { host.release() }
    do {
      return try steps(request)
    } catch {
      guard budget.isSpent else { throw error }
      switch error {
      case is RemoteHelperError, RemoteProbeError.protocolMismatch, RemoteProbeError.ended: throw error
      default: throw RemoteProbeError.outOfTime(host: host.label, after: budget.total)
      }
    }
  }

  private func steps(_ request: RemoteProbeRequest) throws -> RemoteProbeResult {
    func checkBudget() throws {
      if budget.isSpent { throw RemoteBudget.Spent(total: budget.total) }
    }
    let listener = try listener()
    try checkBudget()
    let remotePort = try host.startForward(localPort: listener.port)
    let token = token()
    let id = id()
    try checkBudget()
    try host.installHelper(token: token, id: id)
    try checkBudget()
    _ = try host.checkHelper()
    try checkBudget()
    _ = try host.runHelper(mode: "probe", arguments: ["--id", id, "--port", String(remotePort)])
    try checkBudget()

    let accepted: RelayListener.Accepted
    do {
      accepted = try listener.accept(
        expecting: RelayExpectation(id: id, role: "probe", token: token), deadline: budget.cap(acceptDeadline),
        log: log)
    } catch let failure as RelayListener.AcceptFailure {
      if let version = listener.refusedProtocol {
        throw RemoteProbeError.protocolMismatch(host: host.label, version: version)
      }
      throw RemoteProbeError.notConnected(host: host.label, reason: Self.reason(failure))
    }
    defer { close(accepted.socket) }
    return try exchange(accepted.socket, request)
  }

  static func reason(_ failure: RelayListener.AcceptFailure) -> String {
    switch failure {
    case .deadline(let refused) where !refused.isEmpty:
      return "refused: " + refused.map(\.rawValue).joined(separator: ", ")
    case .tooMany: return "too many connections"
    default: return "no connection arrived"
    }
  }

  /// Sends the probe, reads until `probe-result`, then gives the helper a moment to say `bye` before closing.
  private func exchange(_ fd: Int32, _ request: RemoteProbeRequest) throws -> RemoteProbeResult {
    guard Self.send(fd, RelayFrame(.control, RelayControl.probe(request).json)) else {
      throw RemoteProbeError.ended(host: host.label, message: nil)
    }
    var reader = RelayFrameReader(expectsHelloFirst: false)
    var answer: RemoteProbeResult?
    var end = ProcessInfo.processInfo.systemUptime + budget.cap(answerDeadline)
    while true {
      let left = end - ProcessInfo.processInfo.systemUptime
      guard left > 0, let bytes = Self.read(fd, within: left) else {
        if let answer { return answer }
        throw RemoteProbeError.noAnswer(host: host.label)
      }
      guard !bytes.isEmpty, let frames = try? reader.feed(bytes) else {
        if let answer { return answer }
        throw RemoteProbeError.ended(host: host.label, message: nil)
      }
      for frame in frames where frame.type == .control {
        switch try? RelayControl(json: frame.payload) {
        case .probeResult(let result)?:
          if answer == nil {
            answer = result
            end = ProcessInfo.processInfo.systemUptime + budget.cap(byeGrace)
          }
        case .bye(_, let message)?:
          if let answer { return answer }
          throw RemoteProbeError.ended(host: host.label, message: message)
        case .ping(let seq)?:
          _ = Self.send(fd, RelayFrame(.control, RelayControl.pong(seq: seq).json))
        default:
          continue
        }
      }
    }
  }

  /// Bytes read within `timeout`: nil when none arrived in time, empty at end of stream or on an error.
  private static func read(_ fd: Int32, within timeout: TimeInterval) -> Data? {
    let end = ProcessInfo.processInfo.systemUptime + timeout
    while true {
      let left = end - ProcessInfo.processInfo.systemUptime
      guard left > 0 else { return nil }
      var entry = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
      let ready = poll(&entry, 1, Int32(min(left * 1000, Double(Int32.max)).rounded(.up)))
      if ready < 0 && errno == EINTR { continue }
      if ready < 0 { return Data() }
      if ready == 0 { continue }
      var buffer = [UInt8](repeating: 0, count: RelayProtocol.chunkSize)
      let count = Darwin.read(fd, &buffer, buffer.count)
      if count < 0 && errno == EINTR { continue }
      return count > 0 ? Data(buffer[0..<count]) : Data()
    }
  }

  private static func send(_ fd: Int32, _ frame: RelayFrame) -> Bool {
    frame.encoded.withUnsafeBytes { raw in
      var offset = 0
      while offset < raw.count {
        let written = write(fd, raw.baseAddress! + offset, raw.count - offset)
        if written < 0 && errno == EINTR { continue }
        if written <= 0 { return false }
        offset += written
      }
      return true
    }
  }
}

/// The production host: every helper block runs detached in the host's `termdown` session, and the forward lives
/// there too. `release` may run on another thread while a step is still waiting (from `ExitSignals`); it runs once,
/// and undoes what the steps have started so far.
public final class RexRemoteProbeHost: RemoteProbeHost, @unchecked Sendable {
  /// How long a `check` run gets for each `rex` call that waits on it or reads it.
  public var checkDeadline: TimeInterval = 4
  /// `release` stops the forward within this, its SIGINT and SIGKILL waits included, then has `sessionRelease` for
  /// the `check` block and the session, so neither part can use up the other's time.
  public static let forwardRelease: TimeInterval = 1.5
  public static let sessionRelease: TimeInterval = 1.5
  /// The forward child's waits after SIGINT and SIGKILL inside `forwardRelease`, leaving the rest for its listing.
  static let forwardInterruptWait: TimeInterval = 0.5
  static let forwardKillWait: TimeInterval = 0.25
  /// A forward that fails to start is stopped within `forwardRelease`, the share of the release reserve that `release`
  /// would have spent stopping it; `release` then has no forward to stop. So a start that fails as the work budget
  /// ends still finishes, with the `check` block and the session, inside `RemoteBudget.total`.
  static let startFailureStop = RexForward.StopLimits(
    interruptWait: forwardInterruptWait, killWait: forwardKillWait, total: forwardRelease)
  /// Caps every `rex` call of the steps, and the forward's wait for its port. `release` has its own
  /// `RemoteBudget.releaseReserve` from when it starts.
  public var budget: RemoteBudget?
  /// Where a session that could not be confirmed idle is noted.
  public var log: (String) -> Void = { _ in }

  public var label: String { server.label }

  private let rex: String
  private let server: RexServer
  private let anchor: String
  private let anchorSession: String
  private let runner: ProcessRunning
  private let cache: URL
  private let cacheLock: URL

  /// Guards the fields below, which the steps set and `release` reads.
  private let lock = NSLock()
  private var helperSession: String?
  private var forward: RexForward?
  /// The local port of a forward that is being started and has not reported its port yet.
  private var startingForward: Int?
  /// Kept after the check, so `release` closes it even when `result`'s own close could not run (budget spent).
  private var checkBlock: String?
  private var probeBlock: String?
  /// An upload's staging directory, while the upload runs.
  private var staging: URL?
  /// Held for the whole of `release`, so a second call waits for the first and then does nothing.
  private let releasing = NSLock()
  private var released = false

  /// `session` is the anchor pane's session; `cache` and `cacheLock` are `SupportPaths.serverCache` and
  /// `.serverCacheLock`.
  public init(
    rex: String, server: RexServer, anchor: String, session: String, runner: ProcessRunning, cache: URL,
    cacheLock: URL
  ) {
    self.rex = rex
    self.server = server
    self.anchor = anchor
    self.anchorSession = session
    self.runner = runner
    self.cache = cache
    self.cacheLock = cacheLock
  }

  /// The runner for the steps: capped by `budget` when there is one.
  private var work: ProcessRunning { budget.map { $0.capping(runner) } ?? runner }

  private func helpers(_ runner: ProcessRunning) -> HelperSession {
    HelperSession(rex: rex, server: server, runner: runner)
  }

  /// The host's `termdown` session, found or created once.
  private func termdownSession() throws -> String {
    if let known = lock.withLock({ helperSession }) { return known }
    let session = try helpers(work).ensure()
    lock.withLock { helperSession = session }
    return session
  }

  public func startForward(localPort: Int) throws -> Int {
    let session = try termdownSession()
    lock.withLock { startingForward = localPort }
    defer { lock.withLock { startingForward = nil } }
    let wait = budget?.cap(RelayProtocol.forwardDeadline) ?? RelayProtocol.forwardDeadline
    let started = try RexForward.start(
      rex: rex, server: server, session: session, localPort: localPort, timeout: wait, runner: work, cleanup: runner,
      stopLimits: Self.startFailureStop)
    lock.withLock { forward = started }
    return started.remotePort
  }

  public func installHelper(token: String?, id: String) throws {
    defer { lock.withLock { staging = nil } }
    try RemoteHelper.installIfNeeded(
      rex: rex, server: server, anchor: anchor, session: anchorSession, runner: work, token: token, id: id,
      staged: { url in self.lock.withLock { self.staging = url } })
  }

  public func checkHelper() throws -> String {
    if let known = RexServerCache.load(cache).helper(instance: server.instanceID), known.hash == RemoteHelper.hash {
      return known.python
    }
    let session = try termdownSession()
    let block = try helpers(work).runHelper(
      RemoteHelper.launchCommand(mode: "check", arguments: []), session: session, keepOpen: true)
    lock.withLock { checkBlock = block }
    let outcome = try helpers(Bounded(base: work, limit: checkDeadline)).result(block: block, session: session)
    let python = try RemoteHelper.interpretCheck(status: outcome.status, output: outcome.output, host: server.label)
      .get()
    OpenLock.holding(cacheLock) {
      var stored = RexServerCache.load(cache)
      stored.remember(session: anchorSession, server: server, now: Date())
      stored.recordHelper(instance: server.instanceID, hash: RemoteHelper.hash, python: python)
      try? stored.save(cache)
    }
    return python
  }

  public func runHelper(mode: String, arguments: [String]) throws -> String {
    let block = try helpers(work).runHelper(
      RemoteHelper.launchCommand(mode: mode, arguments: arguments), session: try termdownSession(), keepOpen: false)
    lock.withLock { probeBlock = block }
    return block
  }

  /// Removes an upload's staging directory, stops the forward (or closes one still starting), closes the `check`
  /// block, then kills the `termdown` session if nothing else uses it. The forward gets `forwardRelease` and the
  /// rest `sessionRelease`, each counted from when that part starts.
  public func release() {
    releasing.lock()
    defer { releasing.unlock() }
    guard !released else { return }
    released = true
    let (session, forward, starting, check, probe, staging) = lock.withLock {
      (helperSession, self.forward, startingForward, checkBlock, probeBlock, self.staging)
    }
    if let staging { try? FileManager.default.removeItem(at: staging) }
    guard let session else { return }

    let forwardRunner = RemoteBudget(total: Self.forwardRelease, reserve: 0).capping(runner)
    if let forward {
      forward.stop(runner: forwardRunner, interruptWait: Self.forwardInterruptWait, killWait: Self.forwardKillWait)
    } else if let starting {
      closeForward(connectingTo: starting, session: session, runner: forwardRunner)
    }

    let sessionRunner = RemoteBudget(total: Self.sessionRelease, reserve: 0).capping(runner)
    if let check {
      // Closing a block `result` already closed does no harm.
      _ = try? sessionRunner.run(rex, server.rexArguments(["block", "close", check, "-s", session]))
    }
    if !helpers(sessionRunner).releaseIfIdle(session, ignoring: probe) {
      log("termdown: could not confirm the termdown session on \(server.label) was idle; left it in place")
    }
  }

  /// Closes the forward in `session` that connects back to `port` on this Mac, if there is one.
  private func closeForward(connectingTo port: Int, session: String, runner: ProcessRunning) {
    guard let listed = try? runner.run(rex, server.rexArguments(["forward", "ls", "-s", session, "--json"])),
      listed.status == 0,
      let object = (try? JSONSerialization.jsonObject(with: listed.stdout)) as? [String: Any],
      let forwards = object["forwards"] as? [[String: Any]],
      let id = forwards.first(where: { $0["connect"] as? String == "127.0.0.1:\(port)" })?["block_id"] as? String
    else { return }
    _ = try? runner.run(rex, server.rexArguments(["forward", "close", id, "-s", session]))
  }

  /// Gives every call without its own timeout `limit`.
  private struct Bounded: ProcessRunning {
    let base: ProcessRunning
    let limit: TimeInterval

    func run(_ executable: String, _ arguments: [String], timeout: TimeInterval?) throws -> (
      status: Int32, stdout: Data, stderr: Data
    ) {
      try base.run(executable, arguments, timeout: timeout ?? limit)
    }
  }
}
