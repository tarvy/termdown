import Foundation

/// Which Rex app shows this pane, and so whose settings hold its theme.
public enum RexPaneDisplay: Equatable, Sendable {
  /// A Rex app on this Mac shows the pane, or nothing says otherwise: this Mac's Rex settings are the pane's theme.
  case local
  /// Another machine's Rex app shows the pane, or no app claimed it in time. That app gives the pane its theme, so the
  /// terminal's answers are followed instead of this Mac's settings.
  case elsewhere
}

/// Tells whether a Rex app on this Mac shows the pane, asking `rex` once and keeping the answer.
///
/// Until an app shows a pane, Rex answers color queries with built-in defaults, so the answers can't be trusted as
/// termdown starts. When only apps on this Mac are attached, the pane is theirs. When another machine's app is attached
/// too, the pane's owner decides: the client that shows a pane owns it, and a pane that was just opened is asked about
/// again for up to `claimWait`, since the claim comes shortly after the pane opens. When Rex can't be asked in time, or
/// leaves out what is needed to tell, the settings here are used, as before.
///
/// Asking can take over a second, so the viewer starts with `known` (nil until then, read as local) and asks with
/// `detectInBackground` instead of waiting for the answer before its first frame.
public final class RexPaneDisplayProbe: @unchecked Sendable {
  public var claimWait: TimeInterval = 1
  public var retryInterval: TimeInterval = 0.15
  public var callTimeout: TimeInterval = 1
  let runner: ProcessRunning
  let rexPath: String?
  let environment: [String: String]
  let sleep: (TimeInterval) -> Void
  private let detecting = NSLock()
  private let lock = NSLock()
  private var cached: RexPaneDisplay?

  public init(
    runner: ProcessRunning, rexPath: String?, environment: [String: String],
    sleep: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
  ) {
    self.runner = runner
    self.rexPath = rexPath
    self.environment = environment
    self.sleep = sleep
  }

  /// The answer once it has been worked out, without waiting for it.
  public var known: RexPaneDisplay? { lock.withLock { cached } }

  /// The answer, worked out on the first call and kept for the life of the process. Can block for a while.
  public func display() -> RexPaneDisplay {
    detecting.withLock {
      if let known { return known }
      let answer = detect()
      lock.withLock { cached = answer }
      return answer
    }
  }

  /// Works the answer out on a background queue and passes it to `completion` there.
  public func detectInBackground(then completion: @escaping @Sendable (RexPaneDisplay) -> Void) {
    DispatchQueue.global(qos: .utility).async { completion(self.display()) }
  }

  func detect() -> RexPaneDisplay {
    guard let session = nonEmpty("REX_SESSION"), let block = nonEmpty("REX_BLOCK"),
      let clients = rexJSON(["client", "ls", "--json"], timeout: callTimeout)
    else { return .local }
    guard Self.remoteAppAttached(clients) else { return .local }
    let deadline = Date().addingTimeInterval(claimWait)
    while true {
      let remaining = deadline.timeIntervalSinceNow
      guard remaining > 0 else { return .elsewhere }
      guard
        let blocks = rexJSON(
          ["block", "ls", "-s", session, "--json", "--short=false"], timeout: min(callTimeout, remaining))
      else { return .local }
      if let local = Self.shownByLocalApp(blocks: blocks, clients: clients, block: block) {
        return local ? .local : .elsewhere
      }
      sleep(min(retryInterval, max(deadline.timeIntervalSinceNow, 0)))
    }
  }

  /// Whether an app reached Rex over something other than its local socket: only then can another machine show a pane.
  /// An app whose transport isn't given counts as local.
  static func remoteAppAttached(_ clients: [String: Any]) -> Bool {
    (clients["clients"] as? [[String: Any]] ?? []).contains { client in
      guard (client["info"] as? [String: Any])?["kind"] as? String == "app",
        let transport = (client["principal"] as? [String: Any])?["transport"] as? String
      else { return false }
      return transport != "unix"
    }
  }

  /// Whether the client showing `block` reached Rex over its local socket. A pane just opened may have no owner yet,
  /// so the owner of another pane in its window stands in; nil while no owner is known. When Rex doesn't list the
  /// pane, gives no owner field, or names a client it doesn't list or without a transport, the pane counts as local.
  static func shownByLocalApp(blocks: [String: Any], clients: [String: Any], block: String) -> Bool? {
    guard let list = blocks["blocks"] as? [[String: Any]],
      let this = list.first(where: { $0["block_id"] as? String == block }),
      let ownerField = this["owner"]
    else { return true }
    let window = this["window_id"] as? String
    guard
      let owner = ownerField as? String
        ?? window.flatMap({ window in
          list.lazy.filter { $0["window_id"] as? String == window }.compactMap { $0["owner"] as? String }.first
        })
    else { return nil }
    guard let client = (clients["clients"] as? [[String: Any]])?.first(where: { $0["client_id"] as? String == owner }),
      let transport = (client["principal"] as? [String: Any])?["transport"] as? String
    else { return true }
    return transport == "unix"
  }

  private func nonEmpty(_ name: String) -> String? {
    environment[name].flatMap { $0.isEmpty ? nil : $0 }
  }

  private func rexJSON(_ arguments: [String], timeout: TimeInterval) -> [String: Any]? {
    guard let rexPath, let result = try? runner.run(rexPath, arguments, timeout: timeout), result.status == 0
    else { return nil }
    return try? JSONSerialization.jsonObject(with: result.stdout) as? [String: Any]
  }
}
