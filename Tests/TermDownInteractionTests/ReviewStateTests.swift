import Foundation
import XCTest

@testable import TermDownInteraction

final class ReviewStateTests: XCTestCase {
  private func marked(_ h: Harness) -> [String] {
    let bytes = Array(h.model.source.utf8)
    return h.model.review.marks.marks.map { String(decoding: bytes[$0.range], as: UTF8.self) }
  }

  private func mark(_ needle: String, in h: inout Harness) {
    let bytes = Array(h.model.source.utf8)
    let target = Array(needle.utf8)
    let start = (0...(bytes.count - target.count)).first { Array(bytes[$0..<($0 + target.count)]) == target }!
    h.model.review.isOn = true
    h.model.review.marks.add(start..<(start + target.count), type: "cringe", label: "Cringe")
  }

  func testReviewStateIsOffByDefault() {
    let h = Harness("Some text.\n")
    XCTAssertFalse(h.model.review.isOn)
    XCTAssertTrue(h.model.review.marks.isEmpty)
    XCTAssertNil(h.model.review.snapshot)
    XCTAssertEqual(h.model.review.pass, 0)
  }

  func testAMarkSurvivesTypingBeforeItUndoAndADiskMergeUnderIt() {
    var h = Harness("Intro line.\nThe target phrase here.\n")
    mark("target phrase", in: &h)
    h.key(.char("i"))
    h.keys("x")
    XCTAssertEqual(h.model.source, "xIntro line.\nThe target phrase here.\n")
    XCTAssertEqual(marked(h), ["target phrase"], "typing before the mark shifts it")
    h.key(.command("z"))
    XCTAssertEqual(h.model.source, "Intro line.\nThe target phrase here.\n")
    XCTAssertEqual(marked(h), ["target phrase"], "undo shifts it back")
    h.keys("y")
    h.system.files["/docs/guide.md"] = "Intro line.\nNow the target phrase here.\n"
    h.run(h.model.fileChanged(source: "Intro line.\nNow the target phrase here.\n"))
    XCTAssertEqual(h.model.source, "yIntro line.\nNow the target phrase here.\n", "the merge keeps both changes")
    XCTAssertEqual(marked(h), ["target phrase"], "the mark follows the merged line")
  }

  func testAMarkFollowsAnOutsideChangeInViewMode() {
    var h = Harness("First.\nKeep this phrase.\n")
    mark("this phrase", in: &h)
    h.reload("First, longer now.\nKeep this phrase.\n")
    XCTAssertEqual(marked(h), ["this phrase"])
  }

  func testAnAgentsRewriteAtBothEndsKeepsTheMarksBetweenAndDropsOnesWhoseTextWentWithANotice() {
    var h = Harness("# Title\n\nOne marked bit.\n\nTwo marked bit here.\n\nGone soon.\n\nLast line.\n")
    mark("One marked", in: &h)
    mark("Two marked bit", in: &h)
    mark("Gone soon", in: &h)
    h.reload("# New title\n\nOne marked bit.\n\nTwo marked bit here.\n\nReplaced.\n\nLast line, changed.\n")
    XCTAssertEqual(marked(h), ["One marked", "Two marked bit"])
    XCTAssertEqual(h.model.status.message?.text, "Removed 1 mark that no longer matches the text")
  }

  func testTheReviewersLiveBufferCarriesAMarkThroughAnEditInsideIt() {
    var h = Harness("Intro.\nThe quick brown fox.\n")
    mark("quick brown fox", in: &h)
    h.run(h.model.fileChanged(source: "Intro.\nThe quick red fox.\n", ownEdit: true))
    XCTAssertEqual(marked(h), ["quick red fox"], "the reviewer's own typing, not a change to check")
    h.reload("Intro.\nThe end.\n")
    XCTAssertEqual(marked(h), [], "a change from disk that takes all the marked text drops it")
    XCTAssertEqual(h.model.status.message?.text, "Removed 1 mark that no longer matches the text")
  }

  func testATypoFixedInAnEditorOnSaveKeepsTheMark() {
    var h = Harness("Intro.\nWe saw teh quick fox run.\n")
    mark("teh quick fox", in: &h)
    h.model.review.marks.setNote(seq: 1, "tighten this")
    h.reload("Intro.\nWe saw the quick fox run.\n")
    XCTAssertEqual(marked(h), ["the quick fox"], "part of the marked text is still there, so the mark stays")
    XCTAssertEqual(h.model.review.marks.marks.first?.note, "tighten this")
  }

