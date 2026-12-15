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

/// Where a page may go. The page is untrusted: it cannot move itself, open apps or reach files outside the folder of
/// the file the reviewer opened. Only the reviewer's own click on a link follows it (`userInitiated`), and even then
/// only to a page in that folder, a web or mail address, a local file that is safe to open, or another app whose
/// scheme the `link-schemes` setting names and that macOS has an app for (`appLinks`).
public enum NavigationPolicy {
  public static let leaveReviewMessage = "End review (m) before leaving this page"
  public static let outsideFolderMessage = "Only pages in this page's folder open here"
  public static let unsupportedLinkMessage = "Only web and mail links open from a page"

  /// The decision for a navigation to `url`. `root` is the folder of the file the reviewer opened. `userInitiated` is
  /// true only for the link the reviewer just clicked. `canLeave` is false while review holds marks not yet sent on
  /// this page.
  public static func decide(
    _ url: URL?, isMainFrame: Bool, current: URL?, root: URL?, userInitiated: Bool, canLeave: Bool,
    isSafeLocalFile: (URL) -> Bool = isSafeToOpenLocally, appLinks: AppLinks = .none
  ) -> NavigationDecision {
    guard let url, let scheme = url.scheme?.lowercased() else { return .cancel }
    guard isMainFrame else { return frame(url, scheme: scheme, root: root) }
    switch scheme {
    case "about":
      return url.absoluteString == "about:blank" ? .allow : .cancel
    case "file":
      if let current, current.isFileURL, current.standardizedFileURL.path == url.standardizedFileURL.path {
        return .allow
      }
      if DocumentKind(url: url) == .html {
        guard userInitiated else { return .cancel }
        guard contains(root, url) else { return .refuse(outsideFolderMessage) }
        return canLeave ? .allow : .refuse(leaveReviewMessage)
      }
      guard userInitiated else { return .cancel }
      return isSafeLocalFile(url)
        ? .openExternally(url) : .refuse("\(url.lastPathComponent) is not opened from a page")
    case _ where refusedSchemes.contains(scheme):
      return .cancel
    default:
      guard userInitiated else { return .cancel }
      if externalSchemes.contains(scheme) { return .openExternally(url) }
      switch appLinks.action(url, scheme: scheme) {
      case .openExternal(let target): return .openExternally(target)
      case .refuse(let reason): return .refuse(reason)
      default: return .refuse(unsupportedLinkMessage)
      }
    }
  }

  /// A subframe loads only an empty document or a local file in the folder; never the network or another scheme.
  static func frame(_ url: URL, scheme: String, root: URL?) -> NavigationDecision {
    switch scheme {
    case "about": return ["about:blank", "about:srcdoc"].contains(url.absoluteString) ? .allow : .cancel
    case "file": return contains(root, url) ? .allow : .cancel
    default: return .cancel
    }
  }

  /// Whether `url` is a file inside the folder `root`, after resolving `..` and symbolic links.
  public static func contains(_ root: URL?, _ url: URL) -> Bool {
    guard let root, url.isFileURL else { return false }
    let folder = root.standardizedFileURL.resolvingSymlinksInPath().path
    let path = url.standardizedFileURL.resolvingSymlinksInPath().path
    return path.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/")
  }
}
