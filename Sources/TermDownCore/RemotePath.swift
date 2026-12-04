import Foundation

/// Turns the file argument of `termdown open --server` into the absolute path on the remote host.
public enum RemotePath {
  /// `~` and `~/…` use `home`, a relative path is joined to `directory`, and the result is normalised (`.` and `..`
  /// resolved, repeated slashes collapsed). `~name/…` is not supported and is treated as relative. Nil when the path
  /// needs a fact that is not known: `home` for a `~` path, `directory` for a relative one.
  public static func absolute(_ path: String, home: String?, directory: String?) -> String? {
    let joined: String
    if path == "~" || path.hasPrefix("~/") {
      guard let home else { return nil }
      joined = home + "/" + path.dropFirst()
    } else if path.hasPrefix("/") {
      joined = path
    } else {
      guard let directory else { return nil }
      joined = directory + "/" + path
    }
    var parts: [Substring] = []
    for part in joined.split(separator: "/", omittingEmptySubsequences: true) {
      if part == "." { continue }
      if part == ".." {
        _ = parts.popLast()
      } else {
        parts.append(part)
      }
    }
    return "/" + parts.joined(separator: "/")
  }

  /// Why `path` cannot be previewed, or nil when it can: the extension rule of a local open (Markdown, PDF or HTML),
  /// and HTML, which a remote preview cannot show yet.
  public static func refusal(_ path: String, host: String) -> String? {
    let url = URL(fileURLWithPath: path)
    let kind = DocumentKind(url: url)
    guard ["md", "markdown"].contains(url.pathExtension.lowercased()) || [.pdf, .html].contains(kind) else {
      return "termdown: not a Markdown, PDF or HTML file: \(host):\(path)"
    }
    if kind == .html { return "termdown: HTML pages on \(host) cannot be previewed yet" }
    return nil
  }
}
