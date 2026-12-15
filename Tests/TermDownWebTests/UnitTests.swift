import CoreGraphics
import JavaScriptCore
import TermDownCore
import TermDownDisplay
import TermDownRender
import XCTest

@testable import TermDownWeb

final class PageGeometryTests: XCTestCase {
  func testRetinaPaneOnARetinaDisplayNeedsNoZoom() {
    let geometry = PageGeometry(pixelWidth: 1600, pixelHeight: 1000, paneScale: 2, screenScale: 2)
    XCTAssertEqual(geometry.pointSize, CGSize(width: 800, height: 500))
    XCTAssertEqual(geometry.pageZoom, 1)
    XCTAssertEqual(geometry.cssSize, CGSize(width: 800, height: 500))
  }

  func testRetinaPaneOnAPlainDisplayZoomsSoPixelsStillMatch() {
    let geometry = PageGeometry(pixelWidth: 1600, pixelHeight: 1000, paneScale: 2, screenScale: 1)
    XCTAssertEqual(geometry.pointSize, CGSize(width: 1600, height: 1000))
    XCTAssertEqual(geometry.pageZoom, 2)
    XCTAssertEqual(geometry.cssSize, CGSize(width: 800, height: 500))
  }

  func testPanePixelsMapToCSSPointsAtTheirCentres() {
    let geometry = PageGeometry(pixelWidth: 1600, pixelHeight: 1000, paneScale: 2, screenScale: 2)
    XCTAssertEqual(geometry.cssPoint(fromPane: CGPoint(x: 0, y: 0)), CGPoint(x: 0.25, y: 0.25))
    XCTAssertEqual(geometry.cssPoint(fromPane: CGPoint(x: 401, y: 99)), CGPoint(x: 200.75, y: 49.75))
    XCTAssertNil(geometry.cssPoint(fromPane: CGPoint(x: 1600, y: 10)))
    XCTAssertNil(geometry.cssPoint(fromPane: CGPoint(x: 10, y: 1000)), "the status bar is not the page")
    XCTAssertEqual(geometry.clampedCSSPoint(fromPane: CGPoint(x: -5, y: 5000)), CGPoint(x: 0.25, y: 499.75))
    XCTAssertEqual(geometry.css(pixels: 34), 17)
    XCTAssertEqual(geometry.pixels(css: 17.2), 34)
  }

  func testBadScalesFallBackToOne() {
    let geometry = PageGeometry(pixelWidth: 0, pixelHeight: -3, paneScale: .nan, screenScale: 0)
    XCTAssertEqual(geometry.pixelWidth, 1)
    XCTAssertEqual(geometry.pageZoom, 1)
  }
}

final class FrameDiffTests: XCTestCase {
  /// A frame of horizontal stripes: each row a colour from `rows`, so rows are told apart by colour.
  func frame(_ rows: [UInt8], width: Int = 64) throws -> PageFrame {
    let frame = try XCTUnwrap(PageFrame(width: width, height: rows.count))
    let data = try XCTUnwrap(frame.bitmap.context.data).assumingMemoryBound(to: UInt8.self)
    for (y, value) in rows.enumerated() {
      for x in 0..<width {
        let offset = y * frame.bitmap.bytesPerRow + x * 4
        data[offset] = value
        data[offset + 1] = value &* 3
        data[offset + 2] = 255 &- value
        data[offset + 3] = 255
      }
    }
    frame.rehash()
    return frame
  }

  func set(_ frame: PageFrame, x: Int, y: Int, to value: UInt8) {
    let data = frame.bitmap.context.data!.assumingMemoryBound(to: UInt8.self)
    data[y * frame.bitmap.bytesPerRow + x * 4] = value
    frame.rehash()
  }

  func testNoOldFrameOrAnotherSizeMeansAFullFrame() throws {
    let new = try frame(Array(0..<40))
    XCTAssertNil(FrameDiff.change(from: nil, to: new))
    XCTAssertNil(FrameDiff.change(from: try frame(Array(0..<41)), to: new))
  }

  func testIdenticalFramesSendNothing() throws {
    let rows = (0..<40).map { UInt8($0 * 5) }
    let change = try XCTUnwrap(FrameDiff.change(from: try frame(rows), to: try frame(rows)))
    XCTAssertTrue(change.isEmpty)
  }

