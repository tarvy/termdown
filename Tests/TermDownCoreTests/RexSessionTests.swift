import XCTest

@testable import TermDownCore

final class RexSessionTests: XCTestCase {
  let whoami = #"{"session_id":"session:s1","window_id":"window:w1","block_id":"block:b1"}"#

  func testLeavesASetSessionAloneWithoutAskingRex() {
    let runner = FakeRunner(status: 0, output: whoami)
    let environment = ["REX_SESSION": "session:set", "REX_BLOCK": "block:b1"]
    XCTAssertNil(RexSession.missing(environment: environment, rex: { "/rex" }, runner: runner))
    XCTAssertTrue(runner.calls.isEmpty)
  }

  func testAsksRexWhenOnlyTheBlockIsSet() {
    let runner = FakeRunner(status: 0, output: whoami)
    XCTAssertEqual(
      RexSession.missing(environment: ["REX_BLOCK": "block:b1"], rex: { "/rex" }, runner: runner), "session:s1")
    XCTAssertEqual(runner.calls.first?.arguments, ["whoami", "--json"])
  }

  func testIgnoresAnAnswerForAnotherPane() {
    let runner = FakeRunner(status: 0, output: whoami)
    XCTAssertNil(RexSession.missing(environment: ["REX_BLOCK": "block:other"], rex: { "/rex" }, runner: runner))
  }

  func testOutsideRexNothingRuns() {
    let runner = FakeRunner(status: 0, output: whoami)
    XCTAssertNil(
      RexSession.missing(
        environment: [:],
        rex: {
          XCTFail("looked up rex")
          return "/rex"
        }, runner: runner))
    XCTAssertTrue(runner.calls.isEmpty)
  }

  func testNoRexOrAFailedWhoamiGivesNothing() {
    let environment = ["REX_BLOCK": "block:b1"]
    XCTAssertNil(
      RexSession.missing(environment: environment, rex: { nil }, runner: FakeRunner(status: 0, output: whoami)))
    XCTAssertNil(
      RexSession.missing(environment: environment, rex: { "/rex" }, runner: FakeRunner(status: 1, output: "")))
  }
}