  func testCmdRTakingTheFilesVersionChecksMarksAgainstIt() {
    var h = Harness("Intro.\nKeep this phrase.\nDrop that phrase.\n")
    mark("this phrase", in: &h)
    mark("Drop that phrase", in: &h)
    h.key(.char("i"))
    h.keys("x")
    h.run(h.model.takeDiskVersion("Intro, changed.\nKeep this phrase.\nOther words.\n", at: 0))
    XCTAssertEqual(marked(h), ["this phrase"], "another writer's text, not the reviewer's typing")
    XCTAssertEqual(h.model.status.message?.text, "Removed 1 mark that no longer matches the text")
  }

  func testAnOutsideChangeJoinsTheSnapshotSoOnlyHandEditsDiff() {
    var h = Harness("Intro line.\nThe target phrase here.\n")
    h.connectAgent()
    h.key(.char("m"))
    h.reload("Intro line.\nThe phrase here.\n")
    XCTAssertEqual(h.model.review.snapshot, "Intro line.\nThe phrase here.\n", "the agent's change is not a hand edit")
    h.key(.char("i"))
    h.keys("x")
    h.system.files["/docs/guide.md"] = "Intro line.\nThe phrase.\n"
    h.run(h.model.fileChanged(source: "Intro line.\nThe phrase.\n"))
    XCTAssertEqual(h.model.source, "xIntro line.\nThe phrase.\n")
    XCTAssertEqual(h.model.review.snapshot, "Intro line.\nThe phrase.\n", "unsaved typing stays out of the snapshot")
  }

  func testOpeningAnotherFileEndsTheReview() {
    var h = Harness("A text.\n", files: ["/docs/b.md": "B text.\n"])
    mark("text", in: &h)
    h.run(h.model.open(file: URL(fileURLWithPath: "/docs/b.md"), source: "B text.\n"))
    XCTAssertFalse(h.model.review.isOn)
    XCTAssertTrue(h.model.review.marks.isEmpty)
  }

  // MARK: Typed edits

  private func typed(_ h: Harness) -> [String] {
    let bytes = Array((h.model.edit?.source ?? h.model.source).utf8)
    return h.model.typedRanges.map { String(decoding: bytes[$0], as: UTF8.self) }
  }

  private func reviewing(_ markdown: String) -> Harness {
    var h = Harness(markdown)
    h.connectAgent()
    h.key(.char("m"))
    return h
  }

  private func offset(of needle: String, in text: String) -> Int {
    Array(text.utf8).firstRange(of: Array(needle.utf8))!.lowerBound
  }

  func testTypedRangesCoverExactlyTheTypedBytes() {
    let text = "First paragraph here.\n\nSecond paragraph with words.\n"
    var h = reviewing(text)
    XCTAssertEqual(h.model.typedRanges, [])
    h.key(.char("i"))
    h.model.edit?.move(to: offset(of: "paragraph with", in: text), extend: false)
    h.keys("new ")
    XCTAssertEqual(typed(h), ["new "])
    XCTAssertEqual(h.model.typedRanges.first.map { $0.count }, 4)
  }

  func testTypingInTwoPlacesOfOneParagraphGivesTwoRanges() {
    let text = "One two three four five.\n"
    var h = reviewing(text)
    h.key(.char("i"))
    h.model.edit?.move(to: offset(of: "three", in: text), extend: false)
    h.keys("big ")
    let current = h.model.edit!.source
    h.model.edit?.move(to: offset(of: "five", in: current), extend: false)
    h.keys("last ")
    // " last" and "last " are the same insertion; either is a correct reading of it.
    let ranges = typed(h)
    XCTAssertEqual(ranges.count, 2)
    XCTAssertEqual(ranges.first, "big ")
    XCTAssertEqual(ranges.last?.trimmingCharacters(in: .whitespaces), "last")
  }

  func testTypedRangesTouchingEachOtherAreOne() {
    let text = "Alpha beta.\n"
    var h = reviewing(text)
    h.key(.char("i"))
    h.model.edit?.move(to: offset(of: "beta", in: text), extend: false)
    h.keys("x")
    h.keys("y")
    XCTAssertEqual(typed(h), ["xy"])
  }

