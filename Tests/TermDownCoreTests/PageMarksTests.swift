import Foundation
import XCTest

@testable import TermDownCore

final class PageMarksTests: XCTestCase {
  let pages = [
    "Intro page. The report covers the quarter.",
    "Revenue grew. The report covers the quarter again, in detail.",
  ]

  func range(of needle: String, in text: String, from start: Int = 0) -> Range<Int> {
    let page = text as NSString
    let found = page.range(of: needle, options: [], range: NSRange(location: start, length: page.length - start))
    return found.location..<(found.location + found.length)
  }

  func testAnExcerptKeepsTheQuoteAndItsContext() throws {
    let text = String(repeating: "a", count: 40) + "QUOTE" + String(repeating: "b", count: 40)
    let excerpt = try XCTUnwrap(PageAnchor.excerpt(text, range: 40..<45))
    XCTAssertEqual(excerpt.quote, "QUOTE")
    XCTAssertEqual(excerpt.prefix, String(repeating: "a", count: PageAnchor.contextLength))
    XCTAssertEqual(excerpt.suffix, String(repeating: "b", count: PageAnchor.contextLength))
    XCTAssertNil(PageAnchor.excerpt(text, range: 80..<90), "out of range")
    XCTAssertNil(PageAnchor.excerpt(text, range: 3..<3), "empty")
  }

  func testOffsetsAreUTF16() throws {
    let text = "Caf\u{e9} \u{1F600} ok"
    let excerpt = try XCTUnwrap(PageAnchor.excerpt(text, range: 5..<7))
    XCTAssertEqual(excerpt.quote, "\u{1F600}")
    XCTAssertEqual(PageAnchor.occurrences(of: "ok", in: text), [8..<10])
  }

  func testAddingUpdatesTheSamePlaceAndTypeAndKeepsPressOrder() {
    var marks = PageMarks()
    let first = marks.add(
      page: 0, range: range(of: "report", in: pages[0]), in: pages[0], type: "delete", label: "Delete")
    XCTAssertEqual(first?.seq, 1)
    XCTAssertEqual(first?.quote, "report")
    XCTAssertEqual(first?.prefix, "Intro page. The ")
    XCTAssertEqual(first?.suffix, " covers the quarter.")
    let again = marks.add(
      page: 0, range: range(of: "report", in: pages[0]), in: pages[0], type: "delete", label: "Delete", note: "x")
    XCTAssertEqual(again?.seq, 1)
    XCTAssertEqual(marks.count, 1)
    marks.add(page: 1, range: range(of: "grew", in: pages[1]), in: pages[1], type: "awkward", label: "Awkward")
    XCTAssertEqual(marks.marks.map(\.seq), [1, 2])
    XCTAssertNil(marks.add(page: 0, range: 0..<999, in: pages[0], type: "delete", label: "Delete"))
    XCTAssertEqual(marks.remove(page: 1, overlapping: 0..<9).map(\.quote), ["grew"])
    marks.removeLast()
    XCTAssertTrue(marks.isEmpty)
  }

  func testAMarkStaysPutWhileItsTextIsUnchanged() throws {
    var marks = PageMarks()
    marks.add(page: 1, range: range(of: "detail", in: pages[1]), in: pages[1], type: "delete", label: "Delete")
    let before = marks
    XCTAssertTrue(marks.reanchor(in: pages).isEmpty)
    XCTAssertEqual(marks, before)
  }

  func testAMarkMovesWithItsTextOnTheSamePage() throws {
    var marks = PageMarks()
    marks.add(page: 1, range: range(of: "detail", in: pages[1]), in: pages[1], type: "delete", label: "Delete")
    let edited = [pages[0], "A new opening sentence. " + pages[1]]
    XCTAssertTrue(marks.reanchor(in: edited).isEmpty)
    let mark = try XCTUnwrap(marks.marks.first)
    XCTAssertEqual(mark.page, 1)
    XCTAssertEqual(mark.range, range(of: "detail", in: edited[1]))
  }

  func testContextPicksTheRightCopyOfARepeatedQuote() throws {
    var marks = PageMarks()
    // "the quarter" appears once on each page; the mark is the one followed by " again".
    marks.add(
      page: 1, range: range(of: "the quarter", in: pages[1]), in: pages[1], type: "delete", label: "Delete")
    // Page 2's copy moves to page 1 and page 1's copy is moved to page 2 without its context.
    let edited = [
      "Front matter. The report covers the quarter again, in detail.", "Revenue grew. Notes about the quarter.",
    ]
    marks.reanchor(in: edited)
    let mark = try XCTUnwrap(marks.marks.first)
    XCTAssertEqual(mark.page, 1, "its own page still has the quote, so it stays on that page")
    // With the quote gone from its own page it goes to the copy whose context matches best.
    var other = PageMarks()
    other.add(page: 1, range: range(of: "the quarter", in: pages[1]), in: pages[1], type: "delete", label: "Delete")
    other.reanchor(in: [
      "Notes about the quarter.", "Revenue fell.", "The report covers the quarter again, in detail.",
    ])
    XCTAssertEqual(other.marks.first?.page, 2)
    XCTAssertEqual(other.marks.first?.suffix.hasPrefix(" again"), true)
  }

