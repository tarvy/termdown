import CoreGraphics
import Foundation
import TermDownCore
import TermDownInteraction
import TermDownRender
import XCTest

@testable import TermDownPDF

@MainActor
final class PDFSessionTests: XCTestCase {
  static let pages = [
    ["The quick brown fox jumps.", "Over the lazy dog today.", "Lorem ipsum dolor sit."],
    ["Second page starts here.", "The fox returns at noon."],
    ["Third page, last of all.", "Lorem ipsum again."],
  ]
  var folder: TemporaryFolder!
  var file: URL!
  var copies: [String] = []

  override func setUp() async throws {
    folder = try TemporaryFolder()
    file = folder.file("doc.pdf")
    PDFFixture.write(Self.pages, to: file)
  }

  /// A session `width` pixels wide; 320 keeps the foot of page 1 and the head of page 2 on screen together.
  func makeSession(returnTo: URL? = nil, width: CGFloat = 640) throws -> PDFSession {
    try XCTUnwrap(
      PDFSession(
        url: file, geometry: ViewGeometry(width: width, contentHeight: 600, rowHeight: 20), backingScale: 2,
        palette: .fallback(dark: true),
        environment: InteractionEnvironment(openURL: { _ in true }, copyOnSelect: { false }), returnTo: returnTo))
  }

  func key(_ character: Character, _ session: PDFSession) -> [InteractionEffect] {
    session.handle(.key(.char(character)), at: 1)
  }

  /// A pane point over `x` points into `line` of `page`.
  func pane(_ session: PDFSession, page: Int, line: Int, x: CGFloat) -> (Int, Int) {
    let view = session.layout.viewPoint(page: page, PDFFixture.point(line: line, x: x))
    return (Int(view.x.rounded()), Int((view.y - session.offset).rounded()))
  }

  func mouse(_ kind: MouseEvent.Kind, _ point: (Int, Int), _ session: PDFSession, at now: UInt64 = 1)
    -> [InteractionEffect]
  {
    session.handle(.mouse(MouseEvent(kind: kind, x: point.0, y: point.1, button: 0)), at: now)
  }

  func connect(_ session: PDFSession) {
    _ = session.setReviewAgent(ReviewAgentStatus(connected: 1, title: "claude", chosen: true), at: 0)
  }

  func range(of needle: String, page: Int, in session: PDFSession) throws -> Range<Int> {
    let found = (session.text(of: page) as NSString).range(of: needle)
    XCTAssertNotEqual(found.location, NSNotFound, needle)
    return found.location..<(found.location + found.length)
  }

  // MARK: Opening and scrolling

  func remoteSession() throws -> PDFSession {
    let session = try makeSession()
    session.remote = RemoteOrigin(host: "build-host", path: "/home/sample/papers/spec.pdf")
    connect(session)
    return session
  }

  func testARemotePDFNamesTheRemoteFile() throws {
    let session = try remoteSession()
    XCTAssertEqual(session.status.fileName, "spec.pdf")
    XCTAssertEqual(session.status.folder, "build-host:/h/s/papers", "abbreviated as in a remote Markdown preview")
    let effects = key("p", session)
    XCTAssertTrue(
      effects.contains {
        if case .writeClipboard(let text, _) = $0 { text == "/home/sample/papers/spec.pdf" } else { false }
      })
    XCTAssertEqual(session.status.message?.text, "Copied build-host:/home/sample/papers/spec.pdf")
  }

