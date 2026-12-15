import Foundation
import TermDownCore
import TermDownRender
import XCTest

import TermDownRender
@testable import TermDownInteraction

final class ReviewKeysTests: XCTestCase {
  private func marked(_ h: Harness) -> [String] {
    let bytes = Array(h.model.source.utf8)
    return h.model.review.marks.marks.map { String(decoding: bytes[$0.range], as: UTF8.self) }
  }

  private func reviewing(_ markdown: String) -> Harness {
    var h = Harness(markdown)
    h.connectAgent()
    h.key(.char("m"))
    return h
  }

  private func speedy(_ markdown: String) -> Harness {
    var h = reviewing(markdown)
    h.run(h.model.applyReviewStyle(.speedy, at: 0))
    return h
  }

  private func select(_ needle: String, in h: inout Harness) {
    h.run(h.model.setSelection(h.range(of: needle)))
  }

  func testMTurnsReviewOnWithASnapshotAndOffClearingMarks() {
    var h = Harness("Some text here.\n")
    h.connectAgent()
    let on = h.key(.char("m"))
    XCTAssertTrue(h.model.review.isOn)
    XCTAssertEqual(h.model.review.snapshot, "Some text here.\n")
    XCTAssertTrue(on.contains(.reviewLaunched))
    XCTAssertNotNil(h.model.status.message)
    select("text", in: &h)
    h.key(.char("1"))
    XCTAssertEqual(h.model.review.marks.count, 1)
    h.key(.char("m"))
    XCTAssertTrue(h.model.review.isOn, "marks are kept until the discard is confirmed")
    let off = h.key(.char("y"))
    XCTAssertFalse(h.model.review.isOn)
    XCTAssertTrue(h.model.review.marks.isEmpty)
    XCTAssertFalse(off.contains(.reviewLaunched))
    XCTAssertTrue(off.contains { if case .redraw = $0 { true } else { false } }, "the cleared band is redrawn")
  }

  func testADigitMarksTheSelectedSourceAndRedrawsIt() {
    var h = reviewing("An intro — then **bold target** and more.\n")
    select("target", in: &h)
    let effects = h.key(.char("1"))
    XCTAssertEqual(marked(h), ["target"], "the mark is the exact source bytes, past the em dash and markup")
    XCTAssertEqual(h.model.review.marks.marks.first?.type, "delete")
    XCTAssertTrue(effects.contains { if case .redraw = $0 { true } else { false } })
    XCTAssertEqual(h.model.renderedReviewMarks, [RenderedReviewMark(rendered: h.range(of: "target")!, color: "#ef4444")])
  }

  func testDigitsDoNothingWithReviewModeOff() {
    var h = Harness("Some text here.\n")
    select("text", in: &h)
    for digit in "123456789" { XCTAssertEqual(h.key(.char(digit)), []) }
    XCTAssertTrue(h.model.review.marks.isEmpty)
    XCTAssertNil(h.model.noteField)
  }

  func testADigitsOnlySelectionDoesNotAnnotate() {
    var h = reviewing("Revenue grew 40% this year.\n")
    select("40%", in: &h)
    h.key(.char("2"))
    XCTAssertTrue(h.model.review.marks.isEmpty)
  }

  func testNineAsksForANoteAndEnterRecordsIt() {
    var h = reviewing("Some text here.\n")
    select("text", in: &h)
    h.key(.char("9"))
    XCTAssertEqual(h.model.noteField, "")
    XCTAssertNil(h.model.status.findField, "the note is typed in a floating dialog, not the status bar")
    XCTAssertEqual(
      h.model.noteDialog,
      NoteDialogContent(
        title: "Note", prompt: "Instruction for this passage:", excerpt: "text", text: "", color: "#9ca3af"))
    h.keys("say copy")
    h.send(.paste(" instead"))
    h.key(.backspace)
    XCTAssertEqual(h.model.noteDialog?.text, "say copy instea")
    h.key(.enter)
    XCTAssertNil(h.model.noteField)
    XCTAssertNil(h.model.noteDialog)
    XCTAssertEqual(marked(h), ["text"])
    XCTAssertEqual(h.model.review.marks.marks.first?.type, "note")
    XCTAssertEqual(h.model.review.marks.marks.first?.note, "say copy instea")
  }

