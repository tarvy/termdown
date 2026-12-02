import CoreGraphics
import Foundation
import PDFKit

/// Renders PDF pages to bitmaps on a background queue and keeps the latest bitmap of each page, within a memory
/// budget. The queue reads its own `PDFDocument`, opened from the same file, so the main thread's document (used for
/// text and hit testing) is never touched off the main thread.
///
/// Everything but the queue's own worker is used on the main thread only.
public final class PDFPageRenderer: @unchecked Sendable {
  /// Bytes of page bitmaps kept. A letter page at a 1600-pixel-wide pane is about 13 MB.
  public static let defaultBudget = 192 * 1024 * 1024

  struct Entry {
    var image: CGImage
    var width: Int
    var bytes: Int
  }

  struct Request: Hashable {
    var page: Int
    var width: Int
    var height: Int
  }

  /// Bytes one page's bitmap may take. A taller or wider page is drawn smaller and stretched to fit when shown.
  public static let defaultPageLimit = 48 * 1024 * 1024

  public let budget: Int
  public let pageLimit: Int
  /// Called on the main thread when a page's bitmap arrives.
  public var onRendered: ((Int) -> Void)?
  private(set) var entries: [Int: Entry] = [:]
  private var inFlight: Set<Request> = []
  /// Requests that drew nothing (a damaged page, a bitmap too big to allocate), not asked for again until a reset.
  private var failed: Set<Request> = []
  private var generation = 0
  private let worker: Worker
  private let queue = DispatchQueue(label: "termdown.pdf.render", qos: .userInitiated)
  /// The requests still wanted, read by the queue before each render so one scrolled past or resized away is skipped.
  private let wantedLock = NSLock()
  private var wanted: Set<Request> = []

  public init(url: URL, budget: Int = PDFPageRenderer.defaultBudget, pageLimit: Int = PDFPageRenderer.defaultPageLimit)
  {
    self.budget = budget
    self.pageLimit = pageLimit
    worker = Worker(url: url)
  }

  public var cachedBytes: Int { entries.values.reduce(0) { $0 + $1.bytes } }

  /// Renders asked for and not yet back.
  public var pending: Int { inFlight.count }

  /// The page's latest bitmap and the width it stands for, which may differ from the width shown after a resize. The
  /// bitmap itself is smaller when the page is over `pageLimit`.
  public func image(for page: Int) -> (image: CGImage, width: Int)? {
    entries[page].map { ($0.image, $0.width) }
  }

  /// The pixel size a page shown at `width` by `height` is drawn at: that size, or the largest of the same shape
  /// within `pageLimit`.
  func renderSize(width: Int, height: Int) -> (width: Int, height: Int) {
    let bytes = Double(width) * Double(height) * 4
    guard bytes > Double(pageLimit) else { return (width, height) }
    let scale = (Double(pageLimit) / bytes).squareRoot()
    return (max(Int(Double(width) * scale), 1), max(Int(Double(height) * scale), 1))
  }

  /// Asks for `page` shown at `width` by `height` pixels, unless that bitmap is already kept, on its way or failed. It
  /// replaces any request for the page at another size.
  public func request(_ page: Int, width: Int, height: Int) {
    guard width > 0, height > 0 else { return }
    if let entry = entries[page], entry.width == width { return }
    let request = Request(page: page, width: width, height: height)
    guard !failed.contains(request) else { return }
    wantedLock.withLock {
      wanted = wanted.filter { $0.page != page }
      wanted.insert(request)
    }
    guard !inFlight.contains(request) else { return }
    enqueue(request)
  }

  private func enqueue(_ request: Request) {
    inFlight.insert(request)
    let (page, width, height) = (request.page, request.width, request.height)
    let generation = generation
    let worker = worker
    let size = renderSize(width: width, height: height)
    queue.async { [weak self] in
      guard let self, self.isWanted(request) else {
        DispatchQueue.main.async { [weak self] in self?.skipped(request, generation: generation) }
        return
      }
      let image = worker.render(page: page, width: size.width, height: size.height)
      let box = ImageBox(image: image)
      DispatchQueue.main.async { [weak self] in
        self?.arrived(request, box.image, generation: generation)
      }
    }
  }

