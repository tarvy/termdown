import AppKit
import Foundation
import UniformTypeIdentifiers

public enum LinkAction: Equatable {
  /// Opens the file in the viewer: Markdown, or another kind it shows itself (a PDF, which takes no fragment).
  case openMarkdown(URL, fragment: String?)
  case scrollToAnchor(String)
  case openExternal(URL)
  /// Stays, and says why: a link to another app that the `link-schemes` setting leaves off, or that no app opens.
  case refuse(String)
  case ignore
}

/// The schemes a link always opens in another app: the browser and mail.
public let externalSchemes: Set<String> = ["http", "https", "mailto"]

/// The schemes no link opens, whatever `link-schemes` says: script and inline content, a page's own internals, and
/// `file`, which goes through the checks for local files instead.
public let refusedSchemes: Set<String> = ["javascript", "vbscript", "data", "blob", "about", "file"]

/// Shares and remote logins: `*` in `link-schemes` leaves them out, so each must be named to open.
public let networkSchemes: Set<String> = [
  "smb", "cifs", "afp", "nfs", "ftp", "ftps", "sftp", "ssh", "telnet", "vnc", "rdp",
]

/// The `link-schemes` setting: which other schemes, beyond web and mail, a link may use to open another app.
/// Preview content is untrusted and nothing asks before such a link opens, so none do until the person names them.
public struct LinkSchemes: Equatable, Sendable {
  /// The schemes named, lowercased.
  public var named: Set<String>
  /// `*`: any scheme an app is registered for, except `refusedSchemes` and `networkSchemes`.
  public var anyWithApp: Bool

  public static let none = LinkSchemes(named: [], anyWithApp: false)

  public init(named: Set<String>, anyWithApp: Bool) {
    self.named = named
    self.anyWithApp = anyWithApp
  }

  /// Parses `vscode,obsidian`, `vscode obsidian` or `*`; nil when a name is not a scheme or is one no link opens.
  public init?(setting: String) {
    let words = setting.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map { $0.lowercased() }
    guard !words.isEmpty else { return nil }
    var named: Set<String> = []
    var any = false
    for word in words {
      if word == "*" {
        any = true
      } else if isSchemeName(word), !refusedSchemes.contains(word) {
        named.insert(word)
      } else {
        return nil
      }
    }
    self.init(named: named, anyWithApp: any)
  }

  public var isEmpty: Bool { named.isEmpty && !anyWithApp }

  /// The value as `termdown config` shows it: `*` first, then the names in order.
  public var description: String { ((anyWithApp ? ["*"] : []) + named.sorted()).joined(separator: ",") }

  public func allows(_ scheme: String) -> Bool {
    guard !refusedSchemes.contains(scheme) else { return false }
    return named.contains(scheme) || (anyWithApp && !networkSchemes.contains(scheme))
  }
}

/// What a link to another app needs: the setting, and a way to ask whether macOS has an app for a URL.
public struct AppLinks: Sendable {
  public var schemes: LinkSchemes
  public var hasApp: @Sendable (URL) -> Bool

  public init(schemes: LinkSchemes, hasApp: @escaping @Sendable (URL) -> Bool) {
    self.schemes = schemes
    self.hasApp = hasApp
  }

  /// No links to other apps: the default wherever the setting is not read.
  public static let none = AppLinks(schemes: .none, hasApp: { _ in false })

  /// The setting, checked against the apps Launch Services has registered on this Mac. Asking opens nothing.
  public static func system(_ schemes: LinkSchemes) -> AppLinks {
    AppLinks(schemes: schemes, hasApp: { NSWorkspace.shared.urlForApplication(toOpen: $0) != nil })
  }

  /// The action for a clicked link to `url`, whose scheme is neither web, mail nor `file`.
  public func action(_ url: URL, scheme: String) -> LinkAction {
    guard !refusedSchemes.contains(scheme) else { return .ignore }
    guard hasApp(url) else { return .refuse("No app on this Mac opens \(scheme): links") }
    guard schemes.allows(scheme) else {
      return .refuse("\(scheme): links are off; termdown config set link-schemes \(scheme) turns them on")
    }
    return .openExternal(url)
  }
}