  func testNineWithEscapeOrAnEmptyNoteRecordsNothing() {
    var h = reviewing("Some text here.\n")
    select("text", in: &h)
    h.key(.char("9"))
    h.keys("drop")
    h.key(.escape)
    XCTAssertNil(h.model.noteField)
    h.key(.char("9"))
    h.keys("  ")
    h.key(.enter)
    XCTAssertNil(h.model.noteField)
    XCTAssertTrue(h.model.review.marks.isEmpty)
  }

  func testURemovesTheLastMark() {
    var h = reviewing("One two three.\n")
    select("One", in: &h)
    h.key(.char("1"))
    select("three", in: &h)
    h.key(.char("3"))
    let effects = h.key(.char("U"))
    XCTAssertEqual(marked(h), ["One"])
    XCTAssertTrue(effects.contains { if case .redraw = $0 { true } else { false } })
  }

  func testXRemovesTheMarksOverlappingTheSelection() {
    var h = reviewing("One two three four.\n")
    select("One", in: &h)
    h.key(.char("1"))
    select("three", in: &h)
    h.key(.char("2"))
    select("four", in: &h)
    h.key(.char("3"))
    select("two three", in: &h)
    h.key(.char("x"))
    XCTAssertEqual(marked(h), ["One", "four"])
  }

  func testSSubmitsThePassAndFDoesNothing() {
    var h = reviewing("Some text here.\n")
    select("text", in: &h)
    h.key(.char("1"))
    XCTAssertEqual(h.key(.char("F")), [], "there is no separate finish")
    XCTAssertTrue(h.model.review.isOn)
    XCTAssertTrue(h.key(.char("s")).contains(.submitReview))
  }

  func testDuringABatchSendTheMarkKeysWaitAndDuringASingleSendSWaits() {
    var h = reviewing("One two three.\n")
    select("One", in: &h)
    h.key(.char("1"))
    h.run(h.model.setReviewSending(.batch))
    select("three", in: &h)
    for key in "2Uxswm" {
      h.key(.char(key))
      XCTAssertEqual(h.model.status.message?.text, "Sending…", String(key))
    }
    XCTAssertEqual(marked(h), ["One"])
    h.key(.char("j"))
    XCTAssertEqual(h.model.status.message?.text, "Sending…", "scrolling still works and shows nothing new")
    h.run(h.model.setReviewSending(.single))
    XCTAssertFalse(h.key(.char("s")).contains(.submitReview))
    XCTAssertEqual(h.model.status.message?.text, "Still sending: press s again in a moment")
  }

  func testSubmitNeedsReviewMode() {
    var h = Harness("Some text here.\n")
    XCTAssertFalse(h.key(.char("s")).contains(.submitReview))
    XCTAssertEqual(h.model.status.message?.text, "Review is off: m starts it")
  }

  private func editSelecting(_ needle: String, in h: inout Harness) {
    h.key(.char("i"))
    let bytes = Array(h.model.source.utf8)
    let target = Array(needle.utf8)
    let lower = (0...(bytes.count - target.count)).first { Array(bytes[$0..<($0 + target.count)]) == target }!
    h.model.edit?.move(to: lower, extend: false)
    h.model.edit?.move(to: lower + target.count, extend: true)
  }

  func testEditModeDigitMarksAWordSelectionAndLeavesTheText() {
    var h = reviewing("Some text here.\n")
    editSelecting("text", in: &h)
    h.key(.char("4"))
    XCTAssertEqual(h.model.edit?.source, "Some text here.\n")
    XCTAssertEqual(marked(h), ["text"])
    XCTAssertEqual(h.model.review.marks.marks.first?.type, "shorten")
  }

  func testEditModeMarkSpendsTheSelectionSoTheNextKeyCannotReplaceTheMarkedText() {
    var h = reviewing("Some text here.\n")
    editSelecting("text", in: &h)
    h.key(.char("4"))
    XCTAssertNil(h.model.edit?.selection, "the mark is made, so the selection is spent")
    h.key(.right)
    h.key(.char("x"))
    XCTAssertEqual(h.model.edit?.source, "Some text xhere.\n")
    XCTAssertEqual(marked(h), ["text"], "the marked text is still there to send")
  }

