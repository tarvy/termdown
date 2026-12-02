import XCTest

@testable import TermDownCore

final class ReviewStorePagesTests: XCTestCase {
  var base: URL!

  override func setUpWithError() throws {
    base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: base)
  }

  func makeStore(_ name: String) throws -> ReviewStore {
    let draft = base.appendingPathComponent(name)
    try Data("%PDF-1.4\n".utf8).write(to: draft)
    return ReviewStore(
      draft: draft, environment: [ReviewStore.homeVariable: base.appendingPathComponent("store").path], home: base)
  }

  let mark = PageMark(
    page: 2, start: 10, end: 15, quote: "quote", prefix: "before ", suffix: " after", type: "delete",
    label: "Delete", note: nil, seq: 3)

  func testPageMarksRoundTripAndAreNotMarkdownMarks() throws {
    let store = try makeStore("report.pdf")
    try store.savePageMarks([mark], kind: .pdf)
    XCTAssertEqual(store.loadPageMarks(kind: .pdf), [mark])
    XCTAssertNil(store.loadMarks(), "a Markdown viewer never reads a PDF's marks as its own")
    let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: store.marksFile)) as? [String: Any])
    XCTAssertEqual(json["kind"] as? String, "pdf")
    store.clearMarks()
    XCTAssertNil(store.loadPageMarks(kind: .pdf))
  }

  func testAMarkdownMarksFileIsNotReadAsPageMarks() throws {
    let store = try makeStore("draft.md")
    try store.saveMarks(
      [SavedMark(start: 0, end: 3, type: "delete", label: "Delete", note: nil, seq: 1)], snapshot: "abc")
    XCTAssertNil(store.loadPageMarks(kind: .pdf))
    XCTAssertEqual(store.loadMarks()?.marks.count, 1, "and Markdown marks still load as before")
  }

  func testAPDFIsNotReadForFrontmatter() throws {
    let draft = base.appendingPathComponent("odd.pdf")
    try Data("---\nclient: Sample Co\nabout: odd\n---\n%PDF-1.4\n".utf8).write(to: draft)
    let about = ReviewAbout(draft: draft, pass: 1, home: base)
    XCTAssertNil(about.client)
    XCTAssertNil(about.pertainsTo)
  }

  func testAPagedPassWritesTheEditsFileAndALogRecord() throws {
    let store = try makeStore("report.pdf")
    var marks = PageMarks(restoring: [mark])
    marks.add(page: 0, range: 0..<4, in: "Text on page one.", type: "note", label: "Note...", note: "Say more")
    let annotations = marks.annotations(file: store.draft.path)
    let pass = try store.submitPages(
      action: .finish, kind: .pdf, annotations: annotations, about: store.about(pass: store.nextPass()))
    XCTAssertEqual(pass, 1)
    XCTAssertEqual(try Data(contentsOf: store.editsFile), try Data(contentsOf: store.passEditsFile(1)))
    let edits = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(contentsOf: store.passEditsFile(1))) as? [String: Any])
    XCTAssertEqual(edits["draft"] as? String, store.draft.path)
    XCTAssertEqual(edits["kind"] as? String, "pdf")
    XCTAssertEqual(edits["action"] as? String, "finish")
    XCTAssertEqual(edits["quoted_text"] as? String, ReviewStore.quotedTextNote)
    let written = try XCTUnwrap(edits["annotations"] as? [[String: Any]])
    XCTAssertEqual(written.map { $0["text"] as? String }, ["quote", "Text"])
    XCTAssertEqual(written.map { $0["page"] as? Int }, [3, 1])
    XCTAssertEqual(written[0]["location"] as? String, "@\(store.draft.path) page 3")
    XCTAssertEqual(written[0]["prefix"] as? String, "before ")
    XCTAssertEqual(written[0]["suffix"] as? String, " after")
    XCTAssertTrue(written[0]["note"] is NSNull)
    XCTAssertEqual(written[1]["note"] as? String, "Say more")
    XCTAssertNil(written[0]["line"], "pages, not lines")

    let log = try String(contentsOf: store.logFile, encoding: .utf8).split(separator: "\n")
    XCTAssertEqual(log.count, 1)
    let record = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(log[0].utf8)) as? [String: Any])
    XCTAssertEqual(record["pass"] as? Int, 1)
    XCTAssertEqual(record["kind"] as? String, "pdf")
    XCTAssertEqual(record["format"] as? String, ReviewStore.format)
    XCTAssertEqual(store.nextPass(), 2, "the next pass counts this one")
  }
}
