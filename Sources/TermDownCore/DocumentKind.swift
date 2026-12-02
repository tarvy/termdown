import Foundation

/// The kinds of file the viewer shows itself. Markdown is laid out and drawn by termdown; every other kind is drawn by
/// a `DocumentSession` of its own (a PDF by PDFKit), under the same status bar, overlays and review flow. An HTML page
/// is the exception: WebKit draws it in a viewer process of its own (`termdown view page.html`).
public enum DocumentKind: String, Sendable, CaseIterable {
  case markdown
  case pdf
  case html

  public static let markdownExtensions: Set<String> = ["md", "markdown", "mdown", "mkd", "mkdn", "mdwn"]
  public static let pdfExtensions: Set<String> = ["pdf"]
  public static let htmlExtensions: Set<String> = ["html", "htm", "xhtml"]

  /// The kind a file is shown as, from its extension, or nil for a file the viewer does not show.
  public init?(url: URL) {
    let ext = url.pathExtension.lowercased()
    if Self.markdownExtensions.contains(ext) {
      self = .markdown
    } else if Self.pdfExtensions.contains(ext) {
      self = .pdf
    } else if Self.htmlExtensions.contains(ext) {
      self = .html
    } else {
      return nil
    }
  }

  /// A kind drawn page by page from a fixed layout (a PDF), rather than laid out from source text.
  public var isPaged: Bool { self == .pdf }
}