  func testSpeedyEditModeWRightAfterAMarkSendsItInsteadOfTypingOverIt() throws {
    var h = speedy("Some text here.\n")
    editSelecting("text", in: &h)
    h.key(.char("4"))
    let mark = try XCTUnwrap(h.model.review.marks.marks.first)
    XCTAssertTrue(h.key(.char("w")).contains(.sendMark(seq: mark.seq)))
    XCTAssertEqual(h.model.edit?.source, "Some text here.\n", "neither the w nor the marked text is typed over")
    XCTAssertEqual(marked(h), ["text"])
    XCTAssertNotNil(h.model.edit, "editing goes on while one mark is on its way")
  }

  func testEditModeSRightAfterAMarkSendsThePass() {
    var h = reviewing("Some text here.\n")
    editSelecting("text", in: &h)
    h.key(.char("4"))
    XCTAssertTrue(h.key(.char("s")).contains(.submitReview))
    XCTAssertEqual(h.model.review.marks.count, 1)
    var w = reviewing("Some text here.\n")
    editSelecting("text", in: &w)
    w.key(.char("4"))
    w.key(.char("w"))
    XCTAssertEqual(w.model.edit?.source, "Some text here.\n")
    XCTAssertEqual(w.model.status.message?.text, "w sends one mark in speedy review; s sends the pass")
  }

  func testEditModeWAfterANoteSavedWithEnterSendsItsMark() throws {
    var h = speedy("Some text here.\n")
    editSelecting("text", in: &h)
    h.key(.char("9"))
    h.keys("why")
    h.key(.enter)
    let mark = try XCTUnwrap(h.model.review.marks.marks.first)
    XCTAssertTrue(h.key(.char("w")).contains(.sendMark(seq: mark.seq)))
    XCTAssertEqual(h.model.edit?.source, "Some text here.\n")
  }

  func testEditModeDigitRightAfterAMarkAsksForANewSelectionLikeViewing() throws {
    var h = speedy("Some text here.\n")
    editSelecting("text", in: &h)
    h.key(.char("4"))
    h.key(.char("2"))
    XCTAssertEqual(h.model.edit?.source, "Some text here.\n", "a repeated digit types nothing")
    XCTAssertEqual(h.model.status.message?.text, "Select text to mark")
    XCTAssertEqual(h.model.review.marks.count, 1)
    let mark = try XCTUnwrap(h.model.review.marks.marks.first)
    XCTAssertTrue(h.key(.char("w")).contains(.sendMark(seq: mark.seq)), "w still sends the mark")
  }

  func testEditModeWTypesOnceAnyOtherInputFollowsTheMark() {
    var h = speedy("Some text here.\n")
    editSelecting("text", in: &h)
    h.key(.char("4"))
    h.key(.right)
    h.key(.char("w"))
    h.key(.char("s"))
    XCTAssertEqual(h.model.edit?.source, "Some text wshere.\n", "only the key right after a mark sends")
    var pasted = speedy("Some text here.\n")
    editSelecting("text", in: &pasted)
    pasted.key(.char("4"))
    pasted.send(.paste("!"))
    pasted.key(.char("w"))
    XCTAssertEqual(pasted.model.edit?.source, "Some text!w here.\n")
  }

  func testEditModeNoteFieldTakesTheKeysNotTheText() {
    var h = reviewing("Some text here.\n")
    editSelecting("text", in: &h)
    h.key(.char("9"))
    h.keys("cut")
    h.key(.enter)
    XCTAssertEqual(h.model.edit?.source, "Some text here.\n")
    XCTAssertEqual(h.model.review.marks.marks.first?.note, "cut")
  }

  func testEditModeDigitTypesOverAFigure() {
    var h = reviewing("Revenue grew 40% this year.\n")
    editSelecting("40%", in: &h)
    h.key(.char("5"))
    XCTAssertEqual(h.model.edit?.source, "Revenue grew 5 this year.\n")
    XCTAssertTrue(h.model.review.marks.isEmpty)
  }

  func testEditModeDigitTypesWithReviewModeOff() {
    var h = Harness("Some text here.\n")
    editSelecting("text", in: &h)
    h.key(.char("1"))
    XCTAssertEqual(h.model.edit?.source, "Some 1 here.\n")
    XCTAssertTrue(h.model.review.marks.isEmpty)
  }

  func testDuringABatchSendEditingWaits() {
    var h = reviewing("Some text here.\n")
    h.run(h.model.setReviewSending(.batch))
    h.key(.char("i"))
    XCTAssertNil(h.model.edit, "the agent is about to edit the draft for the pass on its way")
    XCTAssertEqual(h.model.status.message?.text, "Sending…")
    h.run(h.model.setReviewSending(.idle))
    h.key(.char("i"))
    XCTAssertNotNil(h.model.edit)
  }

