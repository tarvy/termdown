import Foundation
import TermDownDocument
import XCTest

final class TaskBoxParsingTests: XCTestCase {
  private func items(_ markdown: String) -> [ListItem] {
    var result: [ListItem] = []
    func walk(_ blocks: [Block]) {
      for block in blocks {
        switch block.kind {
        case .blockQuote(let children): walk(children)
        case .alert(let alert): walk(alert.blocks)
        case .list(let list):
          for item in list.items {
            result.append(item)
            walk(item.blocks)
          }
        default: break
        }
      }
    }
    walk(Document.parse(markdown).blocks)
    return result
  }

  private func boxes(_ markdown: String) -> [String] {
    items(markdown).compactMap { item in
      item.taskBox.map { "\($0.line):\($0.column) \(item.task == .checked ? "x" : " ")" }
    }
  }

  private func text(_ item: ListItem) -> String {
    item.blocks.first?.paragraph.map(shape) ?? ""
  }

  func testEveryMarkerKindGivesTheBoxLineAndByteColumn() {
    XCTAssertEqual(boxes("- [ ] dash\n"), ["1:3  "])
    XCTAssertEqual(boxes("* [x] star\n"), ["1:3 x"])
    XCTAssertEqual(boxes("+ [X] plus\n"), ["1:3 x"])
    XCTAssertEqual(boxes("1. [ ] one\n"), ["1:4  "])
    XCTAssertEqual(boxes("10) [x] ten\n"), ["1:5 x"])
    XCTAssertEqual(boxes("-   [ ] spaced\n"), ["1:5  "])
    XCTAssertEqual(boxes("-\t[ ] tab\n"), ["1:3  "])
    XCTAssertEqual(boxes("  * [ ] indented\r\n"), ["1:5  "])
  }

  func testNestedItemsAndLaterLines() {
    let markdown = "- [ ] parent\n  - [x] child\n    1. [ ] grandchild\n- plain\n- [ ] last"
    XCTAssertEqual(boxes(markdown), ["1:3  ", "2:5 x", "3:8  ", "5:3  "])
    XCTAssertEqual(items(markdown).map(\.task), [.unchecked, .checked, .unchecked, nil, .unchecked])
  }

  func testFrontMatterLinesCount() {
    XCTAssertEqual(boxes("---\ntitle: Plan\n---\n\n- [ ] first\n"), ["5:3  "])
  }

  func testTheStateComesFromTheBoxNotFromTheRestOfTheLine() {
    // cmark-gfm alone reports this item checked, since "[x]" appears later on the line.
    let item = items("- [ ] see [x] below\n")[0]
    XCTAssertEqual(item.task, .unchecked)
    XCTAssertEqual(text(item), "\"see [x] below\"")
  }

  func testTaskItemsInsideBlockQuotesAreTaskItems() {
    let markdown = "> - [ ] open\n> - [X] *done*\n>   - [ ] nested\n> 1. [x] [link](u)\n"
    XCTAssertEqual(boxes(markdown), ["1:5  ", "2:5 x", "3:7  ", "4:6 x"])
    let found = items(markdown)
    XCTAssertEqual(found.map(text), ["\"open\"", "em(\"done\")", "\"nested\"", "link(u: \"link\")"])
    XCTAssertEqual(
      found[0].blocks[0].range.start, SourcePosition(line: 1, column: 9), "the paragraph starts after the box")
    XCTAssertEqual(boxes(">\t- [x] tab\n"), ["1:5 x"])
  }

  func testAQuotedItemRendersLikeTheSameItemOutsideTheQuote() {
    let outside = items("- [x] Ship **it** now\n")[0]
    let inside = items("> - [x] Ship **it** now\n")[0]
    XCTAssertEqual(text(inside), text(outside))
    XCTAssertEqual(inside.task, outside.task)
    XCTAssertEqual(items("> - [ ] \n")[0].blocks, [], "an empty quoted task item is empty, as it is outside a quote")
  }

  func testAnItemAfterAnotherMarkerOnTheSameLine() {
    XCTAssertEqual(boxes("- - [ ] inner\n"), ["1:5  "])
  }

  func testLookalikesAreNotTasks() {
    XCTAssertEqual(boxes("- \\[ ] escaped\n"), [])
    XCTAssertEqual(boxes("> - \\[ ] escaped\n"), [])
    XCTAssertEqual(boxes("- [ ]no space\n"), [])
    XCTAssertEqual(boxes("> - [ ]no space\n"), [])
    XCTAssertEqual(boxes("- `[ ]` code\n"), [])
    XCTAssertEqual(boxes("- [y] other\n"), [])
    XCTAssertEqual(boxes("[ ] not a list\n"), [])
    XCTAssertEqual(boxes("- foo\n\n  [ ] later paragraph\n"), [])
    XCTAssertEqual(text(items("> - \\[ ] escaped\n")[0]), "\"[ ] escaped\"")
  }
}

final class TaskToggleTests: XCTestCase {
  /// Toggles the `index`th box of `markdown` against an unchanged disk.
  private func toggled(_ markdown: String, _ index: Int = 0) throws -> String {
    let bytes = Array(markdown.utf8)
    let box = Document.parse(markdown).taskBoxes[index]
    let toggle = try XCTUnwrap(TaskToggle(source: bytes, box: box))
    let result = try XCTUnwrap(toggle.apply(to: bytes, shown: bytes))
    XCTAssertEqual(result.count, bytes.count)
    XCTAssertEqual(zip(result, bytes).filter { $0 != $1 }.count, 1, "exactly one byte changes")
    return String(decoding: result, as: UTF8.self)
  }

