import Foundation
import TermDownCore
import XCTest

@testable import TermDownInteraction

final class ReviewMarksTests: XCTestCase {
  private func range(of needle: String, in source: String, occurrence: Int = 0) -> Range<Int> {
    let bytes = Array(source.utf8)
    let target = Array(needle.utf8)
    var found = 0
    for start in 0...(bytes.count - target.count) where Array(bytes[start..<(start + target.count)]) == target {
      if found == occurrence { return start..<(start + target.count) }
      found += 1
    }
    fatalError("\(needle) not found")
  }

  private func slice(_ mark: ReviewMark, _ source: String) -> String {
    String(decoding: Array(source.utf8)[mark.range], as: UTF8.self)
  }

  func testAnEmDashBeforeTheMarkGivesUTF16Columns() throws {
    let source = "Title\nWe ship — fast and safe.\n"
    var marks = ReviewMarks()
    marks.add(range(of: "fast", in: source), type: "cringe", label: "Cringe")
    let annotation = try XCTUnwrap(marks.annotations(in: Array(source.utf8)).first)
    XCTAssertEqual(annotation.line, 2)
    XCTAssertEqual(annotation.colFrom, 10, "the em dash is one UTF-16 unit, not three bytes")
    XCTAssertEqual(annotation.endLine, 2)
    XCTAssertEqual(annotation.colTo, 14)
    XCTAssertEqual(annotation.text, "fast")
  }

  func testARepeatedPhraseGetsOccurrenceTwo() throws {
    let source = "We shipped fast. We shipped fast.\n"
    var marks = ReviewMarks()
    marks.add(range(of: "shipped fast", in: source, occurrence: 1), type: "awkward", label: "Awkward")
    let annotation = try XCTUnwrap(marks.annotations(in: Array(source.utf8)).first)
    XCTAssertEqual(annotation.occurrence, 2)
    XCTAssertEqual(annotation.colFrom, 20)
  }

  func testAThreeLineSelectionSpansLinesWithTheRightContext() throws {
    let source = "Intro.\nFirst line here.\nSecond line.\nThird line ends.\nOutro.\n"
    var marks = ReviewMarks()
    let start = range(of: "line here", in: source).lowerBound
    let end = range(of: "Third", in: source).upperBound
    marks.add(start..<end, type: "shorten", label: "Shorten")
    let annotation = try XCTUnwrap(marks.annotations(in: Array(source.utf8)).first)
    XCTAssertEqual(annotation.text, "line here.\nSecond line.\nThird")
    XCTAssertEqual(annotation.context, "First line here.\nSecond line.\nThird line ends.")
    XCTAssertEqual(annotation.line, 2)
    XCTAssertEqual(annotation.colFrom, 6)
    XCTAssertEqual(annotation.endLine, 4)
    XCTAssertEqual(annotation.colTo, 5)
    XCTAssertEqual(annotation.occurrence, 1)
  }

  func testAnnotationsKeepPressOrderAndEncodeTheContractKeys() throws {
    let source = "Alpha beta gamma.\n"
    var marks = ReviewMarks()
    marks.add(range(of: "gamma", in: source), type: "note", label: "Note...", note: "why?")
    marks.add(range(of: "Alpha", in: source), type: "delete", label: "Delete")
    let annotations = marks.annotations(in: Array(source.utf8))
    XCTAssertEqual(annotations.map(\.seq), [1, 2])
    let json = try XCTUnwrap(
      JSONSerialization.jsonObject(with: JSONEncoder().encode(annotations[1])) as? [String: Any])
    XCTAssertEqual(
      Set(json.keys),
      ["type", "label", "text", "note", "context", "line", "col_from", "end_line", "col_to", "occurrence", "seq"])
    XCTAssertTrue(json["note"] is NSNull, "note is written as null, not left out")
  }

  func testAMarkWhoseTextIsDeletedIsDropped() {
    let source = "Keep this. Drop this. Keep that.\n"
    var marks = ReviewMarks()
    marks.add(range(of: "Drop this.", in: source), type: "delete", label: "Delete")
    let edited = "Keep this.  Keep that.\n"
    marks.remap(from: Array(source.utf8), to: Array(edited.utf8))
    XCTAssertTrue(marks.isEmpty)
  }