  func testARemotePDFGatesReviewAndAgentKeys() throws {
    let host = "build-host"
    let review = ViewerInteraction.remoteReviewMessage(host)
    let cases: [(Key, String)] = [
      (.char("m"), review), (.char("M"), review), (.char("s"), review), (.char("2"), review),
      (.char("e"), ViewerInteraction.remoteEditMessage(host)), (.char("i"), ViewerInteraction.remoteEditMessage(host)),
      (.char("a"), ViewerInteraction.remoteAgentMessage(host)),
      (.char("A"), ViewerInteraction.remoteAgentMessage(host)),
      (.command("l"), ViewerInteraction.remoteAgentMessage(host)),
      (.char("D"), ViewerInteraction.remoteChangesMessage(host)),
    ]
    for (pressed, message) in cases {
      let session = try remoteSession()
      let effects = session.handle(.key(pressed), at: 1)
      XCTAssertFalse(session.reviewIsOn, "\(pressed)")
      XCTAssertFalse(effects.contains { if case .openAgentPicker = $0 { true } else { false } }, "\(pressed)")
      XCTAssertEqual(session.status.message?.text, message, "\(pressed)")
    }
    let session = try remoteSession()
    _ = session.startReview(at: 1)
    XCTAssertFalse(session.reviewIsOn)
    _ = session.requestReview(at: 1)
    XCTAssertFalse(session.reviewIsOn)
    XCTAssertEqual(session.status.message?.text, review)
  }

  func testClearingANoticeLeavesALaterMessage() throws {
    let session = try remoteSession()
    _ = session.show("spec.pdf was deleted on build-host; showing the last copy", kind: .info, at: 1)
    _ = key("p", session)
    XCTAssertTrue(session.clearMessage("spec.pdf was deleted on build-host; showing the last copy").isEmpty)
    XCTAssertEqual(session.status.message?.text, "Copied build-host:/home/sample/papers/spec.pdf")
    XCTAssertEqual(session.clearMessage("Copied build-host:/home/sample/papers/spec.pdf"), [.redrawStatusBar])
    XCTAssertNil(session.status.message)
  }

  func testALocalPDFStillReviews() throws {
    let session = try makeSession()
    connect(session)
    _ = key("m", session)
    XCTAssertTrue(session.reviewIsOn)
    XCTAssertEqual(session.status.fileName, "doc.pdf")
  }

  func testOpensWithEveryPageLaidOut() throws {
    let session = try makeSession()
    XCTAssertEqual(session.pageCount, 3)
    XCTAssertEqual(session.layout.frames.count, 3)
    XCTAssertEqual(session.pageHeight, session.layout.height)
    XCTAssertTrue(session.text(of: 1).contains("The fox returns at noon."))
    XCTAssertEqual(session.status.editor, "Page 1/3")
    XCTAssertEqual(session.status.fileName, "doc.pdf")
  }

  func testAFileThatIsNotAPDFDoesNotOpen() throws {
    let bogus = folder.file("bogus.pdf")
    try Data("not a pdf".utf8).write(to: bogus)
    XCTAssertNil(
      PDFSession(
        url: bogus, geometry: ViewGeometry(width: 640, contentHeight: 600, rowHeight: 20), backingScale: 2,
        palette: .fallback(dark: true),
        environment: InteractionEnvironment(openURL: { _ in true })))
  }

  func testScrollKeysMoveByRowsPagesAndEnds() throws {
    let session = try makeSession()
    XCTAssertEqual(key("j", session), [.scroll(to: 60)])
    XCTAssertEqual(session.offset, 60)
    _ = key("k", session)
    XCTAssertEqual(session.offset, 0)
    _ = key("G", session)
    XCTAssertEqual(session.offset, session.maximumOffset)
    XCTAssertGreaterThan(session.offset, 0)
    XCTAssertEqual(session.status.editor, "Page 3/3")
    _ = key("g", session)
    XCTAssertEqual(session.offset, 0)
    _ = key("]", session)
    XCTAssertEqual(session.currentPage, 1)
    _ = session.handle(.key(.pageDown), at: 1)
    XCTAssertGreaterThan(session.offset, session.layout.frames[1].minY)
  }

  func testTheWheelScrollsByARow() throws {
    let session = try makeSession()
    let effects = session.handle(.mouse(MouseEvent(kind: .wheelDown, x: 10, y: 10)), at: 1)
    XCTAssertEqual(effects.first, .scroll(to: 20))
  }

  func testResizeKeepsThePlaceOnTheSamePage() throws {
    let session = try makeSession()
    _ = key("]", session)
    let page = session.currentPage
    let effects = session.resize(ViewGeometry(width: 320, contentHeight: 600, rowHeight: 20), backingScale: 2)
    XCTAssertTrue(effects.contains(.layoutChanged))
    XCTAssertEqual(session.layout.width, 320)
    XCTAssertEqual(session.currentPage, page)
  }