  func testAChangedPixelIsSentAsOneTileWideBand() throws {
    let rows = (0..<40).map { UInt8($0 * 5) }
    let old = try frame(rows)
    let new = try frame(rows)
    set(new, x: 37, y: 20, to: 1)
    set(new, x: 40, y: 22, to: 1)
    let change = try XCTUnwrap(FrameDiff.change(from: old, to: new))
    XCTAssertEqual(change.shift, 0)
    XCTAssertEqual(change.rects, [PixelRect(x: 32, y: 20, width: 16, height: 3)])
  }

  func testDistantChangesAreSeparateBands() throws {
    let rows = (0..<60).map { UInt8($0 * 3) }
    let old = try frame(rows)
    let new = try frame(rows)
    set(new, x: 0, y: 2, to: 9)
    set(new, x: 63, y: 50, to: 9)
    let change = try XCTUnwrap(FrameDiff.change(from: old, to: new))
    XCTAssertEqual(
      change.rects, [PixelRect(x: 0, y: 2, width: 16, height: 1), PixelRect(x: 48, y: 50, width: 16, height: 1)])
  }

  func testAScrollIsFoundFromTheRowsAndOnlyTheNewRowsAreSent() throws {
    let page = (0..<100).map { UInt8($0 * 2 + 1) }
    let old = try frame(Array(page[0..<40]))
    let new = try frame(Array(page[12..<52]))
    let change = try XCTUnwrap(FrameDiff.change(from: old, to: new))
    XCTAssertEqual(change.shift, 12)
    XCTAssertEqual(change.rects, [PixelRect(x: 0, y: 28, width: 64, height: 12)])
  }

  func testScrollingUpAndAFixedHeaderThatStays() throws {
    let page = (0..<100).map { UInt8($0 * 2 + 1) }
    var oldRows = Array(page[30..<70])
    var newRows = Array(page[20..<60])
    // A fixed header: the same four rows at the top of both frames.
    for y in 0..<4 {
      oldRows[y] = 250
      newRows[y] = 250
    }
    let change = try XCTUnwrap(FrameDiff.change(from: try frame(oldRows), to: try frame(newRows), hint: -10))
    XCTAssertEqual(change.shift, -10)
    XCTAssertEqual(change.rects, [PixelRect(x: 0, y: 0, width: 64, height: 14)])
  }

  func testRowsOfOneColourDoNotFakeAScroll() throws {
    let old = try frame([UInt8](repeating: 7, count: 30))
    let new = try frame([UInt8](repeating: 7, count: 30))
    set(new, x: 3, y: 10, to: 0)
    let change = try XCTUnwrap(FrameDiff.change(from: old, to: new))
    XCTAssertEqual(change.shift, 0)
    XCTAssertEqual(change.rects.count, 1)
  }

  func testCopyWritesTheRectIntoAnotherBitmap() throws {
    let source = try frame((0..<20).map { UInt8($0 * 10) }, width: 32)
    let target = try XCTUnwrap(RasterBitmap(width: 8, height: 4))
    source.copy(PixelRect(x: 4, y: 6, width: 8, height: 4), into: target, at: (0, 0))
    XCTAssertEqual(target.pixel(x: 0, y: 0)?.r, 60)
    XCTAssertEqual(target.pixel(x: 7, y: 3)?.r, 90)
  }
}

final class NavigationPolicyTests: XCTestCase {
  let current = URL(fileURLWithPath: "/docs/report.html")
  let root = URL(fileURLWithPath: "/docs", isDirectory: true)

  func decide(
    _ address: String, main: Bool = true, user: Bool = true, canLeave: Bool = true, apps: AppLinks = .none
  ) -> NavigationDecision {
    NavigationPolicy.decide(
      URL(string: address), isMainFrame: main, current: current, root: root, userInitiated: user,
      canLeave: canLeave, isSafeLocalFile: { $0.pathExtension == "pdf" }, appLinks: apps)
  }

  func testThePageItselfAndItsAnchorsLoad() {
    XCTAssertEqual(decide("file:///docs/report.html"), .allow)
    XCTAssertEqual(decide("file:///docs/report.html#details", user: false), .allow)
    XCTAssertEqual(decide("about:blank"), .allow)
  }

