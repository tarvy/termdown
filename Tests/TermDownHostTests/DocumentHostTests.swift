import CoreGraphics
import CoreText
import Foundation
import TermDownCore
import TermDownPDF
import XCTest

@testable import TermDownHost
@testable import TermDownInteraction

/// A PDF drawn with CoreText, one line list per page, so no binary fixture is committed.
func writeTestPDF(_ pages: [[String]], to url: URL) {
  var box = CGRect(x: 0, y: 0, width: 300, height: 400)
  guard let context = CGContext(url as CFURL, mediaBox: &box, nil) else { return }
  let font = CTFontCreateWithName("Helvetica" as CFString, 14, nil)
  for lines in pages {
    context.beginPDFPage(nil)
    for (index, text) in lines.enumerated() {
      let line = CTLineCreateWithAttributedString(
        NSAttributedString(string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]))
      context.textPosition = CGPoint(x: 20, y: 380 - 20 * CGFloat(index + 1))
      CTLineDraw(line, context)
    }
    context.endPDFPage()
  }
  context.closePDF()
}

@MainActor
final class DocumentHostTests: XCTestCase {
  static let markdown = "# Notes\n\nSee [the report](report.pdf).\n\n" + (1...80).map { "Line \($0).\n\n" }.joined()
  static let pages = [["The quick brown fox jumps.", "Over the lazy dog."], ["Page two text.", "The end."]]
  var store: TestDirectory!

  override func setUp() async throws {
    store = try TestDirectory()
    setenv("TERMDOWN_REVIEW_HOME", store.url.path, 1)
  }

  override func tearDown() async throws {
    unsetenv("TERMDOWN_REVIEW_HOME")
    store = nil
  }

  func pdf(in directory: TestDirectory) -> URL {
    let url = directory.url.appendingPathComponent("report.pdf")
    writeTestPDF(Self.pages, to: url)
    return url
  }

  func pdfSession(_ host: ViewerHost) throws -> PDFSession {
    try XCTUnwrap(host.document as? PDFSession)
  }

  func testStartingOnAPDFShowsItsPagesAndScrolls() throws {
    let fixture = try HostFixture(Self.markdown, start: false)
    let file = pdf(in: fixture.directory)
    fixture.host.start(file: file, windowSize: testPaneSize)
    let session = try pdfSession(fixture.host)
    XCTAssertTrue(fixture.host.source.canvas === session.canvas)
    XCTAssertEqual(fixture.host.transport.viewport.pageHeight, session.pageHeight)
    XCTAssertEqual(fixture.host.source.status?.fileName, "report.pdf")
    XCTAssertEqual(fixture.host.source.status?.editor, "Page 1/2")
    fixture.host.receive(Array("j".utf8))
    XCTAssertGreaterThan(session.offset, 0)
    XCTAssertEqual(fixture.host.transport.viewport.offset, session.offset)
    XCTAssertNil(fixture.host.interaction.file, "the Markdown interaction is not used for the PDF")
  }

  func testALinkedPDFOpensAndBackReturnsToTheMarkdownAsItWas() throws {
    let fixture = try HostFixture(Self.markdown)
    let host = fixture.host
    let file = pdf(in: fixture.directory)
    host.receive(Array("jjj".utf8))
    let markdownOffset = host.interaction.offset
    XCTAssertGreaterThan(markdownOffset, 0)

    host.perform(.loadDocument(file))
    let session = try pdfSession(host)
    XCTAssertEqual(session.returnTo, fixture.file)
    XCTAssertEqual(host.transport.viewport.offset, 0)
    host.receive(Array("G".utf8))
    XCTAssertEqual(host.transport.viewport.offset, session.offset)

    host.receive(Array("h".utf8))
    XCTAssertNil(host.document)
    XCTAssertNil(host.source.canvas)
    XCTAssertEqual(host.interaction.offset, markdownOffset)
    XCTAssertEqual(host.transport.viewport.offset, markdownOffset)
    XCTAssertEqual(host.transport.viewport.pageHeight, host.interaction.pageHeight)
    XCTAssertEqual(host.source.status?.fileName, "main.md")
  }

