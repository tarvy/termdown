import Foundation

/// Rex gives a pane `REX_BLOCK` but not `REX_SESSION`, and termdown needs both to split, focus, read or find panes.
public enum RexSession {
  /// The session to fill in when `REX_SESSION` is unset and `REX_BLOCK` is set: the one `rex whoami` names for that
  /// pane. Nil when `REX_SESSION` is already set, outside Rex, or when Rex does not answer for that pane (a stale
  /// `REX_BLOCK`). `rex` is only looked up when it is needed.
  public static func missing(environment: [String: String], rex: () -> String?, runner: ProcessRunning) -> String? {
    if let session = environment["REX_SESSION"], !session.isEmpty { return nil }
    guard let block = environment["REX_BLOCK"], !block.isEmpty, let rex = rex(),
      let result = try? runner.run(rex, ["whoami", "--json"], timeout: 3), result.status == 0,
      let object = try? JSONSerialization.jsonObject(with: result.stdout) as? [String: Any],
      object["block_id"] as? String == block,
      let session = object["session_id"] as? String, !session.isEmpty
    else { return nil }
    return session
  }
}