  // MARK: Selection

  func testDraggingSelectsTextAcrossLines() throws {
    let session = try makeSession()
    _ = mouse(.press, pane(session, page: 0, line: 0, x: 1), session)
    _ = mouse(.motion, pane(session, page: 0, line: 1, x: 40), session, at: 2)
    _ = mouse(.release, pane(session, page: 0, line: 1, x: 40), session, at: 3)
    let text = session.plainText(session.selection)
    XCTAssertTrue(text.hasPrefix("The quick brown fox jumps."), text)
    XCTAssertTrue(text.contains("Over"), text)
    XCTAssertEqual(session.selection.map(\.page), [0])
  }

  func testDraggingAcrossPagesSelectsARunOnEach() throws {
    let session = try makeSession(width: 320)
    _ = mouse(.press, pane(session, page: 0, line: 2, x: 1), session)
    _ = mouse(.motion, pane(session, page: 1, line: 0, x: 60), session, at: 2)
    XCTAssertEqual(session.selection.map(\.page), [0, 1])
    let text = session.plainText(session.selection)
    XCTAssertTrue(text.contains("Lorem ipsum dolor sit."), text)
    XCTAssertTrue(text.contains("Second"), text)
  }

  func testDoubleClickSelectsAWordAndCopyCopiesIt() throws {
    let session = try makeSession()
    let point = pane(session, page: 0, line: 0, x: 80)
    _ = mouse(.press, point, session, at: 1)
    _ = mouse(.release, point, session, at: 2)
    _ = mouse(.press, point, session, at: 3)
    _ = mouse(.release, point, session, at: 4)
    XCTAssertEqual(session.plainText(session.selection), "brown")
    XCTAssertEqual(session.handle(.key(.command("c")), at: 5).first, .writeClipboard("brown", markdown: false))
    _ = session.handle(.key(.escape), at: 6)
    XCTAssertTrue(session.selection.isEmpty)
  }

  func testASelectionIsHighlightedOverItsPage() throws {
    let session = try makeSession()
    let effects = session.select(page: 0, range: try range(of: "quick", page: 0, in: session))
    XCTAssertFalse(effects.isEmpty, "the selected lines are redrawn")
    let highlights = session.highlights(on: [0])
    XCTAssertEqual(highlights.count, 1)
    XCTAssertEqual(highlights[0].kind, .selection)
    let rect = try XCTUnwrap(highlights[0].rects.first)
    XCTAssertTrue(session.layout.frames[0].contains(CGPoint(x: rect.midX, y: rect.midY)))
    XCTAssertTrue(session.highlights(on: [1]).isEmpty)
  }

  // MARK: Find

  func testFindHighlightsEveryMatchAndSteps() throws {
    let session = try makeSession()
    _ = key("/", session)
    for character in "lorem" { _ = key(character, session) }
    XCTAssertEqual(session.matches.map(\.page), [0, 2])
    XCTAssertEqual(session.currentMatch, 0)
    XCTAssertEqual(session.status.message?.text, "1/2")
    _ = session.handle(.key(.enter), at: 1)
    XCTAssertNil(session.findField)
    _ = key("n", session)
    XCTAssertEqual(session.currentMatch, 1)
    XCTAssertGreaterThan(session.offset, 0, "the match on page 3 is scrolled into view")
    XCTAssertTrue(session.highlights(on: [2]).contains { $0.kind == .currentMatch })
    _ = session.handle(.key(.escape), at: 1)
    XCTAssertTrue(session.matches.isEmpty)
  }

  func testFindIsCaseSensitiveWithACapital() throws {
    let session = try makeSession()
    _ = key("/", session)
    for character in "The" { _ = key(character, session) }
    XCTAssertEqual(session.matches.count, 2)
    _ = session.handle(.key(.backspace), at: 1)
    _ = session.handle(.key(.backspace), at: 1)
    _ = session.handle(.key(.backspace), at: 1)
    for character in "the" { _ = key(character, session) }
    XCTAssertEqual(session.matches.count, 3)
  }