  func testAPDFStillBeingWrittenAtStartIsShownOnceItCanBeRead() throws {
    let fixture = try HostFixture(Self.markdown, start: false)
    let host = fixture.host
    let file = fixture.directory.url.appendingPathComponent("report.pdf")
    try Data("%PDF-1.4\nhalf written stream".utf8).write(to: file)
    host.start(file: file, windowSize: testPaneSize)
    XCTAssertNil(host.document)
    XCTAssertFalse(host.interaction.source.contains("half written"), "the bytes are not shown as Markdown")
    XCTAssertEqual(host.source.status?.message?.text, "Cannot read report.pdf")
    XCTAssertEqual(host.watchedFile, file)
    host.receive(Array("r".utf8))
    XCTAssertNil(host.document)
    XCTAssertFalse(host.interaction.source.contains("half written"), "nor on r")

    writeTestPDF(Self.pages, to: file)
    host.fileChanged()
    let session = try pdfSession(host)
    XCTAssertNil(session.returnTo, "there is no Markdown to go back to")
    XCTAssertTrue(host.source.canvas === session.canvas)
  }

  func testTheHelpOverlayListsThePDFKeysWhileAPDFIsShown() throws {
    let fixture = try HostFixture(Self.markdown)
    let host = fixture.host
    let markdownKeys = host.source.helpOverlay.entries.map(\.keys)
    host.perform(.loadDocument(pdf(in: fixture.directory)))
    host.receive(Array("?".utf8))
    XCTAssertTrue(host.source.showsHelp)
    let keys = host.source.helpOverlay.entries.map(\.keys)
    XCTAssertTrue(keys.contains("]  [  Right  Left"), "\(keys)")
    XCTAssertFalse(keys.contains("i / click"), "no editing in place on a PDF")
    host.receive(Array("q".utf8))
    host.receive(Array("h".utf8))
    XCTAssertEqual(host.source.helpOverlay.entries.map(\.keys), markdownKeys, "and Markdown's are back after")
  }

  func testBackReadsTheMarkdownAgainWhenItChangedMeanwhile() throws {
    let fixture = try HostFixture(Self.markdown)
    let host = fixture.host
    host.perform(.loadDocument(pdf(in: fixture.directory)))
    try (Self.markdown + "\nAdded while the PDF was shown.\n").write(
      to: fixture.file, atomically: true, encoding: .utf8)
    host.receive(Array("h".utf8))
    XCTAssertNil(host.document)
    XCTAssertTrue(host.interaction.source.contains("Added while the PDF was shown."))
  }

  func testALeftSessionIsFreed() throws {
    let fixture = try HostFixture(Self.markdown)
    let host = fixture.host
    host.perform(.loadDocument(pdf(in: fixture.directory)))
    weak var session = host.document
    XCTAssertNotNil(session)
    host.receive(Array("h".utf8))
    XCTAssertNil(host.document)
    spin(until: { session == nil }, timeout: 2)
    XCTAssertNil(session, "nothing keeps a closed session alive")
  }

  func testAMissingPDFIsReportedOnItsOwnStatusBar() throws {
    let fixture = try HostFixture(Self.markdown)
    let host = fixture.host
    let file = pdf(in: fixture.directory)
    host.perform(.loadDocument(file))
    let session = try pdfSession(host)
    host.fileMissing(file)
    XCTAssertEqual(session.status.message?.text, "report.pdf is missing; r to reload")
    XCTAssertEqual(host.source.status?.message?.text, "report.pdf is missing; r to reload")
    XCTAssertFalse(host.interaction.editConflict, "the hidden Markdown is left alone")
  }

  func testAnEditRequestWhileAPDFIsShownIsRefused() throws {
    let fixture = try EditorFixture(Self.markdown)
    let host = fixture.host
    let file = pdf(in: fixture.hostFixture.directory)
    host.perform(.loadDocument(file))
    let session = try pdfSession(host)
    host.receiveEditor(.edit(mode: .configured, line: 3))
    fixture.waitIdle()
    XCTAssertTrue(fixture.handoffs.isEmpty, "the hidden Markdown is not opened in an editor")
    XCTAssertEqual(session.status.message?.text, ViewerHost.pdfEditRefusal)
    XCTAssertTrue(host.document === session)
  }

  func testAHandoffEndingWhileAPDFIsShownKeepsWatchingThePDF() throws {
    let fixture = try HostFixture(Self.markdown)
    let host = fixture.host
    let file = pdf(in: fixture.directory)
    host.perform(.loadDocument(file))
    let session = try pdfSession(host)
    host.endHandoff(block: nil)
    XCTAssertEqual(host.watchedFile, file)
    XCTAssertTrue(host.document === session)
  }

