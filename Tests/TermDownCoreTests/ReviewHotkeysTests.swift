import XCTest

@testable import TermDownCore

final class ReviewHotkeysTests: XCTestCase {
  func testTheBundledSetHasNineKeysInOrder() {
    let hotkeys = ReviewHotkeys.load()
    XCTAssertEqual(hotkeys.map(\.key), (1...9).map(String.init))
    XCTAssertEqual(
      hotkeys.map(\.type),
      ["delete", "awkward", "cringe", "shorten", "mannered", "expand", "source", "overstated", "note"])
    XCTAssertEqual(hotkeys.last?.prompt, "Instruction for this passage:")
    XCTAssertNil(hotkeys.first?.prompt)
  }

  func testEveryHotkeyTellsTheAgentWhatToDo() {
    for hotkey in ReviewHotkeys.load() {
      XCTAssertFalse(hotkey.apply?.isEmpty ?? true, "\(hotkey.type) has no apply line")
    }
  }

  func testKeyFiveMarksManneredProse() throws {
    let hotkey = try XCTUnwrap(ReviewHotkeys.load().first { $0.key == "5" })
    XCTAssertEqual(hotkey.type, "mannered")
    XCTAssertEqual(hotkey.label, "Mannered")
    XCTAssertEqual(hotkey.hint, "AI-mannered prose: say it plainly")
    XCTAssertEqual(hotkey.color, "#6d28d9")
  }

  func testSkillsAreNamedOnlyAsOptional() throws {
    let hotkeys = ReviewHotkeys.load()
    let cringe = try XCTUnwrap(hotkeys.first { $0.type == "cringe" }?.apply)
    let mannered = try XCTUnwrap(hotkeys.first { $0.type == "mannered" }?.apply)
    XCTAssertTrue(cringe.contains("`de-cringe-writing`"))
    XCTAssertTrue(mannered.contains("`humanizer`"))
    XCTAssertTrue(mannered.contains("`elements-of-style:writing-clearly-and-concisely`"))
    for apply in [cringe, mannered] {
      XCTAssertTrue(apply.contains("is installed") || apply.contains("are installed"))
      XCTAssertTrue(apply.contains("Otherwise"), "works without the skill")
      XCTAssertFalse(apply.contains("\u{2014}"))
    }
    XCTAssertTrue(mannered.contains("change only the highlighted"))
  }

  func testASkillBackedKeyStaysInsideTheHighlight() throws {
    for type in ["cringe", "mannered"] {
      let apply = try XCTUnwrap(ReviewHotkeys.load().first { $0.type == type }?.apply)
      XCTAssertTrue(apply.contains("change only the highlighted `text`"), type)
    }
  }

  func testKeyFiveUsesWhicheverOfItsSkillsIsInstalled() throws {
    let apply = try XCTUnwrap(ReviewHotkeys.load().first { $0.type == "mannered" }?.apply)
    XCTAssertTrue(apply.contains("whichever"))
    XCTAssertFalse(apply.contains("run both"))
  }

  func testNothingOutsideThisRepositorySuppliesTheSet() throws {
    let source = try String(
      contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../Sources/TermDownCore/ReviewHotkeys.swift"), encoding: .utf8)
    XCTAssertFalse(source.contains("installed_plugins"))
  }

  func testParseReadsAnExplicitFile() throws {
    let json = ##"{"hotkeys": [{"key": "1", "type": "delete", "label": "Cut", "hint": "h", "color": "#000000", "apply": "x"}]}"##
    XCTAssertEqual(try ReviewHotkeys.parse(Data(json.utf8)).map(\.label), ["Cut"])
  }

  func testSpeedyTextsCoverTheTypesWhoseNameIsNotEnough() throws {
    let hotkeys = ReviewHotkeys.load()
    let speedy = Dictionary(uniqueKeysWithValues: hotkeys.map { ($0.type, $0.speedy) })
    XCTAssertEqual(speedy["delete"], .some(nil))
    XCTAssertEqual(speedy["note"], .some(nil))
    XCTAssertEqual(speedy["awkward"], "rephrase it so it reads cleanly, same meaning.")
    for type in ["awkward", "cringe", "shorten", "mannered", "expand", "source", "overstated"] {
      let text = try XCTUnwrap(speedy[type] ?? nil, type)
      XCTAssertFalse(text.contains("\u{2014}"), type)
      XCTAssertLessThan(text.count, 140, "one short line: \(type)")
    }
  }
}
