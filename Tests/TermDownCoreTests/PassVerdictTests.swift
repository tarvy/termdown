import XCTest

@testable import TermDownCore

final class PassVerdictTests: XCTestCase {
  func testAnApprovalWithNotesSaysSoAndOneWithoutIsPlain() {
    XCTAssertEqual(PassVerdict.approve.resolved(hasNotes: true), .approveWithNotes)
    XCTAssertEqual(PassVerdict.approve.resolved(hasNotes: false), .approve)
    XCTAssertEqual(PassVerdict.approveWithNotes.resolved(hasNotes: false), .approve)
    XCTAssertEqual(PassVerdict.approveWithNotes.resolved(hasNotes: true), .approveWithNotes)
    XCTAssertEqual(PassVerdict.requestChanges.resolved(hasNotes: false), .requestChanges)
  }

  func testLabelsAndWireNames() {
    XCTAssertEqual(PassVerdict.allCases.map(\.label), ["approved", "approved with notes", "changes requested"])
    XCTAssertEqual(PassVerdict.allCases.map(\.rawValue), ["approve", "approve_with_notes", "request_changes"])
  }
}