  // MARK: Review

  func testReviewNeedsAnAgent() throws {
    let session = try makeSession()
    _ = key("m", session)
    XCTAssertFalse(session.reviewIsOn)
    XCTAssertEqual(session.status.message?.text, ViewerInteraction.noAgentMessage)
  }

  func testMarkingTheSelectionKeepsItsQuoteAndContext() throws {
    let session = try makeSession()
    connect(session)
    XCTAssertEqual(key("m", session).first, .reviewLaunched)
    XCTAssertTrue(session.reviewIsOn)
    XCTAssertNotNil(session.status.review)
    _ = session.select(page: 1, range: try range(of: "returns", page: 1, in: session))
    _ = key("1", session)
    XCTAssertEqual(session.marks.count, 1)
    let mark = try XCTUnwrap(session.marks.marks.first)
    XCTAssertEqual(mark.page, 1)
    XCTAssertEqual(mark.quote, "returns")
    XCTAssertEqual(mark.type, "delete")
    XCTAssertTrue(mark.prefix.hasSuffix("The fox "))
    XCTAssertTrue(mark.suffix.hasPrefix(" at noon."))
    XCTAssertTrue(session.selection.isEmpty, "the selection is spent")
    XCTAssertTrue(session.highlights(on: [1]).contains { if case .mark = $0.kind { true } else { false } })
    let annotation = try XCTUnwrap(session.passAnnotations(draft: "/docs/doc.pdf").first)
    XCTAssertEqual(annotation.page, 2)
    XCTAssertEqual(annotation.location, "@/docs/doc.pdf page 2")
    XCTAssertEqual(annotation.text, "returns")
  }

  func testASelectionOverTwoPagesMakesAMarkOnEach() throws {
    let session = try makeSession(width: 320)
    connect(session)
    _ = key("m", session)
    _ = mouse(.press, pane(session, page: 0, line: 2, x: 1), session)
    _ = mouse(.motion, pane(session, page: 1, line: 0, x: 60), session, at: 2)
    _ = mouse(.release, pane(session, page: 1, line: 0, x: 60), session, at: 3)
    _ = key("2", session)
    XCTAssertEqual(session.marks.marks.map(\.page), [0, 1])
    XCTAssertEqual(session.status.message?.text, "Awkward: 2 marks")
  }

  func testANoteHotkeyAsksForTheNote() throws {
    let session = try makeSession()
    connect(session)
    _ = key("m", session)
    _ = session.select(page: 0, range: try range(of: "lazy dog", page: 0, in: session))
    _ = key("9", session)
    XCTAssertEqual(session.chrome.noteDialog?.excerpt, "lazy dog")
    for character in "say cat" { _ = key(character, session) }
    _ = session.handle(.key(.enter), at: 1)
    XCTAssertNil(session.chrome.noteDialog)
    XCTAssertEqual(session.marks.marks.first?.note, "say cat")
    XCTAssertEqual(session.marks.marks.first?.type, "note")
  }

  func testUndoClearAndSend() throws {
    let session = try makeSession()
    connect(session)
    _ = key("m", session)
    XCTAssertEqual(key("s", session).last, .redrawStatusBar, "nothing to send yet")
    _ = session.select(page: 0, range: try range(of: "quick", page: 0, in: session))
    _ = key("1", session)
    _ = session.select(page: 0, range: try range(of: "brown", page: 0, in: session))
    _ = key("2", session)
    _ = key("U", session)
    XCTAssertEqual(session.marks.marks.map(\.quote), ["quick"])
    _ = session.select(page: 0, range: try range(of: "The quick", page: 0, in: session))
    _ = key("x", session)
    XCTAssertTrue(session.marks.isEmpty)
    _ = session.select(page: 0, range: try range(of: "fox", page: 0, in: session))
    _ = key("1", session)
    XCTAssertEqual(key("s", session), [.submitReview])
    _ = session.reviewSubmitted(pass: 1)
    XCTAssertTrue(session.reviewIsOn, "a sent pass leaves review on")
    XCTAssertTrue(session.marks.isEmpty)
  }

