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

  /// Frames per second while the page is loading, after input, and after a frame that changed.
  public static let busyInterval: TimeInterval = 1.0 / 60
  /// Frames per second while nothing happens.
  public static let idleInterval: TimeInterval = 1.0 / 4
  /// How long after input or a changed frame the busy rate holds.
  public static let busyFor: TimeInterval = 1.2

  public let webView: WKWebView
  public private(set) var geometry: PageGeometry
  public private(set) var lastCapture: Capture?
  /// Whether occlusion detection could be turned off; without it an offscreen page may paint slowly.
  public private(set) var keepsPainting = false
  /// Each captured frame, with how it was captured.
  public var onFrame: (PageFrame, Capture) -> Void = { _, _ in }

  let window: NSWindow
  let container: NSView
  private var timer: DispatchSourceTimer?
  private var busyUntil = Date.distantPast
  private var capturing = false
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
    let selector = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
    guard webView.responds(to: selector) else { return false }
    webView.perform(selector, with: false)
    return true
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
      let size = geometry.pointSize
      if let edge = NSScreen.screens.map(\.frame).min(by: { $0.minX < $1.minX }) {
        window.setFrame(
          NSRect(x: edge.minX - size.width, y: edge.minY, width: size.width + 1, height: size.height), display: false)
      } else {
        window.setFrame(NSRect(x: -32000, y: -32000, width: size.width + 1, height: size.height), display: false)
      }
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

  /// Orders the window in and starts capturing.
  public func start() {
    window.orderFrontRegardless()
    let timer = DispatchSource.makeTimerSource(queue: .main)
    timer.setEventHandler { [weak self] in
      MainActor.assumeIsolated { self?.tick() }
    }
    timer.schedule(deadline: .now() + Self.busyInterval)
    timer.resume()
    self.timer = timer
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

  /// Holds the busy capture rate for a while: after input, or a frame that changed.
  public func busy() {
    busyUntil = Date().addingTimeInterval(Self.busyFor)
  }

  var interval: TimeInterval {
    Date() < busyUntil || webView.isLoading ? Self.busyInterval : Self.idleInterval
  }

  func tick() {
    if !capturing { capture() }
    timer?.schedule(deadline: .now() + interval)
  }

  /// Captures one frame: the window server's picture when it has one, else WebKit's snapshot.
  public func capture() {
    let geometry = geometry
    window.displayIfNeeded()
    let picture = windowPicture()
    if let picture, let frame = PageFrame(image: picture, width: geometry.pixelWidth, height: geometry.pixelHeight) {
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
          let frame = PageFrame(image: picture, width: geometry.pixelWidth, height: geometry.pixelHeight)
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
