import Foundation
import TermDownCore
import XCTest

@testable import TermDownInteraction

final class VerdictKeysTests: XCTestCase {
  private func reviewing(_ markdown: String) -> Harness {
    var h = Harness(markdown)
    h.connectAgent()
    h.key(.char("m"))
    return h
  }

  private func planReviewing(_ markdown: String) -> Harness {
    var h = Harness(markdown)
    h.run(h.model.startPlanReview(at: h.now))
    return h
  }

  private func mark(_ needle: String, _ digit: Character, in h: inout Harness) {
    h.run(h.model.setSelection(h.range(of: needle)))
    h.key(.char(digit))
  }

  func testVOpensTheSendDialogWithEachVerdict() {
    var h = reviewing("Some text here.\n")
    mark("text", "1", in: &h)
    XCTAssertEqual(h.key(.char("v")), [.redrawStatusBar])
    XCTAssertEqual(h.model.confirm?.action, .send)
    XCTAssertEqual(
      h.model.status.message?.text,
      "Send pass 1 with: a approve · w approve with notes · c request changes · s no verdict · Esc cancel")
    XCTAssertTrue(h.key(.char("c")).contains(.submitReview(.requestChanges)))
    XCTAssertNil(h.model.confirm)
  }

  func testSStillSendsAPlainPassAtOnce() {
    var h = reviewing("Some text here.\n")
    mark("text", "1", in: &h)
    XCTAssertTrue(h.key(.char("s")).contains(.submitReview(nil)))
    XCTAssertNil(h.model.confirm)
  }

  func testSInTheDialogSendsWithoutAVerdictButNotAnEmptyPass() {
    var h = reviewing("Some text here.\n")
    h.key(.char("v"))
    XCTAssertFalse(h.key(.char("s")).contains(.submitReview(nil)))
    XCTAssertNil(h.model.confirm)
    XCTAssertEqual(h.model.status.message?.text, "Nothing to send: mark text or edit the draft first")
    mark("text", "1", in: &h)
    h.key(.char("v"))
    XCTAssertTrue(h.key(.char("s")).contains(.submitReview(nil)))
  }

  func testAnApprovalIsWithNotesExactlyWhenThePassCarriesSome() {
    var marked = reviewing("Some text here.\n")
    mark("text", "2", in: &marked)
    marked.key(.char("v"))
    XCTAssertTrue(marked.key(.char("a")).contains(.submitReview(.approveWithNotes)))

    var bare = reviewing("Some text here.\n")
    bare.key(.char("v"))
    XCTAssertTrue(bare.key(.char("w")).contains(.submitReview(.approve)), "a verdict alone is something to send")
  }

  func testEscapeClosesTheDialogAndKeepsTheReview() {
    var h = reviewing("Some text here.\n")
    mark("text", "1", in: &h)
    h.key(.char("v"))
    XCTAssertEqual(h.key(.escape), [.redrawStatusBar])
    XCTAssertNil(h.model.confirm)
    XCTAssertTrue(h.model.review.isOn)
    XCTAssertEqual(h.model.review.marks.count, 1)
  }

  func testTheDialogTakesNoOtherKeys() {
    var h = reviewing("Some text here.\n")
    mark("text", "1", in: &h)
    h.key(.char("v"))
    for key in ["1", "m", "x", "U", "j", "y", "n", "v"] {
      XCTAssertEqual(h.key(.char(Character(key))), [], key)
    }
    XCTAssertEqual(h.key(.enter), [])
    XCTAssertEqual(h.model.review.marks.count, 1)
    XCTAssertEqual(h.model.confirm?.action, .send)
  }

  func testVNeedsReviewAndAnAgentOutsideAPlanReview() {
    var off = Harness("Some text here.\n")
    off.key(.char("v"))
    XCTAssertNil(off.model.confirm)
    XCTAssertEqual(off.model.status.message?.text, "Review is off: m starts it")

    var h = reviewing("Some text here.\n")
    h.run(h.model.setReviewAgent(ReviewAgentStatus(connected: 0, title: nil, chosen: false), at: h.now))
    h.key(.char("v"))
    XCTAssertNil(h.model.confirm)
    XCTAssertEqual(h.model.status.message?.text, ViewerInteraction.noAgentMessage)
  }

  func testAPlanReviewStartsWithoutAnAgent() {
    let h = planReviewing("# Plan\n\n1. Do it\n")
    XCTAssertTrue(h.model.planReview)
    XCTAssertTrue(h.model.review.isOn)
    XCTAssertTrue(h.effects.contains(.reviewLaunched))
    XCTAssertEqual(h.model.status.message?.text, "Plan review: select text, then 1-9 to mark, s for a verdict")
  }

  func testAPlanReviewNeedsAVerdictToSend() {
    var h = planReviewing("# Plan\n\n1. Do it\n")
    h.key(.char("s"))
    XCTAssertEqual(
      h.model.status.message?.text,
      "Verdict on the plan: a approve · w approve with notes · c request changes · Esc back")
    XCTAssertEqual(h.key(.char("s")), [], "no plain send")
    XCTAssertEqual(h.key(.enter), [])
    XCTAssertTrue(h.key(.char("a")).contains(.submitReview(.approve)))
    h.key(.char("v"))
    XCTAssertEqual(h.model.confirm?.action, .send, "v opens the same dialog")
  }

  func testAPlanReviewRequestsChangesWithANote() {
    var h = planReviewing("# Plan\n\n1. Do it\n")
    mark("Do it", "9", in: &h)
    h.keys("say how")
    h.key(.enter)
    XCTAssertEqual(h.model.review.marks.marks.first?.note, "say how")
    h.key(.char("s"))
    XCTAssertTrue(h.key(.char("c")).contains(.submitReview(.requestChanges)))
  }

  func testEscapeNeverEndsAPlanReview() {
    var h = planReviewing("# Plan\n\n1. Do it\n")
    var seen: [InteractionEffect] = []
    seen += h.key(.escape)
    seen += h.key(.char("s"))
    seen += h.key(.escape)
    seen += h.key(.escape)
    XCTAssertTrue(h.model.review.isOn)
    XCTAssertFalse(seen.contains(.quit))
    XCTAssertFalse(seen.contains { if case .submitReview = $0 { true } else { false } })
  }

  func testLeavingAPlanReviewAsksAndKeepsTheMarks() {
    var h = planReviewing("# Plan\n\n1. Do it\n")
    mark("Do it", "1", in: &h)
    h.key(.char("q"))
    XCTAssertEqual(h.model.status.message?.text, "Leave without a verdict? Claude Code will ask you instead. y / n")
    XCTAssertFalse(h.key(.char("n")).contains(.quit))
    XCTAssertTrue(h.model.review.isOn)
    h.key(.char("q"))
    XCTAssertTrue(h.key(.char("y")).contains(.quit))
    XCTAssertEqual(h.model.review.marks.count, 1, "kept, so the next round of the plan restores them")
  }

  func testMDoesNotEndAPlanReview() {
    var h = planReviewing("# Plan\n\n1. Do it\n")
    h.key(.char("m"))
    XCTAssertTrue(h.model.review.isOn)
    XCTAssertEqual(h.model.status.message?.text, "Plan review stays on: s gives a verdict, q leaves without one")
  }
}