  func testDuringABatchSendAnEditModeDigitMakesNoMark() {
    var h = reviewing("Some text here.\n")
    editSelecting("text", in: &h)
    h.run(h.model.setReviewSending(.batch))
    h.key(.char("2"))
    XCTAssertEqual(marked(h), [], "the pass on its way holds the marks it sends, so a mark made now would be lost")
    XCTAssertEqual(h.model.edit?.source, "Some text here.\n", "the digit neither marks nor types")
    XCTAssertEqual(h.model.status.message?.text, "Sending…")
  }

  func testZeroStillResetsZoomInReviewMode() {
    var h = reviewing("Some text here.\n")
    h.key(.char("+"))
    select("text", in: &h)
    h.key(.char("0"))
    XCTAssertEqual(h.model.zoom, 1)
    XCTAssertTrue(h.model.review.marks.isEmpty)
  }

  func testMarkingClearsTheSelection() {
    var h = reviewing("Some text here.\n")
    select("text", in: &h)
    h.key(.char("3"))
    XCTAssertEqual(h.model.review.marks.count, 1)
    XCTAssertNil(h.model.selection)
    h.key(.char("3"))
    XCTAssertEqual(h.model.review.marks.count, 1, "no selection, no new mark")
    XCTAssertEqual(h.model.status.message?.text, "Select text to mark")
  }

  func testEscClearsSelectionInReview() {
    var h = reviewing("Some text here.\n")
    select("text", in: &h)
    h.key(.escape)
    XCTAssertNil(h.model.selection)
  }

  func testGoWithNothingIsRefused() {
    var h = reviewing("Some text here.\n")
    let effects = h.key(.char("s"))
    XCTAssertFalse(effects.contains(.submitReview))
    XCTAssertEqual(h.model.status.message?.text, "Nothing to send: mark text or edit the draft first")
  }

  func testSendWithMarksOrTypedEditsIsAllowed() {
    var marked = reviewing("Some text here.\n")
    select("text", in: &marked)
    marked.key(.char("1"))
    XCTAssertTrue(marked.key(.char("s")).contains(.submitReview))
    var edited = reviewing("Some text here.\n")
    edited.key(.char("i"))
    edited.key(.char("x"))
    edited.key(.escape)
    XCTAssertNotEqual(edited.model.source, edited.model.review.snapshot)
    XCTAssertTrue(edited.key(.char("s")).contains(.submitReview))
  }

  func testSpeedySWithNoMarksSendsNothingEvenWithTypedEdits() {
    var h = reviewing("Some text here.\n")
    h.run(h.model.applyReviewStyle(.speedy, at: 0))
    h.key(.char("i"))
    h.key(.char("x"))
    h.key(.escape)
    XCTAssertFalse(h.key(.char("s")).contains(.submitReview))
    XCTAssertEqual(h.model.status.message?.text, "No marks to send: select text, then 1-9")
  }

  /// The pane pixel at the center of a legend key, found with a status bar built like the host's.
  private func legendCenter(_ key: String, in h: Harness) throws -> (x: Int, y: Int) {
    let geometry = h.model.geometry
    let height = StatusBar.height(cellPixelHeight: geometry.rowHeight, backingScale: 2)
    let bar = StatusBar(palette: .fallback(dark: true), backingScale: 2)
    let rect = CGRect(x: 0, y: geometry.contentHeight, width: geometry.width, height: height)
    let entry = try XCTUnwrap(bar.legendRects(h.model.status, in: rect).first { $0.key == key })
    return (Int(entry.rect.midX), Int(entry.rect.midY))
  }

  func testClickingALegendDigitMarksTheSelection() throws {
    var h = reviewing("An intro — then **bold target** and more.\n")
    select("target", in: &h)
    let point = try legendCenter("1", in: h)
    let pressed = h.paneMouse(.press, x: point.x, y: point.y)
    XCTAssertEqual(marked(h), ["target"])
    XCTAssertEqual(h.model.review.marks.marks.first?.type, "delete")
    XCTAssertTrue(pressed.contains { if case .redraw = $0 { true } else { false } })
    XCTAssertNil(h.model.selection, "the selection is spent once the mark is made")
    h.paneMouse(.release, x: point.x, y: point.y)
    XCTAssertEqual(h.model.review.marks.count, 1)
  }

