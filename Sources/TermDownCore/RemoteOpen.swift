import Foundation

/// Decisions for opening a file that lives on another host: which preview can be reused and what the helper's
/// readiness line means.
public enum RemoteOpen {
  /// Why a remote preview did not start, as one line for the terminal.
  public struct Failure: Error, Equatable, CustomStringConvertible {
    public let description: String

    public init(description: String) {
      self.description = description
    }
  }

  /// The block of a preview already showing this file on this host: the newest by `openedAt`. Nil when the policy is
  /// `.new` or no preview shows it.
  public static func reusablePreview(
    states: [String: ViewerState], host: String, path: String, policy: OpenPolicy
  ) -> String? {
    guard policy != .new else { return nil }
    return states.filter { $0.value.remoteHost == host && $0.value.remotePath == path }
      .max { first, second in
        first.value.openedAt == second.value.openedAt
          ? first.key > second.key : first.value.openedAt < second.value.openedAt
      }?.key
  }

  /// One clock for the whole of `open --server`, so termdown's own message always comes before the Lua action's 15 s
  /// limit. Times are `ProcessInfo.systemUptime` seconds, which every process on this Mac shares.
  ///
  /// - The work before the spawn (discovery, the anchor, the helper's install and check) ends `previewFloor` plus the
  ///   release reserve before `deadline`; the helper's release runs in that reserve.
  /// - The remaining steps before the spawn (the file check, reuse and focus) end `previewFloor` before `deadline`.
  /// - `remote-preview` gets what is left until `previewDeadline`, and never more than `previewSetup`.
  /// - `open` waits for its readiness line until `deadline`.
  public struct Clock: Sendable {
    /// The whole command, inside the Lua action's 15 s.
    public static let total: TimeInterval = 14
    /// The least time `remote-preview` is left.
    public static let previewFloor: TimeInterval = 5
    /// `remote-preview`'s setup ends this long before `open` stops waiting, so its error line arrives first.
    public static let readyMargin: TimeInterval = 0.5
    /// The most `remote-preview`'s setup may take, when it is run by hand or spawned early.
    public static let previewSetup: TimeInterval = 11

    public let start: TimeInterval

    public init(start: TimeInterval = ProcessInfo.processInfo.systemUptime) {
      self.start = start
    }

    public var deadline: TimeInterval { start + Self.total }
    /// The work before the spawn, keeping `RemoteBudget.releaseReserve` for the helper's release.
    public var work: RemoteBudget {
      RemoteBudget(total: Self.total - Self.previewFloor, reserve: RemoteBudget.releaseReserve, start: start)
    }
    /// The steps after the release and before the spawn.
    public var beforeSpawn: RemoteBudget {
      RemoteBudget(total: Self.total - Self.previewFloor, reserve: 0, start: start)
    }
    /// The uptime `remote-preview`'s setup must end by; passed to it as `--deadline`.
    public var previewDeadline: TimeInterval { deadline - Self.readyMargin }

    /// How long `open` still waits for the readiness line at `now`.
    public func readyWait(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> TimeInterval {
      max(0, deadline - now)
    }

    /// `remote-preview`'s setup budget: up to `previewSetup`, ending by `deadline` when there is one. Its total is
    /// rounded down to a tenth of a second, as messages name it.
    public static func previewBudget(
      deadline: TimeInterval?, now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> RemoteBudget {
      var total = previewSetup
      if let deadline { total = min(total, max(0, deadline - now)) }
      total = (total * 10).rounded(.down) / 10
      return RemoteBudget(total: total, reserve: 0, start: now)
    }
  }

  /// Shows the preview in `block` again: focuses it, then sends it `notice` (the review notice of `review --server`) so
  /// the person is told on reuse as on a new preview. False, having sent nothing, when the focus fails.
  public static func reuse(
    _ block: String, notice: String?, focus: (String) throws -> Bool,
    sendNotice: (_ text: String, _ block: String) -> Bool
  ) rethrows -> Bool {
    guard try focus(block) else { return false }
    if let notice { _ = sendNotice(notice, block) }
    return true
  }

  /// What `open --server` says when the server is this Mac's own: the local open goes beside the calling pane, so a
  /// `--block` or `--session` it was given is not used. Nil when it was given neither.
  public static func localFallbackNote(host: String, block: String?, session: String?) -> String? {
    guard let named = block.map({ "--block \($0)" }) ?? session.map({ "--session \($0)" }) else { return nil }
    return "termdown: \(host) is this Mac's own Rex server; opening beside the calling pane, not \(named)"
  }

  public static func replaceNote(host: String) -> String {
    "termdown: a preview of a file on \(host) cannot show another file yet; opened a new one"
  }

  /// Reads the first line the preview process printed: `ready`, or `error TEXT`.
  public static func readiness(_ line: String) -> Failure? {
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed == "ready" { return nil }
    if trimmed.hasPrefix("error "), case let text = trimmed.dropFirst("error ".count), !text.isEmpty {
      return Failure(description: String(text))
    }
    return Failure(description: "termdown: the preview did not start")
  }
}