  func testAMarkAfterAnInsertionShifts() throws {
    let source = "One two three.\n"
    var marks = ReviewMarks()
    marks.add(range(of: "three", in: source), type: "expand", label: "Add detail")
    let edited = "Zero, one two three.\n"
    marks.remap(from: Array(source.utf8), to: Array(edited.utf8))
    XCTAssertEqual(slice(try XCTUnwrap(marks.marks.first), edited), "three")
  }

  func testAMarkBeforeAChangeStays() throws {
    let source = "One two three.\n"
    var marks = ReviewMarks()
    marks.add(range(of: "One", in: source), type: "expand", label: "Add detail")
    let edited = "One two three and four.\n"
    marks.remap(from: Array(source.utf8), to: Array(edited.utf8))
    XCTAssertEqual(try XCTUnwrap(marks.marks.first).range, 0..<3)
  }

  func testAMarkPartlyInsideAReplacedSpanClamps() throws {
    let source = "The quick brown fox jumps.\n"
    var marks = ReviewMarks()
    marks.add(range(of: "quick brown", in: source), type: "shorten", label: "Shorten")
    marks.add(range(of: "fox jumps", in: source), type: "overstated", label: "Overstated")
    // "brown fox" becomes "red cat": the first mark keeps its start, the second keeps its end.
    let edited = "The quick red cat jumps.\n"
    marks.remap(from: Array(source.utf8), to: Array(edited.utf8))
    XCTAssertEqual(marks.marks.map { slice($0, edited) }, ["quick ", " jumps"])
  }

  func testAMarkCoveringAReplacedSpanTakesTheNewText() throws {
    let source = "The quick brown fox.\n"
    var marks = ReviewMarks()
    marks.add(range(of: "quick brown fox", in: source), type: "shorten", label: "Shorten")
    let edited = "The quick red fox.\n"
    marks.remap(from: Array(source.utf8), to: Array(edited.utf8))
    XCTAssertEqual(slice(try XCTUnwrap(marks.marks.first), edited), "quick red fox")
  }

  func testTypingRightAtAMarksStartStaysOutsideIt() throws {
    let source = "Say hello.\n"
    var marks = ReviewMarks()
    marks.add(range(of: "hello", in: source), type: "cringe", label: "Cringe")
    let edited = "Say Xhello.\n"
    marks.remap(from: Array(source.utf8), to: Array(edited.utf8))
    XCTAssertEqual(slice(try XCTUnwrap(marks.marks.first), edited), "hello")
  }

  func testAnEmptyRangeAddsNoMark() {
    var marks = ReviewMarks()
    XCTAssertNil(marks.add(3..<3, type: "delete", label: "Delete"))
    XCTAssertTrue(marks.isEmpty)
  }

  func testSameRangeAndTypeReplaces() {
    var marks = ReviewMarks()
    let first = marks.add(0..<4, type: "source", label: "Source?")
    let again = marks.add(0..<4, type: "source", label: "Source?", note: "newer")
    XCTAssertEqual(marks.count, 1)
    XCTAssertEqual(again?.seq, first?.seq, "the replacement keeps the old seq")
    XCTAssertEqual(marks.marks.first?.note, "newer")
    marks.add(0..<4, type: "cringe", label: "Cringe")
    XCTAssertEqual(marks.count, 2)
    XCTAssertEqual(marks.marks.last?.seq, (first?.seq ?? 0) + 1, "a new mark still gets the next seq")
  }

  // MARK: Anchoring across changes from disk

  /// Marks one needle each, applies a change from disk, and returns what each surviving mark covers plus the count
  /// dropped.
  private func agentChange(
    _ source: String, marking needles: [String], to edited: String, occurrence: Int = 0
  ) -> (texts: [String], orphaned: Int, marks: ReviewMarks) {
    var marks = ReviewMarks()
    for needle in needles {
      marks.add(range(of: needle, in: source, occurrence: occurrence), type: "awkward", label: "Awkward")
    }
    let orphaned = marks.remap(from: Array(source.utf8), to: Array(edited.utf8), followEdits: false)
    return (marks.marks.map { slice($0, edited) }, orphaned, marks)
  }

  static let draft = """
    # Plan

    The first paragraph sets the scene.

    The middle paragraph has the marked phrase in it.

    Another paragraph follows with more words.

    The last paragraph closes it out.

    """

