import CoreGraphics
import TermDownCore

/// Draws the page area of a document kind that is not laid-out Markdown (a PDF), in place of the `Rasterizer`. The
/// frame source still draws the overlays and the status bar over it, with this palette and scale.
public protocol DocumentCanvas: AnyObject {
  var palette: RenderPalette { get }
  var backingScale: CGFloat { get }
  /// The keys the help overlay lists while this kind is shown.
  var helpEntries: [(keys: String, action: String)] { get }
  /// Draws `rect` of the page (page pixels, y down) into `bitmap` with its top-left at `origin` (bitmap pixels, y down).
  func draw(_ rect: CGRect, into bitmap: RasterBitmap, at origin: CGPoint)
}