  func testClickingALegendDigitDuringABatchSendWaitsToo() throws {
    var h = reviewing("An intro then a target and more.\n")
    h.run(h.model.setReviewSending(.batch))
    select("target", in: &h)
    let point = try legendCenter("1", in: h)
    h.paneMouse(.press, x: point.x, y: point.y)
    XCTAssertEqual(marked(h), [], "the pass on its way holds the marks it sends, so a mark made now would be lost")
    XCTAssertEqual(h.model.status.message?.text, "Sending…")
  }

  func testClickingALegendDigitMarksANumericSelectionToo() throws {
    var h = reviewing("Revenue grew 40% this year.\n")
    select("40%", in: &h)
    let point = try legendCenter("2", in: h)
    h.paneMouse(.press, x: point.x, y: point.y)
    XCTAssertEqual(marked(h), ["40%"], "a click has no digit to type, so the figure is marked")
  }

  func testClickingALegendDigitWithoutASelectionSaysSo() throws {
    var h = reviewing("Some text here.\n")
    let point = try legendCenter("1", in: h)
    h.paneMouse(.press, x: point.x, y: point.y)
    XCTAssertTrue(h.model.review.marks.isEmpty)
    XCTAssertEqual(h.model.status.message?.text, "Select text to mark")
  }

  func testClickingTheStatusBarOutsideTheLegendDoesNothing() {
    var h = reviewing("Some text here.\n")
    select("text", in: &h)
    h.paneMouse(.press, x: 1, y: Int(h.model.geometry.contentHeight) + 2)
    XCTAssertTrue(h.model.review.marks.isEmpty)
    XCTAssertNotNil(h.model.selection)
  }

  func testDAsksTheHostForTheChangesSinceTheLastPassWhileReviewing() {
    var h = reviewing("Some text here.\n")
    XCTAssertEqual(h.key(.char("D")), [.showChanges])
    XCTAssertTrue(h.model.review.isOn, "looking at the changes leaves review as it was")
  }

  func testDWorksWithReviewOff() {
    var h = Harness("Some text here.\n")
    XCTAssertEqual(h.key(.char("D")), [.showChanges], "the changes since a pass are worth seeing after review ends")
    XCTAssertFalse(h.model.review.isOn)
  }

  func testTheStyleIsTheSettingUnlessTheRequestAskedForSpeedy() {
    var h = Harness("Some text here.\n")
    h.connectAgent()
    h.key(.char("m"))
    XCTAssertEqual(h.model.review.style, .standard)
    h.run(h.model.applyReviewStyle(.speedy, at: 0))
    XCTAssertEqual(h.model.review.style, .speedy)
    XCTAssertEqual(
      h.model.status.message?.text, "Speedy review on: select text, then 1-9 to mark, s sends all, w turns speedy off")
    h.key(.char("m"))
    XCTAssertFalse(h.model.review.isOn)
    XCTAssertEqual(h.model.review.style, .standard, "the style ends with the review")

    h.run(h.model.openForReview(URL(fileURLWithPath: "/docs/guide.md"), style: .speedy, at: 0))
    XCTAssertTrue(h.model.review.isOn)
    h.run(h.model.applyReviewStyle(.standard, at: 0))
    XCTAssertEqual(h.model.review.style, .speedy, "termdown review --speedy wins over the setting for that review")
    XCTAssertNil(h.model.reviewStyleRequest, "the request is spent")
  }

  func testWSendsTheMarkInTheSelectionElseTheLastMade() {
    var h = speedy("One two three four.\n")
    select("One", in: &h)
    h.key(.char("1"))
    select("three", in: &h)
    h.key(.char("2"))
    let seqs = h.model.review.marks.marks.map(\.seq)
    XCTAssertEqual(h.key(.char("w")), [.sendMark(seq: seqs[1])], "no selection: the mark made last")
    select("One two", in: &h)
    XCTAssertEqual(h.key(.char("w")), [.sendMark(seq: seqs[0])], "the mark in the selection")
    XCTAssertEqual(h.model.review.marks.count, 2, "the host drops a mark only once it is sent")
  }