  func testAnAgentChangeElsewhereLeavesTheTypedRangeOnTheTypedText() {
    let text = "First paragraph here.\n\nSecond paragraph with words.\n"
    var h = reviewing(text)
    h.key(.char("i"))
    h.model.edit?.move(to: offset(of: "paragraph with", in: text), extend: false)
    h.keys("new ")
    let disk = "First paragraph, rewritten by the agent.\n\nSecond paragraph with words.\n"
    h.system.files["/docs/guide.md"] = disk
    h.run(h.model.fileChanged(source: disk))
    XCTAssertEqual(
      h.model.edit?.source, "First paragraph, rewritten by the agent.\n\nSecond new paragraph with words.\n")
    XCTAssertEqual(typed(h), ["new "], "the agent's rewrite is not typed")
  }

  func testTypedRangesAreEmptyWithReviewOffAndAfterAPassIsSent() {
    var h = Harness("Alpha beta.\n")
    h.key(.char("i"))
    h.keys("x")
    XCTAssertEqual(h.model.typedRanges, [], "review is off")
    h.key(.escape)
    h.connectAgent()
    h.key(.char("m"))
    XCTAssertEqual(h.model.typedRanges, [], "the snapshot is the text now")
    let launch = h.model.source
    h.key(.char("i"))
    h.keys("y")
    XCTAssertEqual(typed(h), ["y"])
    _ = h.model.reviewSubmitted(pass: 1, launchText: launch, finalText: h.model.edit!.source)
    XCTAssertEqual(h.model.typedRanges, [])
    XCTAssertTrue(h.model.review.isOn, "a sent pass leaves review on")
  }

  // MARK: Review stays on after a pass

  private func select(_ needle: String, in h: inout Harness) {
    h.run(h.model.setSelection(h.range(of: needle)))
  }

  /// With review on: "two" marked with 1, and "y" typed at the start and saved, the way `s` leaves the draft. Returns
  /// the text the pass's hand-edit diff starts from.
  private func markAndType(in h: inout Harness) -> String {
    let launch = h.model.review.snapshot!
    select("two", in: &h)
    h.key(.char("1"))
    h.key(.char("i"))
    h.model.edit?.move(to: 0, extend: false)
    h.keys("y")
    h.key(.escape)
    return launch
  }

  func testASentPassLeavesReviewOnWithNoMarksAndANewBaseline() {
    var h = reviewing("One two three\n")
    let launch = markAndType(in: &h)
    XCTAssertEqual(marked(h), ["two"])
    XCTAssertEqual(h.model.source, "yOne two three\n")
    let sent = h.model.source
    h.run(h.model.reviewSubmitted(pass: 1, launchText: launch, finalText: sent))
    XCTAssertTrue(h.model.review.isOn)
    XCTAssertTrue(h.model.review.marks.isEmpty)
    XCTAssertEqual(h.model.review.pass, 1)
    XCTAssertEqual(h.model.review.snapshot, sent)
    XCTAssertNil(h.model.review.lastSent)
    XCTAssertEqual(h.model.review.style, .standard)
    XCTAssertEqual(h.model.typedRanges, [])
  }

  func testSWithNothingNewAfterAPassSaysSo() {
    var h = reviewing("One two three\n")
    let launch = markAndType(in: &h)
    h.run(h.model.reviewSubmitted(pass: 1, launchText: launch, finalText: h.model.source))
    let effects = h.key(.char("s"))
    XCTAssertFalse(effects.contains(.submitReview))
    XCTAssertEqual(h.model.status.message?.text, "Nothing to send: mark text or edit the draft first")
  }

  func testADiskChangeWhileAPassIsInFlightIsNotAHandEditInTheNextPass() {
    let text = "Alpha\n\nBeta\n"
    var h = reviewing(text)
    let launch = h.model.review.snapshot!
    h.key(.char("i"))
    h.model.edit?.move(to: offset(of: "\n\nBeta", in: text), extend: false)
    h.keys("!")
    h.key(.escape)
    let sent = h.model.source
    XCTAssertEqual(sent, "Alpha!\n\nBeta\n")
    // The agent writes while the pass is on its way, before the host reports it delivered.
    h.system.files["/docs/guide.md"] = "Alpha!\n\nBeta gamma\n"
    h.run(h.model.fileChanged(source: "Alpha!\n\nBeta gamma\n", at: h.now))
    h.run(h.model.reviewSubmitted(pass: 1, launchText: launch, finalText: sent))
    XCTAssertEqual(h.model.review.snapshot, "Alpha!\n\nBeta gamma\n")
    XCTAssertEqual(h.model.typedRanges, [], "neither the sent hand edit nor the agent's change is a new hand edit")
  }

