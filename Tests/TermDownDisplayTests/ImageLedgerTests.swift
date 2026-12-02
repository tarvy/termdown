import XCTest

@testable import TermDownDisplay

final class ImageLedgerTests: XCTestCase {
  func testIDsAreUniqueAndNonZero() {
    var ledger = ImageLedger(firstID: 0)
    let a = ledger.allocate()
    let b = ledger.allocate()
    XCTAssertEqual(a, 1)
    XCTAssertEqual(b, 2)
    XCTAssertEqual(ledger.live, [1, 2])
    XCTAssertEqual(ledger.pending, 2)
  }

  func testFirstIDIsDerivedFromProcessAndBelowFenceRange() {
    XCTAssertEqual(ImageLedger.firstID(processID: 3), 3 << 16 | 1)
    XCTAssertLessThan(ImageLedger.firstID(processID: Int32.max), FenceIDs.base)
    XCTAssertNotEqual(ImageLedger.firstID(processID: 100), ImageLedger.firstID(processID: 101))
  }

  func testConfirmRetiresEveryOtherImage() {
    var ledger = ImageLedger(firstID: 10)
    let first = ledger.allocate()
    XCTAssertEqual(ledger.confirm(first), [])
    XCTAssertEqual(ledger.displayed, first)
    let second = ledger.allocate()
    XCTAssertEqual(ledger.displayed, first)
    XCTAssertEqual(ledger.confirm(second), [first])
    XCTAssertEqual(ledger.live, [second])
    XCTAssertNil(ledger.pending)
    XCTAssertEqual(ledger.confirm(999), [])
  }

  func testDiscardKeepsTheDisplayedImage() {
    var ledger = ImageLedger(firstID: 10)
    let first = ledger.allocate()
    _ = ledger.confirm(first)
    let failed = ledger.allocate()
    ledger.discard(failed)
    XCTAssertEqual(ledger.displayed, first)
    XCTAssertEqual(ledger.live, [first])
    XCTAssertNil(ledger.pending)
  }

  func testWrapSkipsLiveIDsAndFenceRange() {
    var ledger = ImageLedger(firstID: 1)
    _ = ledger.confirm(ledger.allocate())
    ledger.next = FenceIDs.base - 1
    let last = ledger.allocate()
    XCTAssertEqual(last, FenceIDs.base - 1)
    XCTAssertEqual(ledger.allocate(), 2)
  }

  func testLongSessionKeepsAtMostTwoLiveImages() {
    var ledger = ImageLedger(firstID: 1)
    var retired = 0
    for _ in 0..<10_000 {
      let id = ledger.allocate()
      XCTAssertLessThanOrEqual(ledger.live.count, 2)
      retired += ledger.confirm(id).count
    }
    XCTAssertEqual(retired, 9_999)
    XCTAssertEqual(ledger.live.count, 1)
  }

  func testRemoveAllReturnsEveryLiveImage() {
    var ledger = ImageLedger(firstID: 5)
    _ = ledger.confirm(ledger.allocate())
    _ = ledger.allocate()
    XCTAssertEqual(ledger.removeAll(), [5, 6])
    XCTAssertTrue(ledger.live.isEmpty)
    XCTAssertNil(ledger.displayed)
  }

  func testFenceIDsWrapInsideTheirRange() {
    var fences = FenceIDs()
    XCTAssertEqual(fences.allocate(), FenceIDs.base)
    XCTAssertEqual(fences.allocate(), FenceIDs.base + 1)
  }

  func testConfirmingAnOlderFrameKeepsNewerUnsettledFrames() {
    var ledger = ImageLedger(firstID: 1)
    _ = ledger.confirm(ledger.allocate())
    let older = ledger.allocate()
    let newer = ledger.allocate()
    XCTAssertEqual(ledger.unsettled, [older, newer])
    XCTAssertEqual(ledger.newest, newer)
    XCTAssertEqual(ledger.confirm(older), [1])
    XCTAssertEqual(ledger.live, [older, newer])
    XCTAssertEqual(ledger.unsettled, [newer])
    XCTAssertEqual(ledger.confirm(newer), [older])
    XCTAssertEqual(ledger.newest, newer)
  }
}