  func testASentPassLeavesPagedReviewOnWithNoMarks() throws {
    let session = try makeSession()
    connect(session)
    _ = key("m", session)
    _ = session.select(page: 0, range: try range(of: "quick", page: 0, in: session))
    _ = key("1", session)
    _ = session.select(page: 2, range: try range(of: "again", page: 2, in: session))
    _ = key("2", session)
    XCTAssertEqual(session.marks.marks.map(\.page), [0, 2])
    _ = key("M", session)
    XCTAssertNotNil(session.marksList)
    let effects = session.reviewSubmitted(pass: 2)
    XCTAssertTrue(session.reviewIsOn)
    XCTAssertTrue(session.savedMarks.isEmpty)
    XCTAssertNil(session.marksList)
    XCTAssertNil(session.chrome.marksList)
    XCTAssertTrue(effects.contains(.redrawAll), "the list's panel is painted over")
    XCTAssertEqual(key("s", session).last, .redrawStatusBar, "nothing new to send")
    XCTAssertEqual(session.status.message?.text, "Nothing to send: mark text first")
    _ = key("M", session)
    XCTAssertNil(session.marksList, "no marks to list")
    _ = session.select(page: 1, range: try range(of: "noon", page: 1, in: session))
    _ = key("1", session)
    XCTAssertEqual(session.marks.marks.map(\.quote), ["noon"], "the next pass starts from no marks")
    XCTAssertEqual(key("s", session), [.submitReview])
  }

  func testQuittingWithMarksAsksFirst() throws {
    let session = try makeSession()
    connect(session)
    _ = key("m", session)
    _ = session.select(page: 0, range: try range(of: "quick", page: 0, in: session))
    _ = key("1", session)
    XCTAssertEqual(key("q", session), [.redrawStatusBar])
    XCTAssertEqual(session.status.message?.text, "Discard 1 mark? y / n")
    XCTAssertEqual(key("y", session).last, .quit)
  }

  func testTheMarksListShowsPagesAndJumps() throws {
    let session = try makeSession()
    connect(session)
    _ = key("m", session)
    _ = session.select(page: 2, range: try range(of: "again", page: 2, in: session))
    _ = key("1", session)
    _ = key("M", session)
    let list = try XCTUnwrap(session.chrome.marksList)
    XCTAssertEqual(list.rows.map(\.place), ["p3"])
    _ = session.handle(.key(.enter), at: 1)
    XCTAssertNil(session.chrome.marksList)
    XCTAssertEqual(session.plainText(session.selection), "again")
    XCTAssertGreaterThan(session.offset, 0)
  }

  func testBackGoesToTheMarkdownItCameFrom() throws {
    let origin = URL(fileURLWithPath: "/docs/notes.md")
    let session = try makeSession(returnTo: origin)
    XCTAssertEqual(key("h", session), [.loadDocument(origin)])
    let alone = try makeSession()
    XCTAssertEqual(key("h", alone), [.redrawStatusBar])
  }

  // MARK: Reloading

  /// Runs the main queue until the session has read the text of every page, and returns what it reported meanwhile.
  @discardableResult
  func readText(_ session: PDFSession) -> [InteractionEffect] {
    var reported: [InteractionEffect] = []
    session.onEffects = { reported += $0 }
    let deadline = Date().addingTimeInterval(5)
    while session.isReadingText, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    XCTAssertFalse(session.isReadingText, "the text was read in time")
    return reported
  }

  func isMark(_ highlight: PDFHighlight) -> Bool {
    if case .mark = highlight.kind { return true }
    return false
  }

