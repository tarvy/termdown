import CoreGraphics
import TermDownCore
import TermDownDisplay
import TermDownRender

/// Draws the pane for an HTML page: the latest captured frame of the page above, termdown's status bar below, and
/// the note dialog over the page while a note is being typed. It is the frame source the display transport pulls
/// whole frames and patches from, so the page reaches the terminal by the same path as a Markdown preview.
public final class WebFrameSource: FrameSource {
  public var frame: PageFrame?
  public var palette: RenderPalette
  public var backingScale: CGFloat
  public var status: StatusBarContent?
  public var noteDialog: NoteDialogContent?

  public static let keyHints = ["m review   r reload   q quit   ? help", "q quit   ? help"]

  public init(palette: RenderPalette, backingScale: CGFloat) {
    self.palette = palette
    self.backingScale = backingScale
  }

  public func drawFrame(_ viewport: DisplayViewport, into bitmap: RasterBitmap) {
    drawPatch(viewport.frameRect, viewport: viewport, into: bitmap)
  }

  public func drawPatch(_ rect: PixelRect, viewport: DisplayViewport, into bitmap: RasterBitmap) {
    let context = bitmap.context
    if let content = rect.intersection(viewport.contentRect) {
      let local = CGRect(
        x: content.x - rect.x, y: bitmap.height - (content.y - rect.y) - content.height, width: content.width,
        height: content.height)
      if let frame, frame.width == viewport.frameWidth, frame.height == viewport.contentHeight {
        frame.copy(content, into: bitmap, at: (content.x - rect.x, content.y - rect.y))
      } else {
        context.setFillColor(palette.pageBackground.cgColor)
        context.fill(local)
      }
      if let noteDialog {
        NoteDialog(content: noteDialog, backingScale: backingScale).draw(
          palette: palette, in: viewport.contentRect.cgRect, clip: content.cgRect,
          origin: CGPoint(x: rect.x, y: rect.y), bitmap: bitmap)
      }
    }
    guard rect.intersection(viewport.statusBarRect) != nil else { return }
    let bar = viewport.statusBarRect.cgRect.offsetBy(dx: CGFloat(-rect.x), dy: CGFloat(-rect.y))
    guard let status else {
      context.setFillColor(palette.statusBarBackground.cgColor)
      context.fill(CGRect(x: bar.minX, y: CGFloat(bitmap.height) - bar.maxY, width: bar.width, height: bar.height))
      return
    }
    StatusBar(palette: palette, backingScale: backingScale, keyHintTiers: Self.keyHints).draw(
      status, in: bar, bitmap: bitmap)
  }
}