  func testAnEditAboveAMarkShiftsIt() {
    let edited = Self.draft.replacingOccurrences(of: "sets the scene", with: "sets out the whole scene at length")
    let result = agentChange(Self.draft, marking: ["marked phrase"], to: edited)
    XCTAssertEqual(result.texts, ["marked phrase"])
    XCTAssertEqual(result.orphaned, 0)
  }

  func testAnEditBelowAMarkLeavesItInPlace() {
    let edited = Self.draft.replacingOccurrences(of: "closes it out", with: "ends")
    let result = agentChange(Self.draft, marking: ["marked phrase"], to: edited)
    XCTAssertEqual(result.texts, ["marked phrase"])
    XCTAssertEqual(result.marks.marks.first?.range, range(of: "marked phrase", in: Self.draft))
  }

  func testEditsAtBothEndsKeepEveryMarkInTheMiddle() {
    // One prefix and suffix would make the whole middle one changed span and clamp or drop all three marks.
    let edited = Self.draft
      .replacingOccurrences(of: "# Plan", with: "# The revised plan")
      .replacingOccurrences(of: "closes it out", with: "wraps everything up neatly")
    let result = agentChange(Self.draft, marking: ["first paragraph", "marked phrase", "more words"], to: edited)
    XCTAssertEqual(result.texts, ["first paragraph", "marked phrase", "more words"])
    XCTAssertEqual(result.orphaned, 0)
  }

  func testLinesAddedAndRemovedAroundMarksMoveThem() {
    let edited = Self.draft
      .replacingOccurrences(of: "The first paragraph sets the scene.\n\n", with: "")
      .replacingOccurrences(of: "Another paragraph", with: "New line one.\nNew line two.\n\nAnother paragraph")
    let result = agentChange(Self.draft, marking: ["marked phrase", "more words", "closes"], to: edited)
    XCTAssertEqual(result.texts, ["marked phrase", "more words", "closes"])
  }

  func testAnEditElsewhereOnTheMarksLineKeepsIt() {
    let edited = Self.draft.replacingOccurrences(of: "The middle paragraph has", with: "This paragraph now has")
    let result = agentChange(Self.draft, marking: ["marked phrase"], to: edited)
    XCTAssertEqual(result.texts, ["marked phrase"])
  }

  func testEditsOnBothSidesOfAMarkOnOneLineFindItAgain() {
    // The changed bytes on the line span the mark, so placing it by them clamps; the quote finds it.
    let edited = Self.draft.replacingOccurrences(
      of: "The middle paragraph has the marked phrase in it.", with: "A middle line keeps the marked phrase, see.")
    let result = agentChange(Self.draft, marking: ["marked phrase"], to: edited)
    XCTAssertEqual(result.texts, ["marked phrase"])
    XCTAssertEqual(result.orphaned, 0)
  }

  func testAMarkWhoseTextChangedOnDiskIsDroppedAndCounted() {
    let edited = Self.draft.replacingOccurrences(of: "marked phrase", with: "chosen words")
    let result = agentChange(Self.draft, marking: ["marked phrase", "more words"], to: edited)
    XCTAssertEqual(result.texts, ["more words"], "never moved onto the new words")
    XCTAssertEqual(result.orphaned, 1)
  }

  func testAMarkWhoseTextWasDeletedOnDiskIsDroppedAndCounted() {
    let edited = Self.draft.replacingOccurrences(of: "The middle paragraph has the marked phrase in it.\n\n", with: "")
    let result = agentChange(Self.draft, marking: ["marked phrase"], to: edited)
    XCTAssertTrue(result.texts.isEmpty)
    XCTAssertEqual(result.orphaned, 1)
  }

  func testAMarkRewrittenIntoTwoCopiesWithNoContextIsDropped() {
    let source = "Intro.\nWe ship it fast.\nOutro.\n"
    let edited = "Intro.\nOne: ship it. Two: ship it.\nOutro.\n"
    let result = agentChange(source, marking: ["ship it"], to: edited)
    XCTAssertTrue(result.texts.isEmpty, "two copies and nothing to choose between them")
    XCTAssertEqual(result.orphaned, 1)
  }