  func testWTurnsSpeedyOnInAStandardReviewKeepingTheMarks() {
    var h = reviewing("One two three.\n")
    select("two", in: &h)
    h.key(.char("1"))
    h.key(.escape)
    h.key(.char("j"))
    h.key(.char("w"))
    XCTAssertTrue(h.model.speedyOn)
    XCTAssertEqual(h.model.review.marks.count, 1)
    XCTAssertEqual(h.model.status.message?.text, ViewerInteraction.reviewNowSpeedyMessage)
  }

  func testWWithReviewOffStartsASpeedyReview() {
    var h = Harness("Some text here.\n")
    h.connectAgent()
    XCTAssertTrue(h.key(.char("w")).contains(.reviewLaunched))
    // The host reads the review-style setting as review turns on; the `w` asked for speedy, which wins.
    h.run(h.model.applyReviewStyle(.standard, at: h.now))
    XCTAssertTrue(h.model.review.isOn)
    XCTAssertTrue(h.model.speedyOn)
  }

  func testWAloneTurnsSpeedyOffAndReviewStaysOnWithItsMarks() {
    var h = speedy("One two three.\n")
    select("two", in: &h)
    h.key(.char("1"))
    h.key(.char("j"))
    XCTAssertEqual(h.key(.char("w")).filter { if case .sendMark = $0 { true } else { false } }, [])
    XCTAssertFalse(h.model.speedyOn)
    XCTAssertTrue(h.model.review.isOn)
    XCTAssertEqual(h.model.review.style, .standard)
    XCTAssertEqual(h.model.review.marks.count, 1)
    XCTAssertEqual(h.model.status.message?.text, ViewerInteraction.speedyOffMessage)
    h.key(.char("w"))
    XCTAssertTrue(h.model.speedyOn, "w again turns it back on")
  }

  func testWWithNoMarksTurnsSpeedyOff() {
    var h = speedy("Some text here.\n")
    h.key(.char("w"))
    XCTAssertFalse(h.model.speedyOn)
    XCTAssertTrue(h.model.review.isOn)
  }

  func testSpeedyStaysOnWhileASendIsOnItsWay() {
    var h = speedy("One two three.\n")
    select("two", in: &h)
    h.key(.char("1"))
    h.key(.char("s"))
    h.run(h.model.setReviewSending(.batch))
    h.key(.char("j"))
    h.key(.char("w"))
    XCTAssertTrue(h.model.speedyOn, "the send was made in speedy style, so the style waits for it")
  }

  func testTheFlameFlickersOnlyWhileSpeedyIsOn() throws {
    var h = reviewing("Some text here.\n")
    XCTAssertNil(h.model.flameDeadline)
    h.key(.char("w"))
    XCTAssertEqual(h.model.flameDeadline, 0, "due at the next tick")
    let frame = h.model.flameFrame
    XCTAssertTrue(h.model.tick(at: 1_000).contains(.redrawStatusBar))
    XCTAssertEqual(h.model.flameFrame, frame + 1)
    XCTAssertEqual(h.model.flameDeadline, 1_000 + ViewerInteraction.flameNanoseconds)
    XCTAssertEqual(h.model.status.review?.flame, frame + 1)
    h.key(.char("w"))
    XCTAssertNil(h.model.flameDeadline)
    XCTAssertNil(h.model.status.review?.flame)
    h.key(.char("w"))
    h.key(.char("m"))
    XCTAssertNil(h.model.flameDeadline, "review off ends speedy and its flame")
  }

  func testASentMarkLeavesAndReviewStaysOnWithTheRest() {
    var h = speedy("One two three.\n")
    select("One", in: &h)
    h.key(.char("1"))
    select("three", in: &h)
    h.key(.char("2"))
    let snapshot = h.model.review.snapshot
    let text = h.model.source
    h.run(h.model.reviewMarkSent(h.model.review.marks.marks[0], pass: 4, launchText: text, finalText: text))
    XCTAssertTrue(h.model.review.isOn)
    XCTAssertEqual(marked(h), ["three"])
    XCTAssertEqual(h.model.review.pass, 4)
    XCTAssertEqual(h.model.review.snapshot, snapshot, "the snapshot stays")
  }

  func testAMarkRetypedOrRenotedWhileOnItsWayStays() {
    var h = speedy("One two three.\n")
    select("One", in: &h)
    h.key(.char("1"))
    let sent = h.model.review.marks.marks[0]
    h.key(.char("M"))
    h.key(.char("2"))
    let text = h.model.source
    h.run(h.model.reviewMarkSent(sent, pass: 1, launchText: text, finalText: text))
    XCTAssertEqual(h.model.review.marks.marks.map(\.type), ["awkward"], "the agent got the old type; the new one stays")
    XCTAssertEqual(h.model.review.pass, 1)
  }