final class ImageLedgerLingerTests: XCTestCase {
  func testEachNewImageGoesInALayerAboveTheLiveOnes() {
    var ledger = ImageLedger(firstID: 1)
    let first = ledger.allocate()
    XCTAssertEqual(ledger.layer(of: first), 0)
    _ = ledger.confirm(first, lingerUntil: 100)
    let second = ledger.allocate()
    XCTAssertEqual(ledger.layer(of: second), 1)
    let third = ledger.allocate()
    XCTAssertEqual(ledger.layer(of: third), 2)
  }

  func testAReplacedImageLingersUntilItsDeadline() {
    var ledger = ImageLedger(firstID: 1)
    let first = ledger.allocate()
    _ = ledger.confirm(first, lingerUntil: 0)
    let second = ledger.allocate()
    XCTAssertEqual(ledger.confirm(second, lingerUntil: 250), [])
    XCTAssertEqual(ledger.displayed, second)
    XCTAssertEqual(ledger.lingering, [first: 250])
    XCTAssertEqual(ledger.live, [first, second])
    XCTAssertEqual(ledger.nextExpiry, 250)
    XCTAssertEqual(ledger.expire(at: 249), [])
    XCTAssertEqual(ledger.expire(at: 250), [first])
    XCTAssertEqual(ledger.live, [second])
    XCTAssertNil(ledger.nextExpiry)
  }

  func testALingeringImageKeepsItsFirstDeadline() {
    var ledger = ImageLedger(firstID: 1)
    let first = ledger.allocate()
    _ = ledger.confirm(first, lingerUntil: 0)
    _ = ledger.confirm(ledger.allocate(), lingerUntil: 250)
    let third = ledger.allocate()
    XCTAssertEqual(ledger.confirm(third, lingerUntil: 400), [])
    XCTAssertEqual(ledger.lingering, [first: 250, 2: 400])
    XCTAssertEqual(ledger.expire(at: 300), [first])
    XCTAssertEqual(ledger.expireAll(), [2])
    XCTAssertEqual(ledger.live, [third])
  }

  func testLayersWrapAndTheWrappedImageRetiresWhatItReplacesAtOnce() {
    var ledger = ImageLedger(firstID: 1)
    ledger.maximumLayer = 2
    var previous: UInt32?
    for expected: Int32 in [0, 1, 2] {
      let id = ledger.allocate()
      XCTAssertEqual(ledger.layer(of: id), expected)
      _ = ledger.confirm(id, lingerUntil: 1_000)
      if let previous { XCTAssertNotNil(ledger.lingering[previous]) }
      previous = id
    }
    let wrapped = ledger.allocate()
    XCTAssertEqual(ledger.layer(of: wrapped), 0)
    XCTAssertEqual(ledger.confirm(wrapped, lingerUntil: 2_000), [1, 2, 3])
    XCTAssertTrue(ledger.lingering.isEmpty)
    XCTAssertEqual(ledger.live, [wrapped])
    let next = ledger.allocate()
    XCTAssertEqual(ledger.layer(of: next), 1)
  }

  func testLayersStayBoundedOverALongSession() {
    var ledger = ImageLedger(firstID: 1)
    ledger.maximumLayer = 50
    var now: UInt64 = 0
    for _ in 0..<10_000 {
      now += 16
      let id = ledger.allocate()
      XCTAssertLessThanOrEqual(ledger.layer(of: id), 50)
      _ = ledger.confirm(id, lingerUntil: now + 250)
      _ = ledger.expire(at: now)
      XCTAssertLessThanOrEqual(ledger.live.count, 18)
    }
    XCTAssertEqual(ledger.layers.count, ledger.live.count)
  }

  func testRemoveAllIncludesLingeringImages() {
    var ledger = ImageLedger(firstID: 1)
    _ = ledger.confirm(ledger.allocate(), lingerUntil: 0)
    _ = ledger.confirm(ledger.allocate(), lingerUntil: 250)
    XCTAssertEqual(ledger.removeAll(), [1, 2])
    XCTAssertTrue(ledger.lingering.isEmpty)
    XCTAssertTrue(ledger.layers.isEmpty)
    XCTAssertNil(ledger.nextExpiry)
  }
}
