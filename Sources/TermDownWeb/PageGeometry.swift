import CoreGraphics

/// How the pane's pixels map onto the web page. The pane shows `pixelWidth` x `pixelHeight` device pixels at
/// `paneScale` pixels per CSS pixel (2 on a Retina pane). The offscreen window sits on a display with its own
/// `screenScale`, so the web view is sized in that display's points and zoomed by `pageZoom` to make its captured
/// pixels match the pane's one for one.
public struct PageGeometry: Equatable, Sendable {
  public var pixelWidth: Int
  public var pixelHeight: Int
  public var paneScale: CGFloat
  public var screenScale: CGFloat

  public init(pixelWidth: Int, pixelHeight: Int, paneScale: CGFloat, screenScale: CGFloat) {
    self.pixelWidth = max(pixelWidth, 1)
    self.pixelHeight = max(pixelHeight, 1)
    self.paneScale = paneScale.isFinite && paneScale > 0 ? paneScale : 1
    self.screenScale = screenScale.isFinite && screenScale > 0 ? screenScale : 1
  }

  /// The web view's size in window points.
  public var pointSize: CGSize {
    CGSize(width: CGFloat(pixelWidth) / screenScale, height: CGFloat(pixelHeight) / screenScale)
  }

  /// The web view's page zoom, so one CSS pixel covers `paneScale` captured pixels.
  public var pageZoom: CGFloat { paneScale / screenScale }

  /// The page's viewport in CSS pixels.
  public var cssSize: CGSize {
    CGSize(width: CGFloat(pixelWidth) / paneScale, height: CGFloat(pixelHeight) / paneScale)
  }

  /// A pane pixel (from the pane's top left) as a point in the page's viewport, in CSS pixels; nil outside the page.
  public func cssPoint(fromPane point: CGPoint) -> CGPoint? {
    guard point.x >= 0, point.y >= 0, point.x < CGFloat(pixelWidth), point.y < CGFloat(pixelHeight) else {
      return nil
    }
    return CGPoint(x: (point.x + 0.5) / paneScale, y: (point.y + 0.5) / paneScale)
  }

  /// A pane pixel as a viewport point, clamped to the page, for a drag that leaves it.
  public func clampedCSSPoint(fromPane point: CGPoint) -> CGPoint {
    let x = min(max(point.x, 0), CGFloat(pixelWidth - 1))
    let y = min(max(point.y, 0), CGFloat(pixelHeight - 1))
    return CGPoint(x: (x + 0.5) / paneScale, y: (y + 0.5) / paneScale)
  }

  /// A distance in pane pixels as CSS pixels.
  public func css(pixels: CGFloat) -> CGFloat { pixels / paneScale }

  /// A distance in CSS pixels as whole pane pixels.
  public func pixels(css: CGFloat) -> Int { Int((css * paneScale).rounded()) }
}
