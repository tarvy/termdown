import Foundation
import TermDownCore
import XCTest

@testable import TermDownHost
@testable import TermDownInteraction

/// Verdicts end to end in the host: a normal pass carries one to the agent, and a plan review writes it for the hook.
extension ReviewHostTests {
  func testAVerdictGoesIntoThePassAndTheHandoff() throws {
    let fixture = try EditorFixture(Self.draft, opener: "block:claude")
    let host = fixture.host
    let review = ReviewStore(draft: fixture.file)
    try agentPane("idle-placeholder", fixture: fixture)
    connectAgent(host)
    type("m", into: host)
    try mark("quick", key: "1", in: host)
    type("v", into: host)
    type("c", into: host)

    let send = try XCTUnwrap(fixture.runner.rexCalls.first { $0.first == "send" })
    XCTAssertTrue(send.last?.contains("Verdict: changes requested.") == true)
    let edits = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(contentsOf: review.passEditsFile(1))) as? [String: Any])
    XCTAssertEqual(edits["verdict"] as? String, "request_changes")
    XCTAssertFalse(host.interaction.review.isOn)
  }

  func testAPlainPassStillHasNoVerdict() throws {
    let fixture = try EditorFixture(Self.draft, opener: "block:claude")
    let host = fixture.host
    let review = ReviewStore(draft: fixture.file)
    try agentPane("idle-placeholder", fixture: fixture)
    connectAgent(host)
    type("m", into: host)
    try mark("quick", key: "1", in: host)
    type("s", into: host)
    let send = try XCTUnwrap(fixture.runner.rexCalls.first { $0.first == "send" })
    XCTAssertFalse(send.last?.contains("Verdict") == true)
    let edits = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(contentsOf: review.passEditsFile(1))) as? [String: Any])
    XCTAssertNil(edits["verdict"])
  }

  func testAPlanVerdictIsWrittenForTheHookAndNothingIsPasted() throws {
    let fixture = try EditorFixture("# Plan\n\n1. Do the thing\n", opener: "block:claude")
    let host = fixture.host
    let review = ReviewStore(draft: fixture.file)
    var quits = 0
    host.onQuit = { quits += 1 }
    let result = store.url.appendingPathComponent("result.json")
    host.startPlanReview(result: result)
    XCTAssertTrue(host.interaction.review.isOn, "no agent needed")
    try mark("thing", key: "1", in: host)
    type("s", into: host)
    XCTAssertNil(PlanVerdict.read(result), "s only asks for the verdict")
    type("c", into: host)

    let verdict = try XCTUnwrap(PlanVerdict.read(result))
    XCTAssertEqual(
      verdict,
      PlanVerdict(
        verdict: .requestChanges, pass: 1, draft: review.draft.path, edits: review.passEditsFile(1).path, marks: 1,
        handEdited: false))
    let edits = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(contentsOf: review.passEditsFile(1))) as? [String: Any])
    XCTAssertEqual(edits["verdict"] as? String, "request_changes")
    XCTAssertEqual(quits, 1, "the pane closes so the hook can answer")
    XCTAssertTrue(fixture.runner.rexCalls.filter { ["send", "send-key", "capture"].contains($0.first) }.isEmpty)
    XCTAssertFalse(exists(review.marksFile))
    XCTAssertFalse(exists(review.lockFile))
  }

  func testLeavingAPlanReviewWritesNoVerdictAndKeepsTheMarks() throws {
    let fixture = try EditorFixture("# Plan\n\n1. Do the thing\n")
    let host = fixture.host
    let review = ReviewStore(draft: fixture.file)
    var quits = 0
    host.onQuit = { quits += 1 }
    let result = store.url.appendingPathComponent("result.json")
    host.startPlanReview(result: result)
    try mark("thing", key: "1", in: host)
    type("q", into: host)
    XCTAssertEqual(quits, 0, "q asks first")
    type("y", into: host)
    XCTAssertEqual(quits, 1)
    XCTAssertNil(PlanVerdict.read(result))
    XCTAssertTrue(exists(review.marksFile), "the next round of the plan gets them back")
  }
}
