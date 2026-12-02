import CoreGraphics
import CoreText
import Foundation

/// A small PDF drawn with CoreText, so the tests need no binary fixture: each page is a list of lines, set from the
/// top-left in 14-point Helvetica on a 300 by 400 point page.
enum PDFFixture {
  static let pageSize = CGSize(width: 300, height: 400)
  static let lineHeight: CGFloat = 20
  static let margin: CGFloat = 20

  static func write(_ pages: [[String]], to url: URL, size: CGSize = pageSize) {
    var box = CGRect(origin: .zero, size: size)
    guard let context = CGContext(url as CFURL, mediaBox: &box, nil) else { return }
    let font = CTFontCreateWithName("Helvetica" as CFString, 14, nil)
    for lines in pages {
      context.beginPDFPage(nil)
      for (index, text) in lines.enumerated() {
        let attributed = NSAttributedString(
          string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
        let line = CTLineCreateWithAttributedString(attributed)
        context.textPosition = CGPoint(x: margin, y: size.height - margin - lineHeight * CGFloat(index + 1))
        CTLineDraw(line, context)
      }
      context.endPDFPage()
    }
    context.closePDF()
  }

  /// A PDF point at the middle of `line`, `x` points from the left margin.
  static func point(line: Int, x: CGFloat, size: CGSize = pageSize) -> CGPoint {
    CGPoint(x: margin + x, y: size.height - margin - lineHeight * CGFloat(line + 1) + 4)
  }
}

final class TemporaryFolder {
  let url: URL

  init() throws {
    url = FileManager.default.temporaryDirectory.appendingPathComponent("termdown-pdf-\(UUID().uuidString)")
      .resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
  }

  deinit { try? FileManager.default.removeItem(at: url) }

  func file(_ name: String) -> URL { url.appendingPathComponent(name) }
}