  /// Forgets requests for pages other than `pages`, so renders for pages scrolled past are skipped.
  public func keepRequests(for pages: Set<Int>) {
    wantedLock.withLock { wanted = wanted.filter { pages.contains($0.page) } }
  }

  /// The pages with a render still wanted.
  var wantedPages: Set<Int> {
    wantedLock.withLock { Set(wanted.map(\.page)) }
  }

  private func isWanted(_ request: Request) -> Bool {
    wantedLock.withLock { wanted.contains(request) }
  }

  /// A render the queue skipped as no longer wanted. Asked for again meanwhile (while it was still on its way, so
  /// `request` did not queue it), it is queued now.
  private func skipped(_ request: Request, generation: Int) {
    guard generation == self.generation else { return }
    inFlight.remove(request)
    if isWanted(request) { enqueue(request) }
  }

  private func arrived(_ request: Request, _ image: CGImage?, generation: Int) {
    inFlight.remove(request)
    guard generation == self.generation else { return }
    wantedLock.withLock { _ = wanted.remove(request) }
    guard let image else {
      failed.insert(request)
      return
    }
    entries[request.page] = Entry(image: image, width: request.width, bytes: image.bytesPerRow * image.height)
    onRendered?(request.page)
  }

  /// Holds renders back until `resume` (tests).
  func pause() {
    queue.suspend()
  }

  func resume() {
    queue.resume()
  }

  /// Drops bitmaps, farthest from `focus` first, until the kept ones fit the budget. Pages in `keep` stay.
  public func trim(keeping keep: Set<Int>, focus: Int) {
    var total = cachedBytes
    guard total > budget else { return }
    let candidates = entries.keys.filter { !keep.contains($0) }.sorted { abs($0 - focus) > abs($1 - focus) }
    for page in candidates where total > budget {
      total -= entries[page]?.bytes ?? 0
      entries[page] = nil
    }
  }

  /// The file changed: forget every bitmap and read the file again for the next render.
  public func reset() {
    generation += 1
    entries = [:]
    inFlight = []
    failed = []
    wantedLock.withLock { wanted = [] }
    let worker = worker
    queue.async { worker.reopen() }
  }

  /// Waits until every render asked for so far has run (tests).
  public func drain() {
    queue.sync {}
  }

  struct ImageBox: @unchecked Sendable {
    let image: CGImage?
  }

  /// The queue's side: its own document, reopened now and then so PDFKit's caches do not grow without bound.
  final class Worker: @unchecked Sendable {
    static let reopenAfter = 48

    let url: URL
    private var document: PDFDocument?
    private var renders = 0

    init(url: URL) {
      self.url = url
    }

    func reopen() {
      document = nil
      renders = 0
    }

    func render(page index: Int, width: Int, height: Int) -> CGImage? {
      if document == nil || renders >= Self.reopenAfter {
        document = PDFDocument(url: url)
        renders = 0
      }
      renders += 1
      guard let document, index >= 0, index < document.pageCount, let page = document.page(at: index) else {
        return nil
      }
      return autoreleasepool { Self.draw(page, width: width, height: height) }
    }

    /// The page as shown (turned by its rotation), on white, filling `width` by `height` pixels.
    static func draw(_ page: PDFPage, width: Int, height: Int) -> CGImage? {
      guard let space = CGColorSpace(name: CGColorSpace.sRGB),
        let context = CGContext(
          data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      else { return nil }
      context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
      context.fill(CGRect(x: 0, y: 0, width: width, height: height))
      let geometry = PDFPageGeometry(box: page.bounds(for: .cropBox), rotation: page.rotation)
      let size = geometry.uprightSize
      guard size.width > 0, size.height > 0 else { return context.makeImage() }
      context.interpolationQuality = .high
      context.setShouldAntialias(true)
      context.scaleBy(x: CGFloat(width) / size.width, y: CGFloat(height) / size.height)
      // PDFKit turns the page by its rotation and moves the crop box to the origin itself.
      page.draw(with: .cropBox, to: context)
      return context.makeImage()
    }
  }
}