  func testOtherPagesInTheFolderLoadOnlyFromAClickAndNotDuringReview() {
    XCTAssertEqual(decide("file:///docs/appendix.html"), .allow)
    XCTAssertEqual(decide("file:///docs/more/appendix.html"), .allow)
    XCTAssertEqual(decide("file:///docs/appendix.html", user: false), .cancel, "a script or refresh cannot move it")
    XCTAssertEqual(decide("file:///docs/appendix.html", canLeave: false), .refuse(NavigationPolicy.leaveReviewMessage))
    XCTAssertEqual(decide("file:///docs/appendix.html", user: false, canLeave: false), .cancel)
  }

  func testPagesOutsideTheFolderNeverLoad() {
    XCTAssertEqual(decide("file:///etc/other.html"), .refuse(NavigationPolicy.outsideFolderMessage))
    XCTAssertEqual(decide("file:///docs-old/other.html"), .refuse(NavigationPolicy.outsideFolderMessage))
    XCTAssertEqual(decide("file:///docs/../etc/other.html"), .refuse(NavigationPolicy.outsideFolderMessage))
    XCTAssertEqual(decide("file:///etc/other.html", user: false), .cancel)
  }

  func testWebLinksOpenInTheirOwnAppOnlyWhenClicked() {
    let url = URL(string: "https://example.com/x")!
    XCTAssertEqual(decide("https://example.com/x"), .openExternally(url))
    XCTAssertEqual(decide("https://example.com/x", user: false), .cancel)
    XCTAssertEqual(decide("mailto:a@example.com"), .openExternally(URL(string: "mailto:a@example.com")!))
  }

  /// By default only the browser and mail schemes leave termdown, even from a click: never a share, a remote login or
  /// an app.
  func testOtherSchemesAreOffByDefault() {
    let apps = AppLinks(schemes: .none, hasApp: { _ in true })
    for scheme in ["smb", "ssh", "vnc", "x-apple.systempreferences", "myapp"] {
      let address = scheme + "://go"
      XCTAssertEqual(
        decide(address, apps: apps),
        .refuse("\(scheme): links are off; termdown config set link-schemes \(scheme) turns them on"), address)
      XCTAssertEqual(decide(address, user: false, apps: apps), .cancel, address)
    }
  }

  /// A scheme the setting names opens in its app from a click, only when macOS has an app for it, and never by itself.
  func testNamedAppSchemesOpenFromAClick() {
    let apps = AppLinks(schemes: LinkSchemes(setting: "myapp,vscode")!, hasApp: { $0.scheme == "myapp" })
    XCTAssertEqual(decide("myapp://focus/pane", apps: apps), .openExternally(URL(string: "myapp://focus/pane")!))
    XCTAssertEqual(decide("myapp://focus/pane", user: false, apps: apps), .cancel)
    XCTAssertEqual(decide("myapp://focus/pane", main: false, apps: apps), .cancel, "never in a frame")
    XCTAssertEqual(decide("vscode://file/a", apps: apps), .refuse("No app on this Mac opens vscode: links"))
  }

  func testScriptAndInlineSchemesNeverOpenWhateverTheSetting() {
    let apps = AppLinks(schemes: LinkSchemes(setting: "*")!, hasApp: { _ in true })
    for address in ["javascript:alert(1)", "vbscript:x", "data:text/html,hi", "blob:file:///x", "about:config"] {
      XCTAssertEqual(decide(address, apps: apps), .cancel, address)
    }
  }

  func testFramesLoadOnlyLocalFilesInTheFolder() {
    XCTAssertEqual(decide("about:blank", main: false, user: false), .allow)
    XCTAssertEqual(decide("about:srcdoc", main: false, user: false), .allow)
    XCTAssertEqual(decide("file:///docs/frame.html", main: false, user: false), .allow)
    XCTAssertEqual(decide("file:///etc/frame.html", main: false, user: false), .cancel)
    XCTAssertEqual(decide("https://example.com/x", main: false, user: false), .cancel)
    XCTAssertEqual(decide("smb://server/share", main: false), .cancel)
  }

  func testLocalFilesOpenOnlyWhenSafe() {
    XCTAssertEqual(decide("file:///docs/data.pdf"), .openExternally(URL(fileURLWithPath: "/docs/data.pdf")))
    XCTAssertEqual(decide("file:///docs/run.sh"), .refuse("run.sh is not opened from a page"))
    XCTAssertEqual(decide("file:///docs/run.sh", user: false), .cancel)
    XCTAssertEqual(decide("javascript:alert(1)"), .cancel)
  }
}