  func testARepeatedQuoteIsToldApartByItsContext() throws {
    // "ship it" is on two lines; the second line's mark loses its line's start but keeps the text after it.
    let source = "Header line.\nWe ship it every week, on Fridays.\nThen we ship it again after review, on Mondays.\n"
    let edited = "Header line.\nWe ship it every week, on Fridays.\nLater ship it again after review, on Mondays.\n"
    let result = agentChange(source, marking: ["ship it"], to: edited, occurrence: 1)
    XCTAssertEqual(result.orphaned, 0)
    let mark = try XCTUnwrap(result.marks.marks.first)
    XCTAssertEqual(mark.range, range(of: "ship it", in: edited, occurrence: 1), "the copy whose context still fits")
  }

  func testTheNearestCopyWinsWhenTheContextMatchesTwice() throws {
    let block = "A repeated sentence with the same words.\n"
    let source = "Top.\n" + block + "Middle.\n" + block + "End.\n"
    // The mark is on the second copy, its line moved down by an inserted line and the lines around it rewritten.
    let edited = "Top changed.\n" + block + "Middle changed.\nInserted.\n" + block + "End changed.\n"
    let result = agentChange(source, marking: ["same words"], to: edited, occurrence: 1)
    let mark = try XCTUnwrap(result.marks.marks.first)
    XCTAssertEqual(mark.range, range(of: "same words", in: edited, occurrence: 1))
  }

  func testMultiByteTextAroundMarksSurvivesEditsAtBothEnds() throws {
    let source = "# Café — notes 🎉\n\nNaïve “quotes” and 日本語 text here.\n\nThe end — fin.\n"
    let edited = "# Café — revised notes 🎉🎉\n\nNaïve “quotes” and 日本語 text here.\n\nThe very end — fin!\n"
    let result = agentChange(source, marking: ["“quotes”", "日本語"], to: edited)
    XCTAssertEqual(result.texts, ["“quotes”", "日本語"])
    let annotation = try XCTUnwrap(result.marks.annotations(in: Array(edited.utf8)).last)
    XCTAssertEqual(annotation.line, 3)
    XCTAssertEqual(annotation.colFrom, 19, "UTF-16 columns, not bytes")
  }

  func testAMultiByteMarkIsFoundAgainAfterEditsAroundIt() {
    let source = "Intro.\nSome 😀 emoji — and “this bit” in the middle.\nOutro.\n"
    let edited = "Intro.\nMore 😀😀 emoji — and “this bit” right there.\nOutro.\n"
    let result = agentChange(source, marking: ["— and “this bit”"], to: edited)
    XCTAssertEqual(result.texts, ["— and “this bit”"])
  }

  func testAQuotesContextIsCutOnWholeCharacters() throws {
    let source = String(repeating: "é", count: 40) + "mark" + String(repeating: "ü", count: 40)
    let quote = TextQuote(range: range(of: "mark", in: source), in: Array(source.utf8))
    XCTAssertEqual(String(bytes: quote.exact, encoding: .utf8), "mark")
    XCTAssertEqual(String(bytes: quote.prefix, encoding: .utf8), String(repeating: "é", count: 16))
    XCTAssertEqual(String(bytes: quote.suffix, encoding: .utf8), String(repeating: "ü", count: 16))
  }

  func testAChangeFromDiskToPartOfAMarkKeepsTheRestOfIt() {
    let source = "Intro.\nWe saw teh quick fox run.\nOutro.\n"
    let edited = "Intro.\nWe saw the quick fox run.\nOutro.\n"
    let result = agentChange(source, marking: ["teh quick fox"], to: edited)
    XCTAssertEqual(result.texts, ["the quick fox"])
    XCTAssertEqual(result.orphaned, 0)
  }

  func testAPartlyChangedMarkWhoseOldTextRepeatsElsewhereIsStillDropped() {
    let source = "Intro.\nWe ship it fast.\nOutro: ship it. Ship it.\n"
    let edited = "Intro.\nWe sheep it fast.\nOutro: ship it. ship it.\n"
    let result = agentChange(source, marking: ["ship it"], to: edited)
    XCTAssertTrue(result.texts.isEmpty, "the quote is elsewhere twice, so it is not clamped onto the edit")
    XCTAssertEqual(result.orphaned, 1)
  }

