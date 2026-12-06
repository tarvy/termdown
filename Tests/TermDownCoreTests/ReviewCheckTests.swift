import XCTest

@testable import TermDownCore

final class ReviewCheckTests: XCTestCase {
  func check(
    exists: Bool = true, rex: String? = "session:1", live: Bool = false, here: Bool? = false, connected: Bool? = nil
  ) -> ReviewCheck {
    ReviewCheck(
      file: "/d/draft.md", fileExists: exists, rexSession: rex, reviewIsLive: live, previewHere: here,
      connected: connected)
  }

  func testReadyWhenTheFileExistsInRexAndNoReviewIsOpen() {
    let result = check()
    XCTAssertEqual(result.verdict, .ready)
    XCTAssertEqual(result.status, 0)
    XCTAssertEqual(
      result.text,
      "REVIEW: READY\nFILE: /d/draft.md\nPREVIEW: none\nCONNECTED: unknown\nPANE: unknown\n"
        + "DETAIL: no review is open for this draft\n"
        + "NEXT: run `termdown review /d/draft.md` from your own shell, then end your turn\n")
  }

  /// `termdown review` does not take an HTML page, so READY for one says to open it and have the user start the review.
  func testReadyForAnHTMLPageSaysToOpenItAndHaveTheUserPressM() {
    let result = ReviewCheck(file: "/d/page.HTML", fileExists: true, rexSession: "session:1", reviewIsLive: false)
    XCTAssertEqual(result.verdict, .ready)
    XCTAssertEqual(
      result.next,
      "run `termdown open /d/page.HTML` from your own shell, tell the user to press m in the page to start the "
        + "review, then end your turn")
    XCTAssertFalse(result.text.contains("termdown review"))
  }

  func testALiveReviewInYourOwnTabIsOpen() {
    let result = check(live: true, here: true, connected: true)
    XCTAssertEqual(result.verdict, .open)
    XCTAssertEqual(result.status, 1)
    XCTAssertTrue(result.text.contains("PREVIEW: here\nCONNECTED: yes\n"))
    XCTAssertTrue(result.next.contains("in the preview beside them"))
  }

  func testALiveReviewOutsideYourTabIsLockedAndNeverOpenBesideYou() {
    for here in [false, nil] as [Bool?] {
      let result = check(live: true, here: here)
      XCTAssertEqual(result.verdict, .locked)
      XCTAssertEqual(result.status, 1)
      XCTAssertTrue(result.detail.contains("not in your tab"))
      XCTAssertTrue(result.next.contains("Do not say it is open beside them"))
    }
  }

  func testPreviewAndConnectedLinesSayWhatTermdownCouldTell() {
    XCTAssertTrue(check(here: nil).text.contains("PREVIEW: unknown\n"))
    XCTAssertTrue(check(here: true, connected: false).text.contains("PREVIEW: here\nCONNECTED: no\n"))
  }

  func pane(_ file: String?, agents: [String]?) -> PreviewPane {
    PreviewPane(block: "block:p", state: ViewerState(file: file, openedAt: 0, opener: nil, agents: agents))
  }

  func testOwnTabPreviewReadsOnlyThePanesInYourTab() {
    let file = "/d/draft.md"
    XCTAssertTrue(ownTabPreview(file: file, previews: nil, callerBlock: "block:me") == (nil, nil))
    XCTAssertTrue(ownTabPreview(file: file, previews: [], callerBlock: "block:me") == (false, false))
    XCTAssertTrue(
      ownTabPreview(file: file, previews: [pane("/d/other.md", agents: ["block:me"])], callerBlock: "block:me")
        == (false, false), "a preview of another file is not this draft")
    XCTAssertTrue(
      ownTabPreview(file: file, previews: [pane(file, agents: ["block:me"])], callerBlock: "block:me") == (true, true))
    XCTAssertTrue(
      ownTabPreview(file: file, previews: [pane(file, agents: ["block:other"])], callerBlock: "block:me")
        == (true, false), "another agent's connection is not yours")
    XCTAssertTrue(
      ownTabPreview(file: file, previews: [pane(file, agents: nil)], callerBlock: "block:me") == (true, nil),
      "an older viewer cannot say")
    XCTAssertTrue(ownTabPreview(file: file, previews: [pane(file, agents: [])], callerBlock: nil) == (true, nil))
  }