/// The page script's text-quote functions, run in JavaScriptCore on plain strings.
final class QuoteAnchoringTests: XCTestCase {
  var context: JSContext!

  override func setUpWithError() throws {
    context = try XCTUnwrap(JSContext())
    context.exceptionHandler = { _, exception in XCTFail("script threw: \(exception?.toString() ?? "")") }
    context.evaluateScript(PageScript.textSource)
  }

  func quote(_ text: String, _ start: Int, _ end: Int) -> [String: String]? {
    context.objectForKeyedSubscript("__termdownText").invokeMethod("quote", withArguments: [text, start, end])
      .toDictionary() as? [String: String]
  }

  func anchor(_ text: String, _ selector: [String: String], hint: [String: Int]? = nil) -> [Int]? {
    let result = context.objectForKeyedSubscript("__termdownText").invokeMethod(
      "anchor", withArguments: [text, selector, hint as Any? ?? NSNull()])
    guard let body = result?.toDictionary(), let start = body["start"] as? Int, let end = body["end"] as? Int else {
      return nil
    }
    return [start, end]
  }

  let text =
    "Build times fell by 38 percent after the cache moved to local disks. The slowest target is the suite. "
    + "Paragraph seven repeats a phrase: the cache moved to local disks. That phrase also appears above."

  func testQuoteTrimsSpacesAndTakesThirtyTwoCharactersEachSide() throws {
    let start = (text as NSString).range(of: "the cache").location
    let selector = try XCTUnwrap(quote(text, start - 1, start + 30))
    XCTAssertEqual(selector["exact"], "the cache moved to local disks")
    XCTAssertEqual(selector["prefix"], " times fell by 38 percent after ")
    XCTAssertEqual(selector["prefix"]?.count, 32)
    XCTAssertEqual(selector["suffix"], ". The slowest target is the suit")
    XCTAssertNil(quote("   ", 0, 3))
  }

  func testRepeatedTextIsToldApartByItsContext() throws {
    let second = (text as NSString).range(of: "the cache", options: .backwards).location
    let selector = try XCTUnwrap(quote(text, second, second + 30))
    XCTAssertEqual(anchor(text, selector), [second, second + 30])
    let first = (text as NSString).range(of: "the cache").location
    let earlier = try XCTUnwrap(quote(text, first, first + 30))
    XCTAssertEqual(anchor(text, earlier), [first, first + 30])
  }

  func testTheQuoteIsFoundAgainAfterTheTextAroundItChanges() throws {
    let first = (text as NSString).range(of: "the cache").location
    let selector = try XCTUnwrap(quote(text, first, first + 30))
    let edited = "Intro added above. " + text.replacingOccurrences(of: "38 percent", with: "about 40 percent")
    let moved = (edited as NSString).range(of: "the cache").location
    XCTAssertEqual(anchor(edited, selector), [moved, moved + 30])
  }

  func testAHintPrefersMatchesInsideTheNamedElement() throws {
    let second = (text as NSString).range(of: "the cache", options: .backwards).location
    let bare = ["exact": "the cache moved to local disks", "prefix": "", "suffix": ""]
    XCTAssertEqual(anchor(text, bare, hint: ["start": second - 5, "end": text.count]), [second, second + 30])
  }

  func testAQuoteWhoseTextIsGoneDoesNotAnchor() {
    XCTAssertNil(anchor(text, ["exact": "remote caching", "prefix": "", "suffix": ""]))
    XCTAssertNil(anchor(text, ["exact": "", "prefix": "", "suffix": ""]))
  }
}

final class CapturePacingTests: XCTestCase {
  let start = Date(timeIntervalSinceReferenceDate: 1000)

  func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

  func testInputHoldsTheFastRateForAWhile() {
    var pacing = CapturePacing()
    XCTAssertEqual(pacing.interval(at: start), CapturePacing.idleInterval)
    pacing.input(at: start)
    XCTAssertEqual(pacing.interval(at: at(1)), CapturePacing.inputInterval)
    XCTAssertEqual(pacing.interval(at: at(1.3)), CapturePacing.idleInterval)
  }