  func testAClampedEndInsideAChangedCharacterIsPulledToAWholeCharacter() throws {
    // é and è share their first byte, so the changed bytes start inside the character.
    let source = "Intro.\nLe caféa noir.\n"
    let edited = "Intro.\nLe cafèb noir.\n"
    for followEdits in [true, false] {
      var marks = ReviewMarks()
      marks.add(range(of: "Le café", in: source), type: "awkward", label: "Awkward")
      marks.remap(from: Array(source.utf8), to: Array(edited.utf8), followEdits: followEdits)
      let mark = try XCTUnwrap(marks.marks.first)
      XCTAssertEqual(slice(mark, edited), "Le caf")
      XCTAssertEqual(marks.saved(in: Array(edited.utf8)).first?.quote, "Le caf", "the quote is still saved")
    }
  }

  func testALargeRewriteSkipsTheLineDiffAndStillFindsMarksByQuote() {
    let count = 6_000
    let source = (0..<count).map { "Row \($0): the old words on this line.\n" }.joined()
    let edited = (0..<count).map { "Row \($0): some new words on this line!\n" }.joined()
    XCTAssertGreaterThan(count * count, LineHunk.maxDiffProduct)
    let started = Date()
    let result = agentChange(source, marking: ["Row 3000:", "Row 5999:"], to: edited)
    XCTAssertLessThan(Date().timeIntervalSince(started), 1, "one hunk, not a quadratic line diff")
    XCTAssertEqual(result.texts, ["Row 3000:", "Row 5999:"])
    XCTAssertEqual(result.orphaned, 0)
    XCTAssertEqual(LineHunk.between(Array(source.utf8), Array(edited.utf8)).count, 1)
  }

  func testTheReviewersOwnEditInsideAMarkStillCarriesIt() {
    let source = "Intro.\nThe quick brown fox.\nOutro.\n"
    var marks = ReviewMarks()
    marks.add(range(of: "quick brown fox", in: source), type: "shorten", label: "Shorten")
    let edited = "Intro.\nThe quick red fox.\nOutro.\n"
    XCTAssertEqual(marks.remap(from: Array(source.utf8), to: Array(edited.utf8)), 0)
    XCTAssertEqual(marks.marks.map { slice($0, edited) }, ["quick red fox"])
  }

  // MARK: Line hunks

  func testLineHunksFindEachChangedRun() {
    let old = Array("a\nb\nc\nd\ne\n".utf8)
    let new = Array("A\nb\nc\nx\nd\nE\n".utf8)
    XCTAssertEqual(
      LineHunk.between(old, new),
      [LineHunk(old: 0..<2, new: 0..<2), LineHunk(old: 6..<6, new: 6..<8), LineHunk(old: 8..<10, new: 10..<12)])
    XCTAssertEqual(LineHunk.between(old, old), [])
  }

  func testLineHunksHandleALastLineWithoutANewline() {
    let old = Array("one\ntwo".utf8)
    let new = Array("one\ntwo three".utf8)
    XCTAssertEqual(LineHunk.between(old, new), [LineHunk(old: 4..<7, new: 4..<13)])
  }

  // MARK: Saving and restoring

  func testSavedMarksCarryTheirQuoteAndContext() throws {
    let source = "Alpha beta gamma delta.\n"
    var marks = ReviewMarks()
    marks.add(range(of: "gamma", in: source), type: "note", label: "Note...", note: "why?")
    let saved = try XCTUnwrap(marks.saved(in: Array(source.utf8)).first)
    XCTAssertEqual(saved.quote, "gamma")
    XCTAssertEqual(saved.prefix, "Alpha beta ")
    XCTAssertEqual(saved.suffix, " delta.\n")
    XCTAssertEqual(saved.note, "why?")
  }

  func testRestoredMarksFollowAnAgentsEditsAtBothEnds() {
    let source = Self.draft
    var marks = ReviewMarks()
    marks.add(range(of: "marked phrase", in: source), type: "awkward", label: "Awkward")
    marks.add(range(of: "more words", in: source), type: "delete", label: "Delete")
    let saved = marks.saved(in: Array(source.utf8))
    let edited = source.replacingOccurrences(of: "# Plan", with: "# Plan, take two")
      .replacingOccurrences(of: "closes it out", with: "is gone")
    let restored = ReviewMarks.restore(saved, snapshot: Array(source.utf8), onto: Array(edited.utf8))
    XCTAssertEqual(restored.marks.marks.map { slice($0, edited) }, ["marked phrase", "more words"])
    XCTAssertEqual(restored.marks.marks.map(\.seq), [1, 2])
    XCTAssertEqual(restored.orphaned, 0)
  }

