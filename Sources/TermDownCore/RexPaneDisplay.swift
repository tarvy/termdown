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
/// again for up to `claimWait`, since the claim comes shortly after the pane opens. When Rex can't be asked in time, the
/// settings here are used, as before.
public final class RexPaneDisplayProbe: @unchecked Sendable {
  public var claimWait: TimeInterval = 1
  public var retryInterval: TimeInterval = 0.15
  public var callTimeout: TimeInterval = 1
  let runner: ProcessRunning
  let rexPath: String?
  let environment: [String: String]
  let sleep: (TimeInterval) -> Void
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

  /// The answer, worked out on the first call and kept for the life of the process.
  public func display() -> RexPaneDisplay {
    lock.withLock {
      if let cached { return cached }
      let answer = detect()
      cached = answer
      return answer
    }
  }

  func detect() -> RexPaneDisplay {
    guard let session = nonEmpty("REX_SESSION"), let block = nonEmpty("REX_BLOCK"),
      let clients = rexJSON(["client", "ls", "--json"])
    else { return .local }
    guard Self.remoteAppAttached(clients) else { return .local }
    let deadline = Date().addingTimeInterval(claimWait)
    while true {
      guard let blocks = rexJSON(["block", "ls", "-s", session, "--json", "--short=false"]) else { return .local }
      if let local = Self.shownByLocalApp(blocks: blocks, clients: clients, block: block) {
        return local ? .local : .elsewhere
      }
      guard Date() < deadline else { return .elsewhere }
      sleep(retryInterval)
    }
  }

  /// Whether an app reached Rex other than over its local socket: only then can another machine show a pane.
  static func remoteAppAttached(_ clients: [String: Any]) -> Bool {
    (clients["clients"] as? [[String: Any]] ?? []).contains { client in
      (client["info"] as? [String: Any])?["kind"] as? String == "app"
        && (client["principal"] as? [String: Any])?["transport"] as? String != "unix"
    }
  }

  /// Whether the client showing `block` reached Rex over its local socket. A pane just opened may have no owner yet,
  /// so the owner of another pane in its window stands in. Nil when no owner is known.
  static func shownByLocalApp(blocks: [String: Any], clients: [String: Any], block: String) -> Bool? {
    guard let list = blocks["blocks"] as? [[String: Any]],
      let this = list.first(where: { $0["block_id"] as? String == block })
    else { return nil }
    let window = this["window_id"] as? String
    guard
      let owner = this["owner"] as? String
        ?? window.flatMap({ window in
          list.lazy.filter { $0["window_id"] as? String == window }.compactMap { $0["owner"] as? String }.first
        }),
      let client = (clients["clients"] as? [[String: Any]])?.first(where: { $0["client_id"] as? String == owner }),
      let transport = (client["principal"] as? [String: Any])?["transport"] as? String
    else { return nil }
    return transport == "unix"
  }

  private func nonEmpty(_ name: String) -> String? {
    environment[name].flatMap { $0.isEmpty ? nil : $0 }
  }

  private func rexJSON(_ arguments: [String]) -> [String: Any]? {
    guard let rexPath, let result = try? runner.run(rexPath, arguments, timeout: callTimeout), result.status == 0
    else { return nil }
    return try? JSONSerialization.jsonObject(with: result.stdout) as? [String: Any]
  }
}