public func linkAction(
  href: String, currentFile: URL, fileExists: (URL) -> Bool, apps: AppLinks = .none
) -> LinkAction {
  let trimmed = href.trimmingCharacters(in: .whitespacesAndNewlines)
  if trimmed.hasPrefix("#") {
    let fragment = decoded(String(trimmed.dropFirst()))
    return fragment.map(LinkAction.scrollToAnchor) ?? .ignore
  }
  guard let scheme = scheme(of: trimmed) else {
    return localAction(reference: trimmed, currentFile: currentFile, fileExists: fileExists)
  }
  if externalSchemes.contains(scheme) {
    return URL(string: trimmed).map(LinkAction.openExternal) ?? .ignore
  }
  if scheme == "file", let url = URL(string: trimmed) {
    return localAction(
      path: url.path, fragment: url.fragment.flatMap(decoded), currentFile: currentFile, fileExists: fileExists)
  }
  guard let url = URL(string: trimmed) else { return .ignore }
  return apps.action(url, scheme: scheme)
}

public func cycle(from current: Int?, count: Int, forward: Bool) -> Int? {
  guard count > 0 else { return nil }
  guard let current, (0..<count).contains(current) else { return forward ? 0 : count - 1 }
  return (current + (forward ? 1 : count - 1)) % count
}

private let blockedLocalTypes: [UTType] = [
  .executable, .script, .application, .package, .svg, .html, .xml, .playlist,
]

public func isSafeToOpenLocally(_ url: URL) -> Bool {
  localFileType(url, allowed: [.image, .audiovisualContent, .pdf, .plainText]) != nil
}

public func isPosterCandidate(_ url: URL) -> Bool {
  localFileType(url, allowed: [.audiovisualContent]) != nil
}

public func isSafeLocalImage(_ url: URL) -> Bool {
  localFileType(url, allowed: [.image], exempt: [.svg]) != nil
}

private func localFileType(_ url: URL, allowed: [UTType], exempt: [UTType] = []) -> UTType? {
  let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentTypeKey]
  guard url.isFileURL, let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true,
    let type = values.contentType, !FileManager.default.isExecutableFile(atPath: url.path),
    allowed.contains(where: { type.conforms(to: $0) }),
    exempt.contains(where: { type.conforms(to: $0) }) || !blockedLocalTypes.contains(where: { type.conforms(to: $0) })
  else { return nil }
  return type
}

private func scheme(of reference: String) -> String? {
  guard let colon = reference.firstIndex(of: ":") else { return nil }
  let candidate = String(reference[..<colon])
  return isSchemeName(candidate) ? candidate.lowercased() : nil
}

/// RFC 3986: a letter, then letters, digits, `+`, `-` and `.`.
private func isSchemeName(_ candidate: String) -> Bool {
  guard let first = candidate.first, first.isASCII, first.isLetter else { return false }
  return candidate.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+-.".contains($0)) })
}

private func decoded(_ text: String) -> String? {
  guard let value = text.removingPercentEncoding, !value.isEmpty else { return nil }
  return value
}

private func localAction(reference: String, currentFile: URL, fileExists: (URL) -> Bool) -> LinkAction {
  let parts = reference.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
  let withoutQuery = parts[0].split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)[0]
  guard let path = decoded(String(withoutQuery)) else { return .ignore }
  let fragment = parts.count > 1 ? decoded(String(parts[1])) : nil
  return localAction(path: path, fragment: fragment, currentFile: currentFile, fileExists: fileExists)
}

private func localAction(
  path: String, fragment: String?, currentFile: URL, fileExists: (URL) -> Bool
) -> LinkAction {
  guard !path.isEmpty else { return .ignore }
  let absolute = path.hasPrefix("/") ? path : currentFile.deletingLastPathComponent().path + "/" + path
  let url = URL(fileURLWithPath: (absolute as NSString).standardizingPath)
  guard fileExists(url) else { return .ignore }
  switch DocumentKind(url: url) {
  case .markdown: return .openMarkdown(url, fragment: fragment)
  case .pdf: return .openMarkdown(url, fragment: nil)
  // An HTML page is shown by a viewer of its own, not inside a Markdown preview: it goes where any other local file
  // goes, as before HTML pages were shown.
  case .html, nil: break
  }
  return .openExternal(url)
}
