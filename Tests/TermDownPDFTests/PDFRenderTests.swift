import CoreGraphics
import Foundation
import TermDownCore
import TermDownInteraction
import TermDownRender
import XCTest

@testable import TermDownPDF

@MainActor
final class PDFRenderTests: XCTestCase {
  var folder: TemporaryFolder!
  var file: URL!

  override func setUp() async throws {
    folder = try TemporaryFolder()
    file = folder.file("doc.pdf")
    PDFFixture.write([["Ink on the first page."], ["Ink on the second page."], ["Third."]], to: file)
  }

  /// Runs the main queue until `done` or a second has passed.
  func wait(until done: () -> Bool) {
    let deadline = Date().addingTimeInterval(2)
    while !done(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
  }

  func darkPixels(_ image: CGImage) -> Int {
    guard let bitmap = RasterBitmap(width: image.width, height: image.height) else { return 0 }
    bitmap.context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    var count = 0
    for y in stride(from: 0, to: image.height, by: 2) {
      for x in stride(from: 0, to: image.width, by: 2) where (bitmap.pixel(x: x, y: y)?.r ?? 255) < 128 { count += 1 }
    }
    return count
  }

  func testPagesRenderInTheBackgroundAtTheAskedSize() throws {
    let renderer = PDFPageRenderer(url: file)
    var arrived: [Int] = []
    renderer.onRendered = { arrived.append($0) }
    renderer.request(1, width: 300, height: 400)
    renderer.request(1, width: 300, height: 400)
    wait(until: { !arrived.isEmpty })
    XCTAssertEqual(arrived, [1], "a request already on its way is not repeated")
    let rendered = try XCTUnwrap(renderer.image(for: 1))
    XCTAssertEqual(rendered.width, 300)
    XCTAssertEqual(rendered.image.height, 400)
    XCTAssertGreaterThan(darkPixels(rendered.image), 20, "the page's text is drawn")
  }

  func testTheCacheStaysInItsBudgetKeepingShownPages() throws {
    let renderer = PDFPageRenderer(url: file, budget: 600 * 800 * 4 + 1)
    var arrived = 0
    renderer.onRendered = { _ in arrived += 1 }
    for page in 0..<3 { renderer.request(page, width: 600, height: 800) }
    wait(until: { arrived == 3 })
    XCTAssertEqual(renderer.cachedBytes, 3 * 600 * 800 * 4)
    renderer.trim(keeping: [2], focus: 2)
    XCTAssertNotNil(renderer.image(for: 2))
    XCTAssertNil(renderer.image(for: 0), "the page farthest from the view goes first")
    XCTAssertLessThanOrEqual(renderer.cachedBytes, renderer.budget)
  }

  func testAResetDropsBitmapsAndLateArrivals() throws {
    let renderer = PDFPageRenderer(url: file)
    var arrived = 0
    renderer.onRendered = { _ in arrived += 1 }
    renderer.request(0, width: 100, height: 100)
    renderer.reset()
    renderer.drain()
    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    XCTAssertEqual(arrived, 0)
    XCTAssertNil(renderer.image(for: 0))
  }

  func testTheCanvasDrawsWhitePagesOnThePaneBackgroundThenThePage() throws {
    let palette = RenderPalette.fallback(dark: true)
    let session = try XCTUnwrap(
      PDFSession(
        url: file, geometry: ViewGeometryFixture.pane, backingScale: 1, palette: palette,
        environment: .init(openURL: { _ in true }, copyOnSelect: { false })))
    var redrawn: [CGRect] = []
    session.onRedraw = { redrawn.append($0) }
    let bitmap = try XCTUnwrap(RasterBitmap(width: 400, height: 300))
    session.canvas.draw(CGRect(x: 0, y: 0, width: 400, height: 300), into: bitmap, at: .zero)
    let frame = session.layout.frames[0]
    let background = try XCTUnwrap(bitmap.pixel(x: 2, y: 2))
    XCTAssertLessThan(background.r, 100, "the dark pane shows around the page")
    let paper = try XCTUnwrap(bitmap.pixel(x: Int(frame.maxX) - 3, y: Int(frame.minY) + 3))
    XCTAssertEqual(paper.r, 255, "a page not yet rendered is blank paper")
    wait(until: { !redrawn.isEmpty })
    XCTAssertEqual(redrawn.first, frame, "the page redraws when its bitmap arrives")
    session.canvas.draw(CGRect(x: 0, y: 0, width: 400, height: 300), into: bitmap, at: .zero)
    var ink = 0
    for y in Int(frame.minY)..<min(Int(frame.maxY), 300) {
      for x in Int(frame.minX)..<Int(frame.maxX) where (bitmap.pixel(x: x, y: y)?.r ?? 255) < 100 { ink += 1 }
    }
    XCTAssertGreaterThan(ink, 20, "the page's text is shown")
  }
}

enum ViewGeometryFixture {
  static let pane = ViewGeometry(width: 400, contentHeight: 300, rowHeight: 20)
}