  func testASpeedyBatchLeavesReviewOnInSpeedyStyle() {
    var h = reviewing("One two three\n")
    h.run(h.model.applyReviewStyle(.speedy, at: h.now))
    select("two", in: &h)
    h.key(.char("1"))
    XCTAssertEqual(marked(h), ["two"])
    h.run(h.model.reviewSubmitted(pass: 1, launchText: h.model.source, finalText: h.model.source))
    XCTAssertTrue(h.model.review.isOn)
    XCTAssertEqual(h.model.review.style, .speedy)
    XCTAssertTrue(h.model.review.marks.isEmpty)
  }

  func testADeliveredPassWithNoLogRecordKeepsThePassNumber() {
    var h = reviewing("One two three\n")
    h.model.setReviewPass(3)
    select("two", in: &h)
    h.key(.char("1"))
    h.run(h.model.reviewSubmitted(pass: 0, launchText: h.model.source, finalText: h.model.source))
    XCTAssertTrue(h.model.review.isOn)
    XCTAssertTrue(h.model.review.marks.isEmpty)
    XCTAssertEqual(h.model.review.pass, 3, "a send whose log record was not written does not reset the numbering")
    select("three", in: &h)
    h.key(.char("1"))
    h.key(.char("M"))
    XCTAssertEqual(h.model.marksList?.pass, 4)
  }

  // MARK: termdown review --speedy on an open review

  private let guide = URL(fileURLWithPath: "/docs/guide.md")

  func testAskingForSpeedyOnAnOpenStandardReviewSwitchesItAndKeepsTheMarks() {
    var h = reviewing("One two three\n")
    select("two", in: &h)
    h.key(.char("1"))
    XCTAssertEqual(h.model.review.style, .standard)
    h.run(h.model.openForReview(guide, style: .speedy, at: h.now))
    XCTAssertTrue(h.model.review.isOn)
    XCTAssertEqual(h.model.review.style, .speedy)
    XCTAssertEqual(h.model.review.marks.count, 1)
    XCTAssertEqual(h.model.status.message?.text, ViewerInteraction.reviewNowSpeedyMessage)
    XCTAssertEqual(h.model.status.message?.text, "Review is now speedy: w sends one, s sends all")
    h.run(h.model.openForReview(guide, at: h.now))
    XCTAssertEqual(h.model.review.style, .speedy, "the request is spent, and a plain one does not switch back")
  }

  func testAPlainRequestNeverSwitchesAnOpenReview() {
    var h = reviewing("One two three\n")
    h.run(h.model.applyReviewStyle(.speedy, at: h.now))
    h.run(h.model.openForReview(guide, at: h.now))
    XCTAssertEqual(h.model.review.style, .speedy)
    XCTAssertEqual(h.model.status.message?.text, "Review is already on")
    h.run(h.model.openForReview(guide, style: .speedy, at: h.now))
    XCTAssertEqual(h.model.review.style, .speedy)
    XCTAssertEqual(h.model.status.message?.text, "Review is already on", "already speedy: nothing to switch")

    var standard = reviewing("One two three\n")
    standard.run(standard.model.openForReview(guide, at: standard.now))
    XCTAssertEqual(standard.model.review.style, .standard)
    XCTAssertEqual(standard.model.status.message?.text, "Review is already on")
  }

  func testAskingForSpeedyWhileAPassIsOnItsWayWaits() {
    var h = reviewing("One two three\n")
    select("two", in: &h)
    h.key(.char("1"))
    h.run(h.model.setReviewSending(.batch))
    h.run(h.model.openForReview(guide, style: .speedy, at: h.now))
    XCTAssertEqual(h.model.review.style, .standard)
    XCTAssertEqual(h.model.review.marks.count, 1)
    XCTAssertEqual(h.model.status.message?.text, ViewerInteraction.sendingMessage)
    h.run(h.model.setReviewSending(.idle))
    h.run(h.model.openForReview(guide, at: h.now))
    XCTAssertEqual(h.model.review.style, .standard, "the dropped request does not come back later")
  }

  func testSwitchingToSpeedyRebuildsAnOpenMarksList() {
    var h = reviewing("One two three\n")
    select("two", in: &h)
    h.key(.char("1"))
    h.key(.char("M"))
    XCTAssertEqual(h.model.marksList?.sends, false)
    h.effects = []
    h.run(h.model.openForReview(guide, style: .speedy, at: h.now))
    XCTAssertEqual(h.model.marksList?.sends, true)
    XCTAssertTrue(h.effects.contains(.redrawAll))
  }
}