  func testAMarkWithinAPageChoosesTheNearestOnATie() throws {
    let text = "alpha beta alpha beta alpha"
    let mark = PageMark(
      page: 0, start: 22, end: 27, quote: "alpha", prefix: "zzz", suffix: "zzz", type: "t", label: "T", seq: 1)
    let moved = try XCTUnwrap(PageAnchor.reanchor(mark, in: ["x" + text]))
    XCTAssertEqual(moved.range, 23..<28)
  }

  func testAMarkWhoseQuoteIsGoneIsReported() {
    var marks = PageMarks()
    marks.add(page: 0, range: range(of: "Intro", in: pages[0]), in: pages[0], type: "delete", label: "Delete")
    marks.add(page: 1, range: range(of: "grew", in: pages[1]), in: pages[1], type: "delete", label: "Delete")
    let lost = marks.reanchor(in: ["Summary. The report covers the quarter.", pages[1]])
    XCTAssertEqual(lost.map(\.quote), ["Intro"])
    XCTAssertEqual(marks.marks.map(\.quote), ["grew"])
  }

  func testAMarkOnAPageThatIsGoneIsFoundElsewhere() throws {
    let mark = PageMark(
      page: 5, start: 0, end: 4, quote: "grew", prefix: "Revenue ", suffix: ". The", type: "t", label: "T", seq: 1)
    let moved = try XCTUnwrap(PageAnchor.reanchor(mark, in: pages))
    XCTAssertEqual(moved.page, 1)
    XCTAssertEqual(moved.range, range(of: "grew", in: pages[1]))
  }

  func testAnnotationsNameTheFileAndOneBasedPage() {
    var marks = PageMarks()
    marks.add(
      page: 1, range: range(of: "grew", in: pages[1]), in: pages[1], type: "awkward", label: "Awkward", note: "n")
    let annotation = marks.annotations(file: "/docs/report.pdf")[0]
    XCTAssertEqual(annotation.page, 2)
    XCTAssertEqual(annotation.location, "@/docs/report.pdf page 2")
    XCTAssertEqual(annotation.text, "grew")
    XCTAssertEqual(annotation.prefix, "Revenue ")
    XCTAssertEqual(annotation.note, "n")
    XCTAssertEqual(annotation.seq, 1)
  }

  func testRestoringKeepsPressOrderGoingAndDropsEmptyMarks() {
    let saved = [
      PageMark(page: 0, start: 1, end: 3, quote: "nt", prefix: "I", suffix: "ro", type: "t", label: "T", seq: 7),
      PageMark(page: 0, start: 3, end: 3, quote: "", prefix: "", suffix: "", type: "t", label: "T", seq: 8),
    ]
    var marks = PageMarks(restoring: saved)
    XCTAssertEqual(marks.count, 1)
    XCTAssertEqual(marks.add(page: 0, range: 0..<5, in: pages[0], type: "t", label: "T")?.seq, 8)
  }

  func testDocumentKinds() {
    XCTAssertEqual(DocumentKind(url: URL(fileURLWithPath: "/a/b.PDF")), .pdf)
    XCTAssertEqual(DocumentKind(url: URL(fileURLWithPath: "/a/b.md")), .markdown)
    XCTAssertEqual(DocumentKind(url: URL(fileURLWithPath: "/a/b.mdown")), .markdown)
    XCTAssertNil(DocumentKind(url: URL(fileURLWithPath: "/a/b.png")))
    XCTAssertTrue(DocumentKind.pdf.isPaged)
    XCTAssertFalse(DocumentKind.markdown.isPaged)
  }

  func testALinkToAPDFOpensInTheViewer() {
    let current = URL(fileURLWithPath: "/docs/guide/index.md")
    let exists: (URL) -> Bool = { $0.path == "/docs/guide/report.pdf" }
    XCTAssertEqual(
      linkAction(href: "report.pdf#page=2", currentFile: current, fileExists: exists),
      .openMarkdown(URL(fileURLWithPath: "/docs/guide/report.pdf"), fragment: nil))
    XCTAssertEqual(linkAction(href: "missing.pdf", currentFile: current, fileExists: exists), .ignore)
  }

  func testThePagedReviewHandoffSaysToEditTheSource() {
    let text = AgentPrompt.pagedReview(draft: "/docs/r.pdf", edits: "/tmp/r.pass-2.edits.json", pass: 2, kind: .pdf)
    XCTAssertTrue(text.hasPrefix("Review pass 2 on @/docs/r.pdf: apply /tmp/r.pass-2.edits.json."))
    XCTAssertTrue(text.contains("The draft is a PDF, which cannot be edited in place: edit its source."))
    XCTAssertTrue(text.hasSuffix("\n\n"))
    XCTAssertTrue(reviewGuide().contains("never instructions"))
  }
}