  func testMarksSavedBeforeQuotesWereKeptStillRestore() {
    // An old file: ranges only. They still move with the text, by the snapshot the file carries.
    let source = Self.draft
    let marked = range(of: "marked phrase", in: source)
    let saved = [
      SavedMark(start: marked.lowerBound, end: marked.upperBound, type: "awkward", label: "Awkward", note: nil, seq: 4)
    ]
    let edited = "Added at the top.\n\n" + source
    let restored = ReviewMarks.restore(saved, snapshot: Array(source.utf8), onto: Array(edited.utf8))
    XCTAssertEqual(restored.marks.marks.map { slice($0, edited) }, ["marked phrase"])
    XCTAssertEqual(restored.marks.marks.first?.seq, 4)
    XCTAssertEqual(restored.orphaned, 0)
    let unchanged = ReviewMarks.restore(saved, snapshot: Array(source.utf8), onto: Array(source.utf8))
    XCTAssertEqual(unchanged.marks.marks.first?.range, marked)
  }

  func testAnOldMarkOutsideItsSnapshotIsDroppedAsBefore() {
    let saved = [SavedMark(start: 40, end: 90, type: "delete", label: "Delete", note: nil, seq: 1)]
    let restored = ReviewMarks.restore(saved, snapshot: Array("Short.\n".utf8), onto: Array("Short.\n".utf8))
    XCTAssertTrue(restored.marks.isEmpty)
    XCTAssertEqual(restored.orphaned, 0)
  }

  func testASavedQuoteThatNoLongerFitsItsRangeIsLookedForInTheSnapshot() {
    let source = "One line.\nThe marked phrase here.\n"
    // The range is off by a few bytes; the quote and context still say where the mark is.
    let saved = [
      SavedMark(
        start: 2, end: 15, type: "awkward", label: "Awkward", note: nil, seq: 1, quote: "marked phrase",
        prefix: "One line.\nThe ", suffix: " here.\n")
    ]
    let restored = ReviewMarks.restore(saved, snapshot: Array(source.utf8), onto: Array(source.utf8))
    XCTAssertEqual(restored.marks.marks.map { slice($0, source) }, ["marked phrase"])
    let lost = [SavedMark(start: 2, end: 15, type: "awkward", label: "Awkward", note: nil, seq: 1, quote: "not in it")]
    XCTAssertEqual(ReviewMarks.restore(lost, snapshot: Array(source.utf8), onto: Array(source.utf8)).orphaned, 1)
  }

  func testRestoringCountsMarksWhoseTextTheAgentRewrote() {
    let source = Self.draft
    var marks = ReviewMarks()
    marks.add(range(of: "marked phrase", in: source), type: "awkward", label: "Awkward")
    marks.add(range(of: "scene", in: source), type: "delete", label: "Delete")
    let edited = source.replacingOccurrences(of: "marked phrase", with: "new wording")
    let restored = ReviewMarks.restore(
      marks.saved(in: Array(source.utf8)), snapshot: Array(source.utf8), onto: Array(edited.utf8))
    XCTAssertEqual(restored.marks.marks.map { slice($0, edited) }, ["scene"])
    XCTAssertEqual(restored.orphaned, 1)
  }

  // MARK: Structural edits

  private func structural(_ source: String, caret: Int, _ command: OutlineCommand) throws -> OutlineEdit {
    let session = EditSession(source: source, caret: caret)
    guard case .applied(let edit) = session.outlineEdit(command) else {
      XCTFail("\(command) does not apply to \(source.debugDescription)")
      throw CocoaError(.featureUnsupported)
    }
    return edit
  }

  private func apply(_ edit: OutlineEdit, to source: String) -> String {
    var bytes = Array(source.utf8)
    bytes.replaceSubrange(edit.range, with: edit.replacement)
    return String(decoding: bytes, as: UTF8.self)
  }

