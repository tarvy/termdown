import CoreGraphics
import XCTest

@testable import TermDownPDF

final class PDFPageLayoutTests: XCTestCase {
  let letter = PDFPageGeometry(box: CGRect(x: 0, y: 0, width: 612, height: 792))

  func testPagesFitTheWidthAndStackWithGaps() {
    let layout = PDFPageLayout(pages: [letter, letter, letter], width: 1240, backingScale: 2)
    XCTAssertEqual(layout.gap, 16)
    XCTAssertEqual(layout.scale, (1240 - 32) / 612, accuracy: 0.0001)
    XCTAssertEqual(layout.frames.count, 3)
    XCTAssertEqual(layout.frames[0].minX, 16)
    XCTAssertEqual(layout.frames[0].width, 1208)
    XCTAssertEqual(layout.frames[0].minY, 16)
    XCTAssertEqual(layout.frames[1].minY, layout.frames[0].maxY + 16)
    XCTAssertEqual(layout.height, layout.frames[2].maxY + 16)
  }

  func testNarrowerPagesAreCentredAtTheWidestPagesScale() {
    let narrow = PDFPageGeometry(box: CGRect(x: 0, y: 0, width: 306, height: 396))
    let layout = PDFPageLayout(pages: [letter, narrow], width: 1240, backingScale: 2)
    XCTAssertEqual(layout.frames[1].width, (306 * layout.scale).rounded())
    XCTAssertEqual(layout.frames[1].midX, 620, accuracy: 1)
  }

  func testFindingPagesByHeight() {
    let layout = PDFPageLayout(pages: [letter, letter, letter], width: 640, backingScale: 1)
    let first = layout.frames[0]
    let second = layout.frames[1]
    XCTAssertEqual(layout.page(at: first.midY), 0)
    XCTAssertNil(layout.page(at: first.maxY + 1), "the gap is no page")
    XCTAssertEqual(layout.nearestPage(to: first.maxY + 1), 0)
    XCTAssertEqual(layout.nearestPage(to: second.minY - 1), 1)
    XCTAssertEqual(layout.nearestPage(to: -50), 0)
    XCTAssertEqual(layout.nearestPage(to: layout.height + 50), 2)
    XCTAssertEqual(layout.pages(in: CGRect(x: 0, y: first.maxY - 10, width: 10, height: 20)), [0, 1])
    XCTAssertEqual(layout.pages(in: CGRect(x: 0, y: second.minY + 5, width: 10, height: 5)), [1])
    XCTAssertEqual(layout.pages(in: CGRect(x: 0, y: 0, width: 10, height: layout.height)), [0, 1, 2])
  }

  func testPointsRoundTripOnEveryRotation() {
    for rotation in [0, 90, 180, 270, -90, 450] {
      let page = PDFPageGeometry(box: CGRect(x: 10, y: 20, width: 200, height: 300), rotation: rotation)
      let layout = PDFPageLayout(pages: [page], width: 500, backingScale: 1)
      let point = CGPoint(x: 50, y: 70)
      let view = layout.viewPoint(page: 0, point)
      XCTAssertTrue(layout.frames[0].insetBy(dx: -0.5, dy: -0.5).contains(view), "rotation \(rotation)")
      let back = layout.pdfPoint(page: 0, view)
      XCTAssertEqual(back.x, point.x, accuracy: 0.001, "rotation \(rotation)")
      XCTAssertEqual(back.y, point.y, accuracy: 0.001, "rotation \(rotation)")
    }
  }

  func testRotationTurnsThePageAndItsCorners() {
    let page = PDFPageGeometry(box: CGRect(x: 0, y: 0, width: 200, height: 300), rotation: 90)
    XCTAssertEqual(page.uprightSize, CGSize(width: 300, height: 200))
    // A quarter turn clockwise moves the page's top-left corner to the top-right, as PDFKit draws it.
    XCTAssertEqual(page.upright(CGPoint(x: 0, y: 300)), CGPoint(x: 300, y: 200))
    let layout = PDFPageLayout(pages: [page], width: 316, backingScale: 1)
    let topLeft = layout.viewPoint(page: 0, CGPoint(x: 0, y: 300))
    XCTAssertEqual(topLeft.x, layout.frames[0].maxX, accuracy: 0.5)
    XCTAssertEqual(topLeft.y, layout.frames[0].minY, accuracy: 0.5)
  }

  func testViewRectOfAPDFRect() {
    let layout = PDFPageLayout(pages: [letter], width: 628, backingScale: 1)
    let rect = layout.viewRect(page: 0, CGRect(x: 0, y: 692, width: 100, height: 100))
    XCTAssertEqual(rect.minX, 8, accuracy: 0.01)
    XCTAssertEqual(rect.minY, 8, accuracy: 0.01)
    XCTAssertEqual(rect.width, 100, accuracy: 0.01)
    XCTAssertEqual(rect.height, 100, accuracy: 0.01)
  }

  func testAnAnchorKeepsThePlaceAcrossAWidthChange() {
    let wide = PDFPageLayout(pages: [letter, letter], width: 1240, backingScale: 2)
    let offset = wide.frames[1].minY + wide.frames[1].height / 2
    let anchor = wide.anchor(at: offset)
    XCTAssertEqual(anchor.page, 1)
    XCTAssertEqual(anchor.fraction, 0.5, accuracy: 0.001)
    let narrow = PDFPageLayout(pages: [letter, letter], width: 620, backingScale: 2)
    XCTAssertEqual(narrow.offset(for: anchor), narrow.frames[1].midY, accuracy: 0.001)
  }

  func testNoPages() {
    let layout = PDFPageLayout(pages: [], width: 600, backingScale: 2)
    XCTAssertEqual(layout.height, 0)
    XCTAssertEqual(layout.pages(in: CGRect(x: 0, y: 0, width: 600, height: 600)), [])
    XCTAssertNil(layout.page(at: 10))
  }
}