  func testAReloadMovesMarksToTheirQuoteAndKeepsTheUnmatchedOnes() throws {
    let session = try makeSession()
    connect(session)
    _ = key("m", session)
    _ = session.select(page: 1, range: try range(of: "noon", page: 1, in: session))
    _ = key("1", session)
    _ = session.select(page: 2, range: try range(of: "last of all", page: 2, in: session))
    _ = key("2", session)

    // A new first page pushes everything down a page, and the words on page 3 are rewritten.
    PDFFixture.write(
      [["A new cover page."]] + [Self.pages[0], Self.pages[1], ["Third page, rewritten.", "Lorem ipsum again."]],
      to: file)
    let effects = session.reload(at: 10)
    XCTAssertTrue(effects.contains(.layoutChanged))
    XCTAssertEqual(session.pageCount, 4)
    XCTAssertFalse(
      session.highlights(on: [0, 1, 2, 3]).contains(where: isMark),
      "marks are not drawn at stale places while the new text is read")
    let reported = readText(session)
    XCTAssertTrue(reported.contains(.redrawAll))
    XCTAssertEqual(session.marks.count, 2, "the unmatched mark is kept")
    let moved = try XCTUnwrap(session.marks.marks.first)
    XCTAssertEqual(moved.page, 2)
    XCTAssertEqual(moved.quote, "noon")
    XCTAssertEqual(moved.range, try range(of: "noon", page: 2, in: session))
    XCTAssertEqual(session.marks.unmatched.map(\.quote), ["last of all"])
    XCTAssertEqual(session.savedMarks.last?.isUnmatched, true, "and saved as unmatched")
    let report = try XCTUnwrap(session.status.message)
    XCTAssertEqual(report.kind, .error)
    XCTAssertTrue(report.text.contains("1 mark no longer matches"), report.text)
    XCTAssertTrue(report.text.contains("\"last of all\""), report.text)
    XCTAssertEqual(session.markRows().map(\.place), ["p3?", "p3"], "the list shows the unmatched one")

    // The text comes back in a later version, and the mark with it.
    PDFFixture.write(Self.pages, to: file)
    _ = session.reload(at: 20)
    readText(session)
    XCTAssertTrue(session.marks.unmatched.isEmpty)
    XCTAssertEqual(session.marks.marks.last?.range, try range(of: "last of all", page: 2, in: session))
  }

  func testAMarkSurvivesARewrap() throws {
    let session = try makeSession()
    connect(session)
    _ = key("m", session)
    _ = session.select(page: 0, range: try range(of: "brown fox jumps.", page: 0, in: session))
    _ = key("1", session)
    XCTAssertEqual(session.marks.count, 1)
    PDFFixture.write(
      [["The quick brown", "fox jumps. Over the", "lazy dog today."], Self.pages[1], Self.pages[2]], to: file)
    _ = session.reload(at: 10)
    readText(session)
    let mark = try XCTUnwrap(session.marks.marks.first)
    XCTAssertFalse(mark.isUnmatched)
    XCTAssertEqual(mark.page, 0)
    XCTAssertEqual(mark.quote.split(whereSeparator: \.isWhitespace).joined(separator: " "), "brown fox jumps.")
  }

  func testAReloadToAPDFWithoutTextKeepsTheMarksAsTheyWere() throws {
    let session = try makeSession()
    connect(session)
    _ = key("m", session)
    _ = session.select(page: 0, range: try range(of: "quick", page: 0, in: session))
    _ = key("1", session)
    let before = session.savedMarks
    PDFFixture.write([[], [], []], to: file)
    _ = session.reload(at: 10)
    readText(session)
    XCTAssertEqual(session.savedMarks, before, "nothing is unmatched against pages with no text yet")
    XCTAssertTrue(session.status.message?.text.contains("no text") == true, session.status.message?.text ?? "")
    PDFFixture.write(Self.pages, to: file)
    _ = session.reload(at: 20)
    readText(session)
    XCTAssertEqual(session.savedMarks, before)
    XCTAssertTrue(session.highlights(on: [0]).contains(where: isMark), "and they show again")
  }

  func testAReloadOfAnUnreadableFileKeepsTheOldDocument() throws {
    let session = try makeSession()
    try Data("half written".utf8).write(to: file)
    _ = session.reload(at: 1)
    XCTAssertEqual(session.pageCount, 3)
    XCTAssertEqual(session.status.message?.text, "Cannot read doc.pdf")
  }