  func testViewerStateCarriesConnectedAgentsAndReadsOlderViewers() throws {
    let state = ViewerState(file: "/d/a.md", openedAt: 1, opener: nil, agents: ["block:me"])
    let decoded = try JSONDecoder().decode(ViewerState.self, from: JSONEncoder().encode(state))
    XCTAssertEqual(decoded.agents, ["block:me"])
    let old = try JSONDecoder().decode(ViewerState.self, from: Data(#"{"file":"/d/a.md","opened_at":1}"#.utf8))
    XCTAssertNil(old.agents)
  }

  /// The check names the pane the caller runs in now, and says plainly when $REX_BLOCK is not that pane.
  func testThePaneLineNamesTheLivePaneAndAStaleRexBlockIsCalledOut() {
    let live = ReviewCheck(
      file: "/d/draft.md", fileExists: true, rexSession: "session:1", reviewIsLive: false, pane: "block:live",
      staleBlock: "block:gone")
    XCTAssertTrue(live.text.contains("CONNECTED: unknown\nPANE: block:live\nDETAIL: "))
    XCTAssertTrue(
      live.detail.hasSuffix("your $REX_BLOCK (block:gone) is not the pane you run in, so use the pane PANE names"))
    let fresh = ReviewCheck(file: "/d/draft.md", fileExists: true, rexSession: "session:1", reviewIsLive: false, pane: "block:me")
    XCTAssertEqual(fresh.detail, "no review is open for this draft")
    let outside = ReviewCheck(file: "/d/draft.md", fileExists: true, rexSession: nil, reviewIsLive: false, staleBlock: "block:gone")
    XCTAssertFalse(outside.detail.contains("REX_BLOCK"), "outside Rex there is no pane to talk about")
  }

  /// The preview lists its agents' processes: the caller is connected when one is the caller or a parent of it, even
  /// when the caller's $REX_BLOCK names another pane.
  func testConnectedMatchesTheCallersProcessesWhateverItsRexBlockSays() {
    let file = "/d/draft.md"
    let state = ViewerState(file: file, openedAt: 0, opener: nil, agents: ["block:live"], agentPIDs: [51976])
    let preview = [PreviewPane(block: "block:p", state: state)]
    XCTAssertTrue(
      ownTabPreview(file: file, previews: preview, callerBlock: "block:gone", callerProcesses: [900, 800, 51976])
        == (true, true))
    XCTAssertTrue(
      ownTabPreview(file: file, previews: preview, callerBlock: "block:gone", callerProcesses: [900, 800]) == (true, false),
      "another agent's process is not yours")
    XCTAssertTrue(
      ownTabPreview(file: file, previews: preview, callerBlock: "block:live", callerProcesses: []) == (true, true),
      "the live pane still counts")
    let decoded = try? JSONDecoder().decode(ViewerState.self, from: JSONEncoder().encode(state))
    XCTAssertEqual(decoded?.agentPIDs, [51976])
  }

  func testOutsideRexThereIsNoPaneToReviewIn() {
    XCTAssertEqual(check(rex: nil).verdict, .noRex)
    XCTAssertEqual(check(rex: "").verdict, .noRex)
  }

  func testAMissingFileOutranksEverythingElse() {
    XCTAssertEqual(check(exists: false, rex: nil, live: true).verdict, .noFile)
  }

  func testRexOutranksALock() {
    XCTAssertEqual(check(rex: nil, live: true).verdict, .noRex)
  }

  func testReviewArgumentsTakeTheCheckFlag() throws {
    XCTAssertEqual(try ReviewArguments.parse(["--check", "a.md"]).get(), ReviewArguments(file: "a.md", check: true))
    XCTAssertEqual(try ReviewArguments.parse(["a.md", "--check"]).get(), ReviewArguments(file: "a.md", check: true))
    XCTAssertEqual(try ReviewArguments.parse(["a.md"]).get(), ReviewArguments(file: "a.md", check: false))
    XCTAssertThrowsError(try ReviewArguments.parse(["--check"]).get())
  }

  func testReviewArgumentsTakeTheSpeedyFlag() throws {
    XCTAssertEqual(try ReviewArguments.parse(["--speedy", "a.md"]).get(), ReviewArguments(file: "a.md", speedy: true))
    XCTAssertEqual(try ReviewArguments.parse(["a.md", "--speedy"]).get(), ReviewArguments(file: "a.md", speedy: true))
    XCTAssertEqual(
      try ReviewArguments.parse(["--check", "--speedy", "a.md"]).get(),
      ReviewArguments(file: "a.md", check: true, speedy: true))
    XCTAssertEqual(
      try ReviewArguments.parse(["--speedy", "--server", "build-host", "--block", "block:sample-1", "/h/a.md"]).get(),
      ReviewArguments(
        file: "/h/a.md", speedy: true, remote: RemoteTargetOptions(server: "build-host", block: "block:sample-1")))
    XCTAssertEqual(
      reviewUsage,
      "usage: termdown review [--check] [--speedy] [--server HOST (--block BLOCK | --session SESSION)] <file>")
  }

  func testTheGuideTopicsListReview() {
    XCTAssertEqual(agentGuideTopics, ["review"])
  }
}