  /// An animation keeps changing frames with no input: capture drops to the changing rate, not the input rate.
  func testAPageChangingByItselfIsCapturedAtTheLowerRate() {
    var pacing = CapturePacing()
    for tick in 0..<100 {
      let now = at(Double(tick) / 10)
      pacing.frame(changed: true, at: now)
      XCTAssertEqual(pacing.interval(at: now), CapturePacing.changingInterval)
    }
  }

  func testUnchangedFramesSlowToTheRestingRate() {
    var pacing = CapturePacing()
    pacing.frame(changed: true, at: start)
    for tick in 1...CapturePacing.restAfter {
      XCTAssertEqual(pacing.interval(at: at(2)), CapturePacing.idleInterval, "frame \(tick)")
      pacing.frame(changed: false, at: at(2))
    }
    XCTAssertEqual(pacing.interval(at: at(3)), CapturePacing.restingInterval)
    pacing.input(at: at(3))
    XCTAssertEqual(pacing.interval(at: at(3.1)), CapturePacing.inputInterval)
  }

  func testALoadKeepsTheChangingRateUntilItFinishes() {
    var pacing = CapturePacing()
    pacing.loading(at: start)
    for _ in 0..<10 { pacing.frame(changed: false, at: at(2)) }
    XCTAssertEqual(pacing.interval(at: at(2)), CapturePacing.changingInterval)
    XCTAssertEqual(pacing.interval(at: at(6)), CapturePacing.restingInterval, "a load that never ends stops counting")
    pacing.loaded()
    XCTAssertEqual(pacing.interval(at: at(2.5)), CapturePacing.idleInterval)
  }

  func testNothingIsCapturedWhilePaused() {
    var pacing = CapturePacing()
    pacing.input(at: start)
    pacing.paused = true
    XCTAssertFalse(pacing.shouldCapture)
    XCTAssertEqual(pacing.interval(at: start), CapturePacing.restingInterval)
  }
}

final class FrameReuseTests: XCTestCase {
  func testAFrameIsRedrawnInPlaceFromANewImage() throws {
    let first = try XCTUnwrap(PageFrame(width: 4, height: 2))
    let red = try XCTUnwrap(image(red: 255))
    XCTAssertTrue(first.redraw(from: red))
    let hashes = first.rowHashes
    let blue = try XCTUnwrap(image(red: 0))
    let storage = first.bitmap.context.data
    XCTAssertTrue(first.redraw(from: blue))
    XCTAssertEqual(first.bitmap.context.data, storage, "the same pixels are reused")
    XCTAssertNotEqual(first.rowHashes, hashes)
  }

  func image(red: UInt8) -> CGImage? {
    let context = CGContext(
      data: nil, width: 4, height: 2, bitsPerComponent: 8, bytesPerRow: 16, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    context?.setFillColor(red: CGFloat(red) / 255, green: 0, blue: 1 - CGFloat(red) / 255, alpha: 1)
    context?.fill(CGRect(x: 0, y: 0, width: 4, height: 2))
    return context?.makeImage()
  }
}

final class WindowPlacementTests: XCTestCase {
  let size = CGSize(width: 800, height: 1200)

  func testTheWindowSitsJustLeftOfTheLeftmostDisplay() {
    let main = CGRect(x: 0, y: 0, width: 1512, height: 982)
    let left = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
    let frame = WebSurface.frame(for: size, screens: [main, left])
    XCTAssertEqual(frame.maxX, left.minX + 1, "one point inside")
    XCTAssertEqual(frame.width, size.width + 1)
    XCTAssertFalse(main.intersects(frame))
  }

  /// A display stacked above the leftmost one, sharing its left edge: the clear column must not reach it.
  func testTheColumnStaysOffADisplayAboveOrBelow() {
    let bottom = CGRect(x: 0, y: 0, width: 1512, height: 982)
    let top = CGRect(x: 0, y: 982, width: 1920, height: 1080)
    let frame = WebSurface.frame(for: size, screens: [bottom, top])
    let column = CGRect(x: frame.maxX - 1, y: frame.minY, width: 1, height: frame.height)
    XCTAssertFalse(top.intersects(column), "\(frame)")
    XCTAssertTrue(bottom.intersects(column))
  }
}