  func testMarkingClearingAndSendingWaitForTheReloadedText() throws {
    let session = try makeSession()
    connect(session)
    _ = key("m", session)
    readText(session)
    _ = session.select(page: 0, range: try range(of: "quick", page: 0, in: session))
    _ = key("1", session)
    PDFFixture.write([["A new first line.", "The quick brown fox jumps."]] + Array(Self.pages.dropFirst()), to: file)
    _ = session.reload(at: 10)
    XCTAssertTrue(session.marksAwaitText)
    _ = session.select(page: 0, range: try range(of: "quick", page: 0, in: session))
    for character: Character in ["2", "x", "s"] {
      let effects = key(character, session)
      XCTAssertFalse(effects.contains(.submitReview))
      XCTAssertEqual(session.status.message?.text, PDFSession.readingTextMessage, "\(character)")
    }
    XCTAssertEqual(session.marks.count, 1, "nothing added or cleared against the old places")
    readText(session)
    XCTAssertEqual(key("s", session).last, .submitReview, "and all of it works once the text is in")
  }

  func testAFailedTextReadIsTriedAgainWhileMarksWait() throws {
    let session = try makeSession()
    connect(session)
    _ = key("m", session)
    readText(session)
    _ = session.select(page: 0, range: try range(of: "quick", page: 0, in: session))
    _ = key("1", session)
    _ = session.reload(at: 10)
    readText(session)
    session.marksAwaitText = true
    session.textRead(nil)
    XCTAssertTrue(session.isReadingText, "read again rather than leaving the marks hidden")
    readText(session)
    XCTAssertFalse(session.marksAwaitText)
  }

  func testTheTextReaderDiscardsAReadOfAnotherVersionOfTheFile() throws {
    let reader = PDFTextReader()
    let shown = try XCTUnwrap(PDFTextReader.Stamp(file))
    PDFFixture.write([["Another version entirely, same page count."], ["Two."], ["Three."]], to: file)
    var result: [String]?? = .none
    reader.read(file, expecting: shown) { result = .some($0) }
    let deadline = Date().addingTimeInterval(3)
    while result == nil, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    XCTAssertEqual(result, .some(nil), "the text of another version is not mixed in")
    var current: [String]?? = .none
    reader.read(file, expecting: PDFTextReader.Stamp(file)) { current = .some($0) }
    while current == nil, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    XCTAssertEqual(current??.count, 3)
  }

  func testAReloadClosesTheNoteDialog() throws {
    let session = try makeSession()
    connect(session)
    _ = key("m", session)
    _ = session.select(page: 0, range: try range(of: "lazy dog", page: 0, in: session))
    _ = key("9", session)
    XCTAssertNotNil(session.chrome.noteDialog)
    _ = session.reload(at: 5)
    XCTAssertNil(session.chrome.noteDialog)
    XCTAssertNil(session.noteField)
    _ = session.handle(.key(.enter), at: 6)
    XCTAssertTrue(session.marks.isEmpty, "Enter after the reload marks nothing")
  }

  func testLoggedQuotesHaveNoControlCharacters() {
    XCTAssertEqual(PDFSession.logQuote("a\u{1B}[31mb\u{7}\nc"), "\"a[31mb c\"")
  }

  func testRestoringSavedMarksReanchorsThem() throws {
    let session = try makeSession()
    connect(session)
    _ = key("m", session)
    let saved = [
      PageMark(
        page: 0, start: 0, end: 4, quote: "noon", prefix: "returns at ", suffix: ".", type: "delete",
        label: "Delete", seq: 4),
      PageMark(
        page: 0, start: 0, end: 3, quote: "gone", prefix: "", suffix: "", type: "delete", label: "Delete", seq: 5),
    ]
    _ = session.restoreMarks(saved, at: 1)
    readText(session)
    XCTAssertEqual(session.marks.marks.map(\.page), [1, 0])
    XCTAssertEqual(session.marks.unmatched.map(\.quote), ["gone"])
    XCTAssertEqual(
      session.status.message?.text, "Restored 2 marks from your last review; 1 no longer matches the PDF: \"gone\"")
  }
}