  func testOpeningTheSamePDFReloadsAndAMarkdownFileLeavesIt() throws {
    let fixture = try HostFixture(Self.markdown, files: ["other.md": "# Other\n"])
    let host = fixture.host
    let file = pdf(in: fixture.directory)
    host.open(file)
    let first = try pdfSession(host)
    host.open(file)
    XCTAssertTrue(host.document === first, "the same file reloads in place")
    host.open(fixture.directory.url.appendingPathComponent("other.md"))
    XCTAssertNil(host.document)
    XCTAssertEqual(host.interaction.file?.lastPathComponent, "other.md")
  }

  func testAMarkdownLayoutArrivingWhileThePDFIsShownDoesNotMoveIt() throws {
    let fixture = try HostFixture(Self.markdown)
    let host = fixture.host
    host.perform(.loadDocument(pdf(in: fixture.directory)))
    let height = host.transport.viewport.pageHeight
    host.perform(host.interaction.assetsChanged())
    host.perform(.scroll(to: 400))
    XCTAssertEqual(host.transport.viewport.pageHeight, height)
    XCTAssertEqual(host.transport.viewport.offset, 0)
  }

  func testAResizeLaysThePagesOutAgain() throws {
    let fixture = try HostFixture(Self.markdown, start: false)
    let host = fixture.host
    host.start(file: pdf(in: fixture.directory), windowSize: testPaneSize)
    let session = try pdfSession(host)
    let before = session.layout.frames[0].width
    host.windowChanged(PaneSize(columns: 50, rows: 40, pixelWidth: 800, pixelHeight: 1400))
    spin(until: { session.layout.width == 800 }, timeout: 2)
    XCTAssertEqual(session.layout.width, 800)
    XCTAssertLessThan(session.layout.frames[0].width, before)
    XCTAssertEqual(host.transport.viewport.pageHeight, session.pageHeight)
  }

