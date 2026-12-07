import Foundation
import TermDownDocument
import XCTest

@testable import TermDownInteraction

final class OutlineEditTests: XCTestCase {
  /// Applies `command` to `before` and returns the source with the caret (and selection) drawn back in,
  /// or "nothing" / "notApplicable". In the strings `|` is the caret, and `[` … `]` is a selection (anchor at `[`,
  /// caret at `]`). A string with a `|` has no selection, so its `[` and `]` are text (a task box).
  private func outline(_ before: String, _ command: OutlineCommand, file: StaticString = #filePath, line: UInt = #line)
    -> String
  {
    var bytes = Array(before.utf8)
    let caret: Int
    var anchor: Int?
    if let bar = bytes.firstIndex(of: UInt8(ascii: "|")) {
      bytes.remove(at: bar)
      caret = bar
    } else if let open = bytes.firstIndex(of: UInt8(ascii: "[")), let close = bytes.lastIndex(of: UInt8(ascii: "]")),
      open < close
    {
      bytes.remove(at: close)
      bytes.remove(at: open)
      anchor = open
      caret = close - 1
    } else {
      XCTFail("no caret in \(before.debugDescription)", file: file, line: line)
      return ""
    }
    var session = EditSession(source: String(decoding: bytes, as: UTF8.self), caret: anchor ?? caret)
    if anchor != nil { session.move(to: caret, extend: true) }
    XCTAssertEqual(
      session.caret, caret, "the caret in \(before.debugDescription) is not a stop", file: file, line: line)
    switch session.applyOutline(command) {
    case .nothing: return "nothing"
    case .notApplicable: return "notApplicable"
    case .applied: break
    }
    var result = Array(session.source.utf8)
    if let selectionAnchor = session.anchor, selectionAnchor != session.caret {
      let marks = [(selectionAnchor, UInt8(ascii: "[")), (session.caret, UInt8(ascii: "]"))]
      for (offset, mark) in marks.sorted(by: { $0.0 > $1.0 }) { result.insert(mark, at: offset) }
    } else {
      result.insert(UInt8(ascii: "|"), at: session.caret)
    }
    return String(decoding: result, as: UTF8.self)
  }

  func testIndent() {
    XCTAssertEqual(outline("- a\n- b|\n", .indent), "- a\n  - b|\n")
    XCTAssertEqual(outline("- a|\n- b\n", .indent), "nothing")
    XCTAssertEqual(outline("- a\n- b|\n  - c\n", .indent), "- a\n  - b|\n    - c\n")
    XCTAssertEqual(outline("- a\n- b|\n  more\n", .indent), "- a\n  - b|\n    more\n")
    XCTAssertEqual(outline("- a\n- b|\nlazy\n", .indent), "- a\n  - b|\n  lazy\n")
    XCTAssertEqual(outline("- [ ] a\n- [ ] b|\n", .indent), "- [ ] a\n  - [ ] b|\n")
    XCTAssertEqual(outline("> - a\n> - b|\n", .indent), "> - a\n>   - b|\n")
    XCTAssertEqual(outline("- a\n- b|\n  ```\n  code\n  ```\n", .indent), "- a\n  - b|\n    ```\n    code\n    ```\n")
    XCTAssertEqual(outline("- a\n\n- b|\n", .indent), "- a\n\n  - b|\n")
    XCTAssertEqual(outline("- a\r\n- b|\r\n", .indent), "- a\r\n  - b|\r\n")
    XCTAssertEqual(outline("- a\n- b|", .indent), "- a\n  - b|")
    XCTAssertEqual(outline("- a\n- é|x\n", .indent), "- a\n  - é|x\n")
    XCTAssertEqual(outline("- a\n- |\n", .indent), "- a\n  - |\n")
    XCTAssertEqual(outline("Para|\n", .indent), "notApplicable")
    XCTAssertEqual(outline("- a\n- b\n  ```\n  co|de\n  ```\n", .indent), "notApplicable")
  }

  func testOutdent() {
    XCTAssertEqual(outline("- a\n  - b|\n", .outdent), "- a\n- b|\n")
    XCTAssertEqual(outline("- a|\n", .outdent), "nothing")
    XCTAssertEqual(outline("- a\n  - b|\n  - c\n", .outdent), "- a\n- b|\n  - c\n")
    XCTAssertEqual(outline("- a\n  - b|\n    - c\n", .outdent), "- a\n- b|\n  - c\n")
    XCTAssertEqual(outline("> - a\n>   - b|\n", .outdent), "> - a\n> - b|\n")
    XCTAssertEqual(outline("Para|\n", .outdent), "notApplicable")
  }

  func testAnItemTakesTheMarkerOfTheListItJoins() {
    XCTAssertEqual(outline("- a\n  * x\n- b|\n", .indent), "- a\n  * x\n  * b|\n")
    XCTAssertEqual(outline("- a\n  1. x\n- b|\n", .indent), "- a\n  1. x\n  2. b|\n")
    XCTAssertEqual(outline("- a\n  1) x\n- b|\n", .indent), "- a\n  1) x\n  2) b|\n")
    XCTAssertEqual(outline("* a\n  - b|\n", .outdent), "* a\n* b|\n")
    XCTAssertEqual(outline("- a\n  - [ ] b|\n", .outdent), "- a\n- [ ] b|\n")
  }

  func testNumberedListsAreRenumbered() {
    XCTAssertEqual(outline("1. a\n2. b|\n3. c\n", .indent), "1. a\n   1. b|\n2. c\n")
    XCTAssertEqual(outline("10. a\n11. b|\n", .indent), "10. a\n    1. b|\n")
    XCTAssertEqual(outline("1. a\n   1. b|\n   2. c\n2. d\n", .outdent), "1. a\n2. b|\n   1. c\n3. d\n")
    XCTAssertEqual(outline("3. a\n4. b\n5. c|\n", .indent), "3. a\n4. b\n   1. c|\n")
  }

  func testLazyNumberingIsLeftAlone() {
    XCTAssertEqual(outline("1. a\n1. b|\n1. c\n", .indent), "1. a\n   1. b|\n1. c\n")
    XCTAssertEqual(outline("1. a\n   1. x\n   1. y|\n1. b\n", .outdent), "1. a\n   1. x\n1. y|\n1. b\n")
  }

  func testSiblingsAfterAnOutdentedItemBecomeItsChildren() {
    XCTAssertEqual(outline("- P\n  1. X|\n  2. Y\n", .outdent), "- P\n- X|\n  1. Y\n")
    XCTAssertEqual(outline("9. P\n   - x|\n   - y\n", .outdent), "9. P\n10. x|\n    - y\n")
    XCTAssertEqual(outline("9. P\n   - x|\n   - y\n     - z\n", .outdent), "9. P\n10. x|\n    - y\n      - z\n")
  }

  func testFollowersContinueTheOutdentedItemsOwnNestedList() {
    XCTAssertEqual(
      outline("1. a\n   1. b|\n      1. c\n   2. d\n", .outdent), "1. a\n2. b|\n   1. c\n   2. d\n")
    XCTAssertEqual(
      outline("1. a\n   1. b|\n      1. c\n   1. d\n", .outdent), "1. a\n2. b|\n   1. c\n   1. d\n")
    XCTAssertEqual(outline("- a\n  - b|\n    - c\n  - d\n", .outdent), "- a\n- b|\n  - c\n  - d\n")
  }

  func testLazyFollowersThatStartANewListStartAtOne() {
    // The blank line closes the paragraph "a", so a nested list may start at 3 there; under "b" it could not.
    XCTAssertEqual(
      outline("1. a\n\n   3) b|\n   3) c\n   3) d\n", .outdent), "1. a\n\n2. b|\n   1) c\n   1) d\n")
  }

  func testANumberThatChangesWidthMovesWhatHangsUnderIt() {
    XCTAssertEqual(
      outline("8. a\n9. b\n   - k\n   - m|\n", .outdent),
      "8. a\n9. b\n   - k\n10. m|\n")
    XCTAssertEqual(
      outline("8. a\n   - x|\n9. b\n   - k\n", .outdent),
      "8. a\n9. x|\n10. b\n    - k\n")
  }

  func testHardTabsInIndentation() {
    XCTAssertEqual(outline("- a\n\t- b|\n", .outdent), "- a\n- b|\n")
    XCTAssertEqual(outline("- a\n\t- x\n- b|\n", .indent), "- a\n\t- x\n    - b|\n")
  }

  func testMovingAListItem() {
    XCTAssertEqual(outline("- a\n- b|\n", .moveUp), "- b|\n- a\n")
    XCTAssertEqual(outline("- a|\n- b\n", .moveDown), "- b\n- a|\n")
    XCTAssertEqual(outline("- a|\n- b\n", .moveUp), "nothing")
    XCTAssertEqual(outline("- a\n- b|\n", .moveDown), "nothing")
    XCTAssertEqual(outline("- a\n- b|\n  - c\n", .moveUp), "- b|\n  - c\n- a\n")
    XCTAssertEqual(outline("- a\n  - x\n- b|\n", .moveUp), "- b|\n- a\n  - x\n")
    XCTAssertEqual(outline("- a\n\n- b|\n", .moveUp), "- b|\n\n- a\n")
    XCTAssertEqual(outline("- a\n- b|", .moveUp), "- b|\n- a")
    XCTAssertEqual(outline("- a\n  - x\n  - y|\n- b\n", .moveDown), "nothing")
    XCTAssertEqual(outline("> - a\n> - b|\n", .moveUp), "> - b|\n> - a\n")
    XCTAssertEqual(outline("- a\n- b\n  ```\n  co|de\n  ```\n", .moveUp), "- b\n  ```\n  co|de\n  ```\n- a\n")
  }

  func testMovingRenumbers() {
    XCTAssertEqual(outline("1. a\n2. b|\n", .moveUp), "1. b|\n2. a\n")
    XCTAssertEqual(outline("1. a\n1. b|\n", .moveUp), "1. b|\n1. a\n")
    XCTAssertEqual(outline("9. a\n10. b|\n    - k\n", .moveUp), "9. b|\n   - k\n10. a\n")
  }

  func testMovingABlock() {
    XCTAssertEqual(outline("One\n\nTwo|\n", .moveUp), "Two|\n\nOne\n")
    XCTAssertEqual(outline("One\n\nTwo|", .moveUp), "Two|\n\nOne")
    XCTAssertEqual(outline("One|\n\nTwo\n", .moveUp), "nothing")
    XCTAssertEqual(outline("> q1\n> q2|\n\nPara\n", .moveDown), "Para\n\n> q1\n> q2|\n")
    XCTAssertEqual(outline("# H\n\n```\nco|de\n```\n\nEnd\n", .moveDown), "# H\n\nEnd\n\n```\nco|de\n```\n")
    XCTAssertEqual(outline("Intro\n\n- a\n- b\n\nPara|\n", .moveUp), "Intro\n\nPara|\n\n- a\n- b\n")
    XCTAssertEqual(outline("---\ntitle: x\n---\n\nPara|\n", .moveUp), "nothing")
  }

  func testAMoveNeverMergesOrRetypesBlocks() {
    XCTAssertEqual(outline("Intro\n\n---\nPara|\n", .moveUp), "Intro\n\nPara|\n\n---\n")
    XCTAssertEqual(outline("# H\nPara|\n\nNext\n", .moveUp), "Para|\n# H\n\nNext\n")
  }

  func testASelectionOfSiblingsActsOnAllOfThem() {
    XCTAssertEqual(outline("- a\n- [b\n- c]\n- d\n", .indent), "- a\n  - [b\n  - c]\n- d\n")
    XCTAssertEqual(outline("- a\n  - [b\n  - c]\n", .outdent), "- a\n- [b\n- c]\n")
    XCTAssertEqual(outline("- a\n- [b\n- c]\n", .moveUp), "- [b\n- c]\n- a\n")
    XCTAssertEqual(outline("- [a\n- b]\n- c\n", .moveDown), "- c\n- [a\n- b]\n")
    XCTAssertEqual(outline("1. a\n2. [b\n3. c]\n4. d\n", .indent), "1. a\n   1. [b\n   2. c]\n2. d\n")
  }

  func testASelectionAcrossLevelsActsOnTheOutermostItems() {
    XCTAssertEqual(outline("- a\n- [b\n  - c]\n- d\n", .indent), "- a\n  - [b\n    - c]\n- d\n")
    XCTAssertEqual(outline("- a\n- [b\n  - c\n- d]\n", .moveUp), "- [b\n  - c\n- d]\n- a\n")
  }

  func testASelectionOfBlocksMovesThemTogether() {
    XCTAssertEqual(outline("One\n\n[Two\n\nThree]\n\nFour\n", .moveDown), "One\n\nFour\n\n[Two\n\nThree]\n")
  }

  func testASelectionThatStartsAtTheFirstItemCannotIndent() {
    XCTAssertEqual(outline("- [a\n- b]\n", .indent), "nothing")
  }

  func testOneKeyIsOneUndoStepAndTypingAfterIsAnother() {
    var session = EditSession(source: "- a\n- b\n", caret: 7)
    _ = session.applyOutline(.indent)
    session.insert("x")
    session.undo()
    XCTAssertEqual(session.source, "- a\n  - b\n")
    session.undo()
    XCTAssertEqual(session.source, "- a\n- b\n")
    XCTAssertEqual(session.caret, 7)
    session.redo()
    XCTAssertEqual(session.source, "- a\n  - b\n")
    XCTAssertEqual(session.caret, 9)
  }

  func testAKeyThatDoesNothingLeavesNoUndoStepAndNoRevision() {
    var session = EditSession(source: "- a\n- b\n", caret: 3)
    let revision = session.revision
    XCTAssertEqual(session.applyOutline(.indent), .nothing)
    XCTAssertEqual(session.revision, revision)
    XCTAssertFalse(session.isDirty)
  }
}
