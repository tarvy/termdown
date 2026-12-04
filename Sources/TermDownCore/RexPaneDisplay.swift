import Foundation

/// Which machine's Rex app shows this pane, and so whose settings hold its theme.
public enum RexPaneDisplay: Equatable, Sendable {
  /// This Mac's Rex app shows the pane, or nothing says otherwise: this Mac's Rex settings are the pane's theme.
  case local
  /// Another machine's Rex app shows the pane, or no app claimed it in time. That app gives the pane its theme, so the
  /// terminal's answers are followed instead of this Mac's settings.
  case elsewhere
}

/// Who a network client is to a Rex server: its machine (`node`) and the user on it. Two principals with the same
/// identity are the same machine and user, whatever port each connection came from.
struct PrincipalIdentity: Equatable {
  let transport: String
  let node: String
  let loginName: String
  let userID: String

  /// Nil unless the transport is a network one (not `unix`) and `node`, `login_name` and `user_id` are all given.
  /// `remote_addr` is left out because its port differs per connection, and `uid` because network principals have none.
  init?(_ principal: [String: Any]) {
    guard let transport = principal["transport"] as? String, transport != "unix",
      let node = principal["node"] as? String, let loginName = principal["login_name"] as? String,
      let userID = principal["user_id"] as? String
    else { return nil }
    self.transport = transport
    self.node = node
    self.loginName = loginName
    self.userID = userID
  }

  func sameMachine(as other: PrincipalIdentity) -> Bool {
    transport == other.transport && node == other.node && loginName == other.loginName && userID == other.userID
  }
}

/// Tells whether this Mac's Rex app shows the pane, asking `rex` once and keeping the answer.
///
/// Until an app shows a pane, Rex answers color queries with built-in defaults, so the answers can't be trusted as
/// termdown starts. When only apps on the server's own machine are attached, the pane is theirs. When an app that may be
/// on another machine is attached too, the pane's owner decides: the client that shows a pane owns it, and a pane that
/// was just opened is asked about again for up to `claimWait`, since the claim comes shortly after the pane opens.
///
/// Whose app the owner is comes from identity. `rex whoami` gives the principal this Mac has on the server, and an owner
/// with the same transport, node, login name and user id is this Mac's app, even though it reached the server over the
/// network. Without that answer, an app that reached Rex over its local socket counts as local and any other as remote.
/// When Rex can't be asked in time, or leaves out what is needed to tell, the settings here are used, as before.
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
    guard Self.remoteAppAttached(clients, me: nil) else { return .local }
    let deadline = Date().addingTimeInterval(claimWait)
    // Who this Mac is on the server; when it can't be told in time, the transport rule decides.
    let left = deadline.timeIntervalSinceNow
    let me =
      left > 0
      ? rexJSON(["whoami", "--json"], timeout: min(callTimeout, left))
        .flatMap { $0["principal"] as? [String: Any] }.flatMap(PrincipalIdentity.init) : nil
    guard Self.remoteAppAttached(clients, me: me) else { return .local }
    while true {
      let remaining = deadline.timeIntervalSinceNow
      guard remaining > 0 else { return .elsewhere }
      guard
        let blocks = rexJSON(
          ["block", "ls", "-s", session, "--json", "--short=false"], timeout: min(callTimeout, remaining))
      else { return .local }
      if let local = Self.shownByLocalApp(blocks: blocks, clients: clients, block: block, me: me) {
        return local ? .local : .elsewhere
      }
      sleep(min(retryInterval, max(deadline.timeIntervalSinceNow, 0)))
    }
  }

  /// Whether a client with this principal is this Mac's. With `me`, an app on the server's own machine (`unix`) is
  /// another machine's, and a network principal is this Mac's when its identity is the same as `me`. Without `me`, only
  /// the local socket counts as this Mac. Nil when the principal gives no transport.
  private static func isThisMac(_ principal: [String: Any], me: PrincipalIdentity?) -> Bool? {
    guard let transport = principal["transport"] as? String else { return nil }
    guard let me else { return transport == "unix" }
    if transport == "unix" { return false }
    // ssh hosts are untested; fall back to this Mac's theme.
    guard let identity = PrincipalIdentity(principal) else { return true }
    return identity.sameMachine(as: me)
  }

  /// Whether an app other than this Mac's is attached: only then can another machine show a pane. An app whose
  /// transport isn't given counts as local.
  static func remoteAppAttached(_ clients: [String: Any], me: PrincipalIdentity?) -> Bool {
    (clients["clients"] as? [[String: Any]] ?? []).contains { client in
      guard (client["info"] as? [String: Any])?["kind"] as? String == "app",
        let principal = client["principal"] as? [String: Any], let isThisMac = isThisMac(principal, me: me)
      else { return false }
      return !isThisMac
    }
  }

  /// Whether the client showing `block` is this Mac's app. A pane just opened may have no owner yet, so the owner of
  /// another pane in its window stands in; nil while no owner is known. When Rex doesn't list the pane, gives no owner
  /// field, or names a client it doesn't list or without a transport, the pane counts as local.
  static func shownByLocalApp(blocks: [String: Any], clients: [String: Any], block: String, me: PrincipalIdentity?)
    -> Bool?
  {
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
      let principal = client["principal"] as? [String: Any], let isThisMac = isThisMac(principal, me: me)
    else { return true }
    return isThisMac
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
