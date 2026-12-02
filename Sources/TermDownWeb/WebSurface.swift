// Adapted from leaf (MIT, Deepanshu Mishra): src/browser/surface.swift, the window placement just past the left edge
// of the displays, the window-server capture with WebKit's snapshot as the fallback, occlusion handling, and the busy
// and idle capture rates.

import AppKit
import Darwin
import WebKit

/// Keeps a web view painting in a window nobody sees, and captures its pixels for the pane.
///
/// The window sits just past the outer edge of the leftmost display, with one clear point of it inside. The window
/// server keeps a picture only of windows that touch a display, and reading that picture takes a millisecond or two,
/// where asking WebKit for a snapshot takes far longer. The point inside is empty, so nothing shows, and the window
/// ignores the mouse, so clicks pass through it. WebKit treats a window it believes hidden as off and stops painting,
/// so occlusion detection is turned off for the web view (see `keepPainting`).
@MainActor
public final class WebSurface {
  public enum Capture: String, Sendable {
    /// The window server's picture of the window (`CGWindowListCreateImage`).
    case windowServer
    /// `WKWebView.takeSnapshot`, used when the window server keeps no picture (displays asleep, say).
    case snapshot
  }

  public let webView: WKWebView
  public private(set) var geometry: PageGeometry
  public private(set) var lastCapture: Capture?
  /// Whether occlusion detection could be turned off; without it an offscreen page may paint slowly.
  public private(set) var keepsPainting = false
  /// Each captured frame, with how it was captured.
  public var onFrame: (PageFrame, Capture) -> Void = { _, _ in }
  /// Whether the terminal has stopped taking frames; nothing is captured until it takes them again.
  public var isPaused: () -> Bool = { false }
  public private(set) var pacing = CapturePacing()

  let window: NSWindow
  let container: NSView
  private var timer: DispatchSourceTimer?
  private var capturing = false
  /// A frame no longer shown, whose pixels the next capture reuses.
  private var spare: PageFrame?
  private var observer: NSObjectProtocol?

  public init(webView: WKWebView, geometry: PageGeometry) {
    self.webView = webView
    self.geometry = geometry
    window = NSWindow(
      contentRect: NSRect(x: -32000, y: -32000, width: 100, height: 100), styleMask: [.borderless],
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.ignoresMouseEvents = true
    window.isOpaque = false
    window.backgroundColor = .clear
    window.hasShadow = false
    // Not `sharingType = .none`: that would hide the window from screen recording, but the window server then keeps
    // no picture of it for termdown either, and every frame would come from WebKit's much slower snapshot.
    // On every space, so switching spaces never takes its picture away.
    window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
    container = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
    container.autoresizesSubviews = false
    window.contentView = container
    container.addSubview(webView)
    keepsPainting = Self.keepPainting(webView)
    place()
    observer = NotificationCenter.default.addObserver(
      forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.place() }
    }
  }

  /// Turns off WebKit's window occlusion detection, which would otherwise count this window as hidden, stop painting
  /// and slow the page's timers. The switch is private WebKit API (`_setWindowOcclusionDetectionEnabled:`), looked up
  /// by name and used only when the web view answers to it; without it the page still renders, just possibly slower.
  static func keepPainting(_ webView: WKWebView) -> Bool {
    PrivateSwitch.set(webView, "_setWindowOcclusionDetectionEnabled:", to: false)
  }

  /// The scale of the display the window lands on.
  public var screenScale: CGFloat { window.backingScaleFactor }

  /// Shows the page at a new size or scale.
  public func resize(_ geometry: PageGeometry) {
    self.geometry = geometry
    place()
    busy()
  }

  /// Puts the window just past the left edge of the leftmost display, with one clear point inside it. The display it
  /// lands on decides its scale, so a scale other than the one assumed sizes it again.
  func place() {
    for _ in 0..<2 {
      window.setFrame(Self.frame(for: geometry.pointSize, screens: NSScreen.screens.map(\.frame)), display: false)
      let scale = window.backingScaleFactor
      guard scale > 0, scale != geometry.screenScale else { break }
      geometry.screenScale = scale
    }
    let size = geometry.pointSize
    container.frame = NSRect(x: 0, y: 0, width: size.width + 1, height: size.height)
    webView.frame = NSRect(origin: .zero, size: size)
    // One CSS pixel covers `paneScale` captured pixels.
    webView.pageZoom = geometry.pageZoom
  }

  /// The window's frame: just past the left edge of the leftmost display, with its last, clear column of one point
  /// inside that display. A taller window is moved up or down so the column does not reach a display above or below.
  nonisolated static func frame(for size: CGSize, screens: [CGRect]) -> CGRect {
    guard let edge = screens.min(by: { $0.minX < $1.minX }) else {
      return CGRect(x: -32000, y: -32000, width: size.width + 1, height: size.height)
    }
    let others = screens.filter { $0 != edge }
    let candidates = [edge.minY, edge.maxY - size.height, edge.midY - size.height / 2]
    let y =
      candidates.first { y in
        let column = CGRect(x: edge.minX, y: y, width: 1, height: size.height)
        return !others.contains { $0.intersects(column) }
      } ?? edge.minY
    return CGRect(x: edge.minX - size.width, y: y, width: size.width + 1, height: size.height)
  }

