import CoreGraphics
import TermDownCore
import TermDownRender

/// A highlight over PDF text, in view pixels.
public struct PDFHighlight: Equatable, Sendable {
  public enum Kind: Equatable, Sendable {
    case selection
    case match
    case currentMatch
    /// A review mark in its hotkey's color.
    case mark(RGB)
  }

  public var kind: Kind
  public var rects: [CGRect]

  public init(kind: Kind, rects: [CGRect]) {
    self.kind = kind
    self.rects = rects
  }
}

/// Draws the pages of a PDF in the view: the pane's own background around them, each page's bitmap (white until it
/// arrives from the renderer), and the selection, find matches and review marks over the text like a highlighter.
/// Used on the main thread only.
public final class PDFCanvas: DocumentCanvas, @unchecked Sendable {
  /// Highlighter colors for the page, which is paper-white whatever the theme.
  static let selectionColor = RGB(hex: 0xA8D1FF)
  static let matchColor = RGB(hex: 0xFFE873)
  static let currentMatchColor = RGB(hex: 0xFFB561)

  public var palette: RenderPalette
  public var backingScale: CGFloat
  public var layout: PDFPageLayout
  public let renderer: PDFPageRenderer
  /// The highlights over these pages, asked for at draw time so only shown pages pay for them.
  public var highlights: ([Int]) -> [PDFHighlight] = { _ in [] }
  public var helpEntries: [(keys: String, action: String)] { PDFSession.helpEntries }

  public init(palette: RenderPalette, backingScale: CGFloat, layout: PDFPageLayout, renderer: PDFPageRenderer) {
    self.palette = palette
    self.backingScale = backingScale
    self.layout = layout
    self.renderer = renderer
  }

  public func draw(_ rect: CGRect, into bitmap: RasterBitmap, at origin: CGPoint) {
    guard rect.width > 0, rect.height > 0 else { return }
    let context = bitmap.context
    context.saveGState()
    defer { context.restoreGState() }
    context.translateBy(x: 0, y: CGFloat(bitmap.height))
    context.scaleBy(x: 1, y: -1)
    context.translateBy(x: origin.x, y: origin.y)
    context.clip(to: CGRect(origin: .zero, size: rect.size))
    context.translateBy(x: -rect.minX, y: -rect.minY)
    context.setFillColor(palette.pageBackground.cgColor)
    context.fill(rect)
    let shown = layout.pages(in: rect)
    let border = palette.border.cgColor
    let hairline = max(backingScale.rounded(), 1)
    var missing: [Int] = []
    for page in shown {
      let frame = layout.frames[page]
      context.setFillColor(border)
      context.fill(frame.insetBy(dx: -hairline, dy: -hairline))
      if let cached = renderer.image(for: page) {
        context.saveGState()
        context.translateBy(x: frame.minX, y: frame.maxY)
        context.scaleBy(x: 1, y: -1)
        context.interpolationQuality = .high
        context.draw(cached.image, in: CGRect(origin: .zero, size: frame.size))
        context.restoreGState()
        if cached.width != Int(frame.width) { missing.append(page) }
      } else {
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        context.fill(frame)
        missing.append(page)
      }
    }
    paint(highlights(shown), in: context, visible: rect)
    for page in missing {
      renderer.request(page, width: Int(layout.frames[page].width), height: Int(layout.frames[page].height))
    }
  }

  func paint(_ highlights: [PDFHighlight], in context: CGContext, visible: CGRect) {
    context.saveGState()
    defer { context.restoreGState() }
    let bar = max((backingScale * 1.5).rounded(), 2)
    for highlight in highlights {
      let rects = highlight.rects.filter { $0.intersects(visible) }
      guard !rects.isEmpty else { continue }
      let color: CGColor
      switch highlight.kind {
      case .selection: color = Self.selectionColor.cgColor
      case .match: color = Self.matchColor.cgColor
      case .currentMatch: color = Self.currentMatchColor.cgColor
      case .mark(let rgb): color = CGColor(srgbRed: rgb.r, green: rgb.g, blue: rgb.b, alpha: 0.4)
      }
      // Multiply, so the page's ink stays dark under the highlight, as a highlighter on paper.
      context.setBlendMode(.multiply)
      context.setFillColor(color)
      for rect in rects { context.fill(rect) }
      if case .mark(let rgb) = highlight.kind {
        context.setBlendMode(.normal)
        context.setFillColor(rgb.cgColor)
        for rect in rects { context.fill(CGRect(x: rect.minX, y: rect.maxY - bar, width: rect.width, height: bar)) }
      }
    }
  }
}
