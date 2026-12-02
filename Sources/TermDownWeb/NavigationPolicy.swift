import Foundation
import TermDownCore

/// What happens when the page asks to go somewhere.
public enum NavigationDecision: Equatable, Sendable {
  /// Let the web view go there: the same page (an anchor, a reload), another local HTML page, a subframe.
  case allow
  /// Stay, quietly: a page script redirecting on its own, an address the pane does not show.
  case cancel
  /// Stay, and open the address in its own app (the browser, Mail, Preview).
  case openExternally(URL)
  /// Stay, and say why.
  case refuse(String)
}

public enum NavigationPolicy {
  public static let leaveReviewMessage = "End review (m) before leaving this page"

  /// The decision for a navigation to `url`. `userInitiated` is a click the reviewer just made: only that opens other
  /// apps, so a page cannot launch the browser by itself. `canLeave` is false while review marks this page.
  public static func decide(
    _ url: URL?, isMainFrame: Bool, current: URL?, userInitiated: Bool, canLeave: Bool,
    isSafeLocalFile: (URL) -> Bool = isSafeToOpenLocally
  ) -> NavigationDecision {
    guard let url, let scheme = url.scheme?.lowercased() else { return .cancel }
    guard isMainFrame else { return .allow }
    switch scheme {
    case "about":
      return url.absoluteString == "about:blank" ? .allow : .cancel
    case "file":
      if let current, current.isFileURL, current.standardizedFileURL.path == url.standardizedFileURL.path {
        return .allow
      }
      if DocumentKind(url: url) == .html {
        return canLeave ? .allow : (userInitiated ? .refuse(leaveReviewMessage) : .cancel)
      }
      guard userInitiated else { return .cancel }
      return isSafeLocalFile(url)
        ? .openExternally(url) : .refuse("\(url.lastPathComponent) is not opened from a page")
    case "data", "blob", "javascript":
      return .cancel
    default:
      return userInitiated ? .openExternally(url) : .cancel
    }
  }
}