  /// Orders the window in and starts capturing.
  public func start() {
    window.orderFrontRegardless()
    let timer = DispatchSource.makeTimerSource(queue: .main)
    timer.setEventHandler { [weak self] in
      MainActor.assumeIsolated { self?.tick() }
    }
    timer.resume()
    self.timer = timer
    schedule(after: CapturePacing.inputInterval)
    busy()
  }

  public func stop() {
    timer?.cancel()
    timer = nil
    if let observer { NotificationCenter.default.removeObserver(observer) }
    observer = nil
    window.orderOut(nil)
    window.contentView = nil
    window.close()
  }

  /// The reviewer did something: capture at the fast rate for a while.
  public func busy() {
    pacing.input()
    hurry()
  }

  /// The reviewer asked for a load: the fast rate, then the changing rate while it runs.
  public func loading() {
    pacing.loading()
    hurry()
  }

  /// When the next capture is due; nil before `start`.
  private(set) var nextCapture: Date?

  func schedule(after interval: TimeInterval) {
    guard let timer else { return }
    timer.schedule(deadline: .now() + interval)
    nextCapture = Date().addingTimeInterval(interval)
  }

  /// Brings a capture due later (the slow rate's second) forward to the rate the pacing asks for now, so the frame
  /// after input is not held back by the wait the idle page was on.
  func hurry() {
    let interval = pacing.interval()
    guard let nextCapture, nextCapture.timeIntervalSinceNow > interval else { return }
    schedule(after: interval)
  }

  public func loaded() {
    pacing.loaded()
  }

  /// Whether the frame just delivered differed from the one before, which sets the rate of the next captures.
  public func frameChanged(_ changed: Bool) {
    pacing.frame(changed: changed)
  }

  /// Hands back a frame nobody shows any more, so the next capture can draw into its pixels.
  public func recycle(_ frame: PageFrame) {
    guard frame.width == geometry.pixelWidth, frame.height == geometry.pixelHeight else { return }
    spare = frame
  }

  func tick() {
    pacing.paused = isPaused()
    if pacing.shouldCapture, !capturing { capture() }
    schedule(after: pacing.interval())
  }

  /// The terminal takes frames again: capture soon rather than after the paused second.
  public func resumed() {
    guard pacing.paused else { return }
    pacing.paused = false
    hurry()
  }

  /// A frame of the current size with `image` drawn in: the spare one when there is one.
  func frame(from image: CGImage, geometry: PageGeometry) -> PageFrame? {
    if let reused = spare, reused.width == geometry.pixelWidth, reused.height == geometry.pixelHeight {
      spare = nil
      reused.redraw(from: image)
      return reused
    }
    return PageFrame(image: image, width: geometry.pixelWidth, height: geometry.pixelHeight)
  }

  /// Captures one frame: the window server's picture when it has one, else WebKit's snapshot.
  public func capture() {
    let geometry = geometry
    window.displayIfNeeded()
    let picture = windowPicture()
    if let picture, let frame = frame(from: picture, geometry: geometry) {
      lastCapture = .windowServer
      onFrame(frame, .windowServer)
      return
    }
    capturing = true
    let configuration = WKSnapshotConfiguration()
    configuration.afterScreenUpdates = true
    webView.takeSnapshot(with: configuration) { [weak self] image, _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.capturing = false
        guard self.geometry == geometry,
          let picture = image?.cgImage(forProposedRect: nil, context: nil, hints: nil),
          let frame = self.frame(from: picture, geometry: geometry)
        else { return }
        self.lastCapture = .snapshot
        self.onFrame(frame, .snapshot)
      }
    }
  }

  typealias WindowImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?

  /// `CGWindowListCreateImage`, looked up at run time: it is deprecated (macOS 14 is the deployment target, where it
  /// still works) and may go away, in which case every frame comes from WebKit's snapshot instead.
  static let windowImage: WindowImage? = {
    guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return nil }
    return unsafeBitCast(symbol, to: WindowImage.self)
  }()

  /// The window server's picture of the web view, without the clear column; nil when it keeps none.
  func windowPicture() -> CGImage? {
    guard let create = Self.windowImage, window.windowNumber > 0, window.frame.width > 1 else { return nil }
    let options = CGWindowImageOption([.bestResolution, .boundsIgnoreFraming]).rawValue
    guard
      let image = create(
        .null, CGWindowListOption.optionIncludingWindow.rawValue, UInt32(window.windowNumber), options)?
        .takeRetainedValue()
    else { return nil }
    let share = geometry.pointSize.width / window.frame.width
    let width = Int((CGFloat(image.width) * share).rounded())
    guard width > 0, let cropped = image.cropping(to: CGRect(x: 0, y: 0, width: width, height: image.height)),
      !Self.blank(cropped)
    else { return nil }
    return cropped
  }

  /// Whether a picture is fully transparent, as the window server's is for a window it is not drawing.
  static func blank(_ image: CGImage) -> Bool {
    guard let data = image.dataProvider?.data as Data?, !data.isEmpty else { return true }
    let step = max(4, data.count / 64 / 4 * 4)
    return stride(from: 0, to: data.count, by: step).allSatisfy {
      data[$0] == 0 && data[min($0 + 3, data.count - 1)] == 0
    }
  }
}
