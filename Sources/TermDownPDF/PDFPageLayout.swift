import CoreGraphics

/// One PDF page's shape: its crop box in PDF points (y up) and how the page is turned for display.
public struct PDFPageGeometry: Equatable, Sendable {
  public var box: CGRect
  /// 0, 90, 180 or 270, clockwise, as PDF's `/Rotate`.
  public var rotation: Int

  public init(box: CGRect, rotation: Int = 0) {
    self.box = box.standardized
    self.rotation = ((rotation % 360) + 360) % 360 / 90 * 90
  }

  var turned: Bool { rotation == 90 || rotation == 270 }

  /// The page's size as it is shown, in points.
  public var uprightSize: CGSize {
    turned ? CGSize(width: box.height, height: box.width) : box.size
  }

  /// A point in page space to the upright page (as shown), origin bottom-left, y up.
  public func upright(_ point: CGPoint) -> CGPoint {
    let x = point.x - box.minX
    let y = point.y - box.minY
    switch rotation {
    case 90: return CGPoint(x: y, y: box.width - x)
    case 180: return CGPoint(x: box.width - x, y: box.height - y)
    case 270: return CGPoint(x: box.height - y, y: x)
    default: return CGPoint(x: x, y: y)
    }
  }

  /// The inverse of `upright`.
  public func page(fromUpright point: CGPoint) -> CGPoint {
    let local: CGPoint
    switch rotation {
    case 90: local = CGPoint(x: box.width - point.y, y: point.x)
    case 180: local = CGPoint(x: box.width - point.x, y: box.height - point.y)
    case 270: local = CGPoint(x: point.y, y: box.height - point.x)
    default: local = point
    }
    return CGPoint(x: local.x + box.minX, y: local.y + box.minY)
  }
}

/// Pages stacked top to bottom in view pixels (y down), all at one scale that fits the widest page to the pane's
/// width, with a small gap between them and around them. Narrower pages are centred.
public struct PDFPageLayout: Equatable, Sendable {
  /// The gap between pages and around them, in points before the backing scale.
  public static let gapPoints: CGFloat = 8

  public let pages: [PDFPageGeometry]
  public let width: CGFloat
  public let gap: CGFloat
  /// View pixels per PDF point.
  public let scale: CGFloat
  public let frames: [CGRect]
  public let height: CGFloat

  public init(pages: [PDFPageGeometry], width: CGFloat, backingScale: CGFloat) {
    self.pages = pages
    self.width = max(width, 1)
    let gap = (Self.gapPoints * max(backingScale, 1)).rounded()
    self.gap = gap
    let widest = pages.map(\.uprightSize.width).max() ?? 0
    let available = max(self.width - gap * 2, 1)
    scale = widest > 0 ? available / widest : 1
    var frames: [CGRect] = []
    var y = gap
    for page in pages {
      let size = page.uprightSize
      let frameWidth = (size.width * scale).rounded()
      let frameHeight = max((size.height * scale).rounded(), 1)
      frames.append(
        CGRect(x: ((self.width - frameWidth) / 2).rounded(), y: y, width: frameWidth, height: frameHeight))
      y += frameHeight + gap
    }
    self.frames = frames
    height = pages.isEmpty ? 0 : y
  }

  /// The page whose frame holds `y`, or nil in a gap or outside the pages.
  public func page(at y: CGFloat) -> Int? {
    let index = nearestPage(to: y)
    guard frames.indices.contains(index), frames[index].minY <= y, y < frames[index].maxY else { return nil }
    return index
  }

  /// The page at `y`, or the nearer one when `y` is in a gap, above the first page or below the last.
  public func nearestPage(to y: CGFloat) -> Int {
    guard !frames.isEmpty else { return 0 }
    var low = 0
    var high = frames.count - 1
    while low < high {
      let mid = (low + high + 1) / 2
      if frames[mid].minY <= y { low = mid } else { high = mid - 1 }
    }
    let page = low
    if y >= frames[page].maxY, page + 1 < frames.count, y - frames[page].maxY > frames[page + 1].minY - y {
      return page + 1
    }
    return page
  }

  /// The pages any part of which is inside `rect`'s vertical span, top to bottom.
  public func pages(in rect: CGRect) -> [Int] {
    guard !frames.isEmpty, rect.height > 0 else { return [] }
    var result: [Int] = []
    var index = nearestPage(to: rect.minY)
    if index > 0, frames[index].minY > rect.minY { index -= 1 }
    while index < frames.count, frames[index].minY < rect.maxY {
      if frames[index].maxY > rect.minY { result.append(index) }
      index += 1
    }
    return result
  }

  /// A PDF point on `page` in view pixels.
  public func viewPoint(page: Int, _ point: CGPoint) -> CGPoint {
    let geometry = pages[page]
    let frame = frames[page]
    let upright = geometry.upright(point)
    return CGPoint(x: frame.minX + upright.x * scale, y: frame.minY + (geometry.uprightSize.height - upright.y) * scale)
  }

  /// A view point as a PDF point on `page`.
  public func pdfPoint(page: Int, _ point: CGPoint) -> CGPoint {
    let geometry = pages[page]
    let frame = frames[page]
    let upright = CGPoint(
      x: (point.x - frame.minX) / scale, y: geometry.uprightSize.height - (point.y - frame.minY) / scale)
    return geometry.page(fromUpright: upright)
  }

  /// A rect in `page`'s PDF space as the view rect that encloses it.
  public func viewRect(page: Int, _ rect: CGRect) -> CGRect {
    let corners = [
      CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
      CGPoint(x: rect.minX, y: rect.maxY), CGPoint(x: rect.maxX, y: rect.maxY),
    ].map { viewPoint(page: page, $0) }
    let xs = corners.map(\.x)
    let ys = corners.map(\.y)
    return CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
  }

  /// Where the view should scroll to keep `page` at the same place after a relayout: the page and how far down it the
  /// top of the view is, as a fraction of its height.
  public func anchor(at offset: CGFloat) -> (page: Int, fraction: CGFloat) {
    guard !frames.isEmpty else { return (0, 0) }
    let page = nearestPage(to: offset)
    let frame = frames[page]
    return (page, frame.height > 0 ? (offset - frame.minY) / frame.height : 0)
  }

  public func offset(for anchor: (page: Int, fraction: CGFloat)) -> CGFloat {
    guard frames.indices.contains(anchor.page) else { return 0 }
    let frame = frames[anchor.page]
    return frame.minY + anchor.fraction * frame.height
  }
}