  func testTicksAndClears() throws {
    XCTAssertEqual(try toggled("- [ ] a\n"), "- [x] a\n")
    XCTAssertEqual(try toggled("- [x] a\n"), "- [ ] a\n")
    XCTAssertEqual(try toggled("- [X] a\n"), "- [ ] a\n")
    XCTAssertEqual(try toggled(try toggled("- [ ] a\n")), "- [ ] a\n", "and back")
  }

  func testEveryMarkerKind() throws {
    XCTAssertEqual(try toggled("* [ ] a\n"), "* [x] a\n")
    XCTAssertEqual(try toggled("+ [ ] a\n"), "+ [x] a\n")
    XCTAssertEqual(try toggled("1. [ ] a\n"), "1. [x] a\n")
    XCTAssertEqual(try toggled("7) [x] a\n"), "7) [ ] a\n")
    XCTAssertEqual(try toggled("-\t[ ] a\n"), "-\t[x] a\n")
  }

  func testOnlyTheChosenItemChanges() throws {
    let markdown = "- [ ] one\n- [ ] two\n  - [ ] nested\n- [ ] four\n"
    XCTAssertEqual(try toggled(markdown, 2), "- [ ] one\n- [ ] two\n  - [x] nested\n- [ ] four\n")
    XCTAssertEqual(try toggled("- [ ] see [ ] twice\n"), "- [x] see [ ] twice\n")
  }

  func testBlockQuotes() throws {
    XCTAssertEqual(try toggled("> - [ ] a\n> - [ ] b\n", 1), "> - [ ] a\n> - [x] b\n")
    XCTAssertEqual(try toggled("> > 1. [X] deep\n"), "> > 1. [ ] deep\n")
  }

  func testLineEndingsAndAMissingFinalNewlineStay() throws {
    XCTAssertEqual(try toggled("intro\r\n\r\n- [ ] a\r\n- [ ] b\r\n", 1), "intro\r\n\r\n- [ ] a\r\n- [x] b\r\n")
    XCTAssertEqual(try toggled("- [ ] a\n- [ ] b", 1), "- [ ] a\n- [x] b")
    XCTAssertEqual(try toggled("---\ntitle: x\n---\n- [ ] a"), "---\ntitle: x\n---\n- [x] a")
    XCTAssertEqual(
      try toggled("caf\u{e9} \u{1F600}\n- [ ] \u{e9}t\u{e9}\n"), "caf\u{e9} \u{1F600}\n- [x] \u{e9}t\u{e9}\n")
  }

  func testNoBoxNoToggle() {
    let bytes = Array("- [ ] a\nplain\n".utf8)
    XCTAssertNil(TaskToggle(source: bytes, box: SourcePosition(line: 2, column: 1)))
    XCTAssertNil(TaskToggle(source: bytes, box: SourcePosition(line: 1, column: 1)))
    XCTAssertNil(TaskToggle(source: bytes, box: SourcePosition(line: 9, column: 3)))
  }

  // MARK: The file changed since the preview drew it

  private func toggle(_ shown: String, _ index: Int = 0) throws -> TaskToggle {
    try XCTUnwrap(TaskToggle(source: Array(shown.utf8), box: Document.parse(shown).taskBoxes[index]))
  }

  private func apply(_ shown: String, disk: String, _ index: Int = 0) throws -> String? {
    try toggle(shown, index).apply(to: Array(disk.utf8), shown: Array(shown.utf8)).map {
      String(decoding: $0, as: UTF8.self)
    }
  }

  func testAChangeElsewhereKeepsTheToggle() throws {
    let shown = "# Plan\n\n- [ ] a\n- [ ] b\n"
    XCTAssertEqual(
      try apply(shown, disk: "# Plan, edited\n\n- [ ] a\n- [ ] b\nmore typing", 1),
      "# Plan, edited\n\n- [ ] a\n- [x] b\nmore typing")
  }

  func testAChangeToTheSameLineRefuses() throws {
    let shown = "- [ ] a\n- [ ] b\n"
    XCTAssertNil(try apply(shown, disk: "- [ ] a\n- [ ] b, still typing\n", 1), "the line was edited")
    XCTAssertNil(try apply(shown, disk: "- [ ] a\n- [x] b\n", 1), "someone already ticked it")
    XCTAssertNil(try apply(shown, disk: "- [ ] a\n", 1), "the line is gone")
  }

  func testALineThatMovedRefuses() throws {
    let shown = "- [ ] a\n- [ ] b\n"
    XCTAssertNil(try apply(shown, disk: "- [ ] new\n- [ ] a\n- [ ] b\n", 1), "a line above was added")
  }

  func testTheSameLineThatIsNoLongerATaskRefuses() throws {
    let shown = "intro\n- [ ] a\n"
    XCTAssertNil(try apply(shown, disk: "```\n- [ ] a\n```\n"), "now inside a code block")
    XCTAssertNil(try apply(shown, disk: "<!--\n- [ ] a\n-->\n"), "now inside an HTML comment")
  }

  func testAnUnreadableDiskRefuses() throws {
    let shown = "x\n- [ ] a\n"
    var disk = Array("y\n- [ ] a\n".utf8)
    disk[0] = 0xFF
    XCTAssertNil(try toggle(shown).apply(to: disk, shown: Array(shown.utf8)))
  }
}