  func testEachSentMarkMovesTheTextTheNextSendIsDiffedAgainst() {
    var h = speedy("One two three.\n")
    select("One", in: &h)
    h.key(.char("1"))
    let launch = "One two three.\n"
    let typed = "One two three!\n"
    h.run(h.model.reviewMarkSent(h.model.review.marks.marks[0], pass: 1, launchText: launch, finalText: typed))
    XCTAssertEqual(h.model.review.lastSent, typed)
    XCTAssertEqual(h.model.review.snapshot, launch, "the typed-edits overlay still counts from review start")
  }

  func testTheMarksListKeepsItsMarksAsTheyAreWhileAPassIsOnItsWay() {
    var h = speedy("One two three.\n")
    select("One", in: &h)
    h.key(.char("1"))
    h.key(.char("M"))
    h.run(h.model.setReviewSending(.batch))
    for key: Character in ["x", "2", "9", "n"] {
      h.key(.char(key))
      XCTAssertEqual(h.model.status.message?.text, "Sending…")
    }
    XCTAssertEqual(h.model.review.marks.marks.map(\.type), ["delete"])
    XCTAssertNil(h.model.noteField)
  }

  func testWInTheMarksListSendsTheListedMarkAndTheListStays() {
    var h = speedy("One two three.\n")
    select("three", in: &h)
    h.key(.char("2"))
    select("One", in: &h)
    h.key(.char("1"))
    h.key(.char("M"))
    let first = h.model.review.marks.marks.first { $0.type == "delete" }!.seq
    XCTAssertEqual(h.key(.char("w")), [.sendMark(seq: first)], "row 0 is the first mark in document order")
    XCTAssertNotNil(h.model.marksList)
  }

  func testCtrlEnterInTheNoteDialogRecordsTheNoteAndSendsItsMark() throws {
    var h = speedy("Some text here.\n")
    select("text", in: &h)
    h.key(.char("9"))
    XCTAssertEqual(h.model.noteDialog?.sends, true)
    XCTAssertEqual(
      h.model.noteDialog?.footer, "Enter adds the note  \u{00B7}  Ctrl-Enter adds and sends  \u{00B7}  Esc cancels")
    for character in "why?" { h.key(.char(character)) }
    let effects = h.key(.modified(.enter, .control))
    let mark = try XCTUnwrap(h.model.review.marks.marks.first)
    XCTAssertEqual(mark.note, "why?")
    XCTAssertTrue(effects.contains(.sendMark(seq: mark.seq)))
    XCTAssertNil(h.model.noteField)
  }

  func testCtrlEnterOutsideSpeedyReviewOnlyRecordsTheNote() {
    var h = reviewing("Some text here.\n")
    select("text", in: &h)
    h.key(.char("9"))
    XCTAssertEqual(h.model.noteDialog?.sends, false)
    XCTAssertEqual(h.model.noteDialog?.footer, "Enter adds the note  \u{00B7}  Esc cancels")
    h.key(.char("x"))
    let effects = h.key(.modified(.enter, .control))
    XCTAssertEqual(h.model.review.marks.marks.first?.note, "x")
    XCTAssertFalse(effects.contains { if case .sendMark = $0 { true } else { false } })
  }

  func testCtrlEnterOnAListedNoteSendsThatMark() {
    var h = speedy("One two.\n")
    select("One", in: &h)
    h.key(.char("1"))
    h.key(.char("M"))
    h.key(.char("9"))
    for character in "keep?" { h.key(.char(character)) }
    let seq = h.model.review.marks.marks[0].seq
    XCTAssertTrue(h.key(.modified(.enter, .control)).contains(.sendMark(seq: seq)))
    XCTAssertEqual(h.model.review.marks.marks[0].note, "keep?")
  }

  func testAnEmptyNoteWithCtrlEnterRecordsAndSendsNothing() {
    var h = speedy("Some text here.\n")
    select("text", in: &h)
    h.key(.char("9"))
    XCTAssertFalse(h.key(.modified(.enter, .control)).contains { if case .sendMark = $0 { true } else { false } })
    XCTAssertTrue(h.model.review.marks.isEmpty)
  }
}