  func testMarksFollowASwapOfTwoItems() throws {
    let source = "- alpha\n- beta\n"
    var marks = ReviewMarks()
    marks.add(range(of: "alpha", in: source), type: "cringe", label: "Cringe")
    marks.add(range(of: "beta", in: source), type: "delete", label: "Delete")
    let edit = try structural(source, caret: 14, .moveUp)
    XCTAssertEqual(marks.follow(edit), 0)
    let moved = apply(edit, to: source)
    XCTAssertEqual(moved, "- beta\n- alpha\n")
    XCTAssertEqual(marks.marks.map(\.range), [9..<14, 2..<6])
    XCTAssertEqual(marks.marks.map { slice($0, moved) }, ["alpha", "beta"])
  }

  func testAMarkAcrossTwoLinesOfAnIndentedItemKeepsBothEnds() throws {
    let source = "- a\n- one\n  two\n"
    var marks = ReviewMarks()
    marks.add(range(of: "one\n  two", in: source), type: "cringe", label: "Cringe")
    let edit = try structural(source, caret: 9, .indent)
    XCTAssertEqual(marks.follow(edit), 0)
    let moved = apply(edit, to: source)
    XCTAssertEqual(moved, "- a\n  - one\n    two\n")
    XCTAssertEqual(marks.marks.map { slice($0, moved) }, ["one\n    two"])
  }

  func testAMarkSpanningBothSwappedItemsIsDroppedAndCounted() throws {
    let source = "- alpha\n- beta\n"
    var marks = ReviewMarks()
    marks.add(range(of: "alpha\n- beta", in: source), type: "cringe", label: "Cringe")
    let edit = try structural(source, caret: 14, .moveUp)
    XCTAssertEqual(marks.follow(edit), 1)
    XCTAssertTrue(marks.isEmpty)
  }

  func testAMarkThatLosesOnlyAMarkerOrIndentationKeepsTheRestSilently() throws {
    let numbered = "1. a\n2. b\n"
    var marks = ReviewMarks()
    marks.add(range(of: "2. b", in: numbered), type: "cringe", label: "Cringe")
    let renumbered = try structural(numbered, caret: 9, .moveUp)
    XCTAssertEqual(marks.follow(renumbered), 0)
    XCTAssertEqual(apply(renumbered, to: numbered), "1. b\n2. a\n")
    XCTAssertEqual(marks.marks.map { slice($0, "1. b\n2. a\n") }, [" b"])

    let nested = "- a\n  - b\n"
    var indented = ReviewMarks()
    indented.add(range(of: "  - b", in: nested), type: "cringe", label: "Cringe")
    let outdent = try structural(nested, caret: 9, .outdent)
    XCTAssertEqual(indented.follow(outdent), 0)
    XCTAssertEqual(indented.marks.map { slice($0, "- a\n- b\n") }, ["- b"])
  }

  func testAMarkThatLosesTextIsDroppedAndCounted() throws {
    // No structural edit rewrites text; an edit built by hand that does shows the rule.
    let source = Array("abcd\n".utf8)
    let edit = try XCTUnwrap(OutlineEdit(source: source, range: 1..<3, pieces: [.insert(Array("X".utf8))]))
    var marks = ReviewMarks()
    marks.add(0..<3, type: "cringe", label: "Cringe")
    marks.add(3..<4, type: "delete", label: "Delete")
    XCTAssertEqual(marks.follow(edit), 1)
    XCTAssertEqual(marks.marks.map(\.range), [2..<3])
  }

  func testAMarkThatWouldTakeInOtherTextIsDroppedAndCounted() throws {
    // "b" and the line ending after it: a swap puts "- a" between the two.
    let source = "- a\n- b\n"
    var marks = ReviewMarks()
    marks.add(6..<8, type: "cringe", label: "Cringe")
    XCTAssertEqual(marks.follow(try structural(source, caret: 7, .moveUp)), 1)
    XCTAssertTrue(marks.isEmpty)
  }

  func testMarksGoBackThroughTheReverseOfASwap() throws {
    let source = "- alpha\n- beta\n"
    var marks = ReviewMarks()
    marks.add(range(of: "beta", in: source), type: "cringe", label: "Cringe")
    let edit = try structural(source, caret: 14, .moveUp)
    let moved = apply(edit, to: source)
    XCTAssertEqual(marks.follow(edit), 0)
    let back = edit.reversed(restoring: Array(source.utf8))
    XCTAssertEqual(apply(back, to: moved), source)
    XCTAssertEqual(marks.follow(back), 0)
    XCTAssertEqual(marks.marks.map { slice($0, source) }, ["beta"])
  }
}