  func testAPDFReviewPassGoesToTheAgentWithPagesAndQuotes() throws {
    let fixture = try EditorFixture(Self.markdown, opener: "block:claude")
    let host = fixture.host
    let file = pdf(in: fixture.hostFixture.directory)
    let review = ReviewStore(draft: file)
    fixture.runner.reply(to: "capture", (0, try rexFixture("agent-pane/idle-placeholder.vt"), Data()))
    let pasted = try rexFixture("agent-pane/pasted-multiline.vt")
    let idle = try rexFixture("agent-pane/idle-placeholder.vt")
    let runner = fixture.runner
    runner.onCall = { arguments in
      if arguments.first == "send" { runner.reply(to: "capture", (0, pasted, Data())) }
      if arguments.first == "send-key" { runner.reply(to: "capture", (0, idle, Data())) }
    }
    let ide = IDEBridge(workspaceFolders: [], file: file)
    ide.standIns = [ConnectedAgent(id: 1, block: "block:claude", title: "claude")]
    host.ide = ide

    host.perform(.loadDocument(file))
    let session = try pdfSession(host)
    host.performDocument(session.setReviewAgent(ReviewAgentStatus(connected: 1, title: "claude", chosen: true), at: 0))
    host.receive(Array("m".utf8))
    XCTAssertTrue(session.reviewIsOn)
    XCTAssertTrue(FileManager.default.fileExists(atPath: review.lockFile.path))
    let found = (session.text(of: 1) as NSString).range(of: "two")
    host.performDocument(session.select(page: 1, range: found.location..<(found.location + found.length)))
    host.receive(Array("1".utf8))
    XCTAssertEqual(review.loadPageMarks(kind: .pdf)?.map(\.quote), ["two"], "unsent marks are kept on disk")

    host.receive(Array("s".utf8))
    let send = try XCTUnwrap(fixture.runner.rexCalls.first { $0.first == "send" })
    let prompt = try XCTUnwrap(send.last)
    XCTAssertTrue(prompt.contains("Review pass 1 on @\(review.draft.path): apply \(review.passEditsFile(1).path)."))
    XCTAssertTrue(prompt.contains("The draft is a PDF, which cannot be edited in place: edit its source."))
    let edits = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(contentsOf: review.passEditsFile(1))) as? [String: Any])
    XCTAssertEqual(edits["kind"] as? String, "pdf")
    let annotation = try XCTUnwrap((edits["annotations"] as? [[String: Any]])?.first)
    XCTAssertEqual(annotation["text"] as? String, "two")
    XCTAssertEqual(annotation["location"] as? String, "@\(review.draft.path) page 2")
    XCTAssertTrue(session.reviewIsOn, "a sent pass leaves review on")
    XCTAssertNil(review.loadPageMarks(kind: .pdf))
    XCTAssertTrue(FileManager.default.fileExists(atPath: review.lockFile.path), "and keeps the lock")
    XCTAssertEqual(session.status.message?.text, "Pass 1 sent to claude")
  }

  func testTwoPagedPassesInOneReviewWithoutPressingM() throws {
    let fixture = try EditorFixture(Self.markdown, opener: "block:claude")
    let host = fixture.host
    let file = pdf(in: fixture.hostFixture.directory)
    let review = ReviewStore(draft: file)
    fixture.runner.reply(to: "capture", (0, try rexFixture("agent-pane/idle-placeholder.vt"), Data()))
    let pasted = try rexFixture("agent-pane/pasted-multiline.vt")
    let idle = try rexFixture("agent-pane/idle-placeholder.vt")
    let runner = fixture.runner
    runner.onCall = { arguments in
      if arguments.first == "send" { runner.reply(to: "capture", (0, pasted, Data())) }
      if arguments.first == "send-key" { runner.reply(to: "capture", (0, idle, Data())) }
    }
    let ide = IDEBridge(workspaceFolders: [], file: file)
    ide.standIns = [ConnectedAgent(id: 1, block: "block:claude", title: "claude")]
    host.ide = ide
    let lockHeld = { FileManager.default.fileExists(atPath: review.lockFile.path) }
    let marksFileLeft = { FileManager.default.fileExists(atPath: review.marksFile.path) }

    host.perform(.loadDocument(file))
    let session = try pdfSession(host)
    host.performDocument(session.setReviewAgent(ReviewAgentStatus(connected: 1, title: "claude", chosen: true), at: 0))
    host.receive(Array("m".utf8))
    XCTAssertTrue(session.reviewIsOn)
    XCTAssertTrue(lockHeld())
    let two = (session.text(of: 1) as NSString).range(of: "two")
    host.performDocument(session.select(page: 1, range: two.location..<(two.location + two.length)))
    host.receive(Array("1".utf8))
    XCTAssertTrue(marksFileLeft())
    host.receive(Array("s".utf8))
    XCTAssertEqual(session.status.message?.text, "Pass 1 sent to claude")
    XCTAssertTrue(session.reviewIsOn, "review stays on after the pass")
    XCTAssertTrue(session.savedMarks.isEmpty)
    XCTAssertFalse(marksFileLeft(), "no marks left to keep")
    XCTAssertTrue(lockHeld())

    let quick = (session.text(of: 0) as NSString).range(of: "quick")
    host.performDocument(session.select(page: 0, range: quick.location..<(quick.location + quick.length)))
    host.receive(Array("2".utf8))
    host.receive(Array("s".utf8))
    XCTAssertEqual(session.status.message?.text, "Pass 2 sent to claude")
    XCTAssertTrue(session.reviewIsOn)
    XCTAssertTrue(session.savedMarks.isEmpty)
    XCTAssertFalse(marksFileLeft())
    XCTAssertTrue(lockHeld(), "the lock is held throughout")
    let edits = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(contentsOf: review.passEditsFile(2))) as? [String: Any])
    let annotations = try XCTUnwrap(edits["annotations"] as? [[String: Any]])
    XCTAssertEqual(annotations.map { $0["text"] as? String }, ["quick"], "pass 2 holds only its own mark")

    host.receive(Array("m".utf8))
    XCTAssertFalse(session.reviewIsOn, "m ends review")
    XCTAssertFalse(lockHeld(), "and lets go of the lock")
  }

  func testOpeningAnotherFileAfterAPagedPassLetsGoOfTheLock() throws {
    let fixture = try EditorFixture(Self.markdown, opener: "block:claude")
    let host = fixture.host
    let file = pdf(in: fixture.hostFixture.directory)
    let other = try fixture.hostFixture.directory.write("other.md", "# Other\n\nAnother draft.\n")
    let review = ReviewStore(draft: file)
    fixture.runner.reply(to: "capture", (0, try rexFixture("agent-pane/idle-placeholder.vt"), Data()))
    let pasted = try rexFixture("agent-pane/pasted-multiline.vt")
    let idle = try rexFixture("agent-pane/idle-placeholder.vt")
    let runner = fixture.runner
    runner.onCall = { arguments in
      if arguments.first == "send" { runner.reply(to: "capture", (0, pasted, Data())) }
      if arguments.first == "send-key" { runner.reply(to: "capture", (0, idle, Data())) }
    }
    let ide = IDEBridge(workspaceFolders: [], file: file)
    ide.standIns = [ConnectedAgent(id: 1, block: "block:claude", title: "claude")]
    host.ide = ide

    host.perform(.loadDocument(file))
    let session = try pdfSession(host)
    host.performDocument(session.setReviewAgent(ReviewAgentStatus(connected: 1, title: "claude", chosen: true), at: 0))
    host.receive(Array("m".utf8))
    let two = (session.text(of: 1) as NSString).range(of: "two")
    host.performDocument(session.select(page: 1, range: two.location..<(two.location + two.length)))
    host.receive(Array("1".utf8))
    host.receive(Array("s".utf8))
    XCTAssertEqual(session.status.message?.text, "Pass 1 sent to claude")
    XCTAssertTrue(session.reviewIsOn)
    XCTAssertTrue(session.savedMarks.isEmpty)
    XCTAssertTrue(FileManager.default.fileExists(atPath: review.lockFile.path))

    host.open(other)
    XCTAssertNil(host.document, "no unsent marks, so nothing asks before leaving")
    XCTAssertEqual(host.interaction.file?.lastPathComponent, "other.md")
    XCTAssertFalse(FileManager.default.fileExists(atPath: review.lockFile.path), "the PDF's lock is let go")
    XCTAssertFalse(FileManager.default.fileExists(atPath: review.marksFile.path))
    XCTAssertFalse(host.interaction.review.isOn)
  }

  func testReviewOfAPDFFromTheCommandLineStartsReview() throws {
    let fixture = try HostFixture(Self.markdown)
    let host = fixture.host
    let file = pdf(in: fixture.directory)
    let ide = IDEBridge(workspaceFolders: [], file: fixture.file)
    ide.standIns = [ConnectedAgent(id: 1, block: "block:claude", title: "claude")]
    host.ide = ide
    host.review(file)
    let session = try pdfSession(host)
    XCTAssertTrue(session.reviewIsOn)
    XCTAssertTrue(FileManager.default.fileExists(atPath: ReviewStore(draft: file).lockFile.path))
    host.open(file)
    XCTAssertTrue(host.document === session, "opening the same PDF again reloads it in place")
    XCTAssertTrue(session.reviewIsOn)
  }

  func testAMarkWhoseTextGoesInAReloadStaysOnDisk() throws {
    let fixture = try HostFixture(Self.markdown)
    let host = fixture.host
    let file = pdf(in: fixture.directory)
    let review = ReviewStore(draft: file)
    host.perform(.loadDocument(file))
    let session = try pdfSession(host)
    host.performDocument(session.setReviewAgent(ReviewAgentStatus(connected: 1, title: "claude", chosen: true), at: 0))
    host.receive(Array("m".utf8))
    let found = (session.text(of: 1) as NSString).range(of: "two")
    host.performDocument(session.select(page: 1, range: found.location..<(found.location + found.length)))
    host.receive(Array("1".utf8))
    writeTestPDF([["Rewritten."], ["Nothing left here."]], to: file)
    host.fileChanged()
    spin(until: { !session.isReadingText && !session.marksAwaitText }, timeout: 3)
    XCTAssertEqual(review.loadPageMarks(kind: .pdf)?.map(\.quote), ["two"])
    XCTAssertEqual(review.loadPageMarks(kind: .pdf)?.first?.isUnmatched, true)
  }

  func testMarksSavedByAnEarlierViewerComeBackWhenReviewStarts() throws {
    let fixture = try HostFixture(Self.markdown)
    let host = fixture.host
    let file = pdf(in: fixture.directory)
    let review = ReviewStore(draft: file)
    try review.savePageMarks(
      [
        PageMark(
          page: 0, start: 0, end: 5, quote: "quick", prefix: "The ", suffix: " brown", type: "delete",
          label: "Delete", seq: 1)
      ], kind: .pdf)
    host.perform(.loadDocument(file))
    let session = try pdfSession(host)
    host.performDocument(session.setReviewAgent(ReviewAgentStatus(connected: 1, title: "claude", chosen: true), at: 0))
    host.receive(Array("m".utf8))
    spin(until: { !session.isReadingText && !session.marksAwaitText }, timeout: 3)
    XCTAssertEqual(session.marks.marks.map(\.range), [4..<9], "moved to where the quote is")
    XCTAssertEqual(review.loadPageMarks(kind: .pdf)?.first?.start, 4, "and saved there")
    host.receive(Array("q".utf8))
    host.receive(Array("y".utf8))
    XCTAssertNil(review.loadPageMarks(kind: .pdf), "discarding them on quit clears the file")
  }
}
