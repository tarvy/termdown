import CoreGraphics
import Foundation
import TermDownCore
import TermDownLayout
import XCTest

@testable import TermDownInteraction

final class TaskToggleInteractionTests: XCTestCase {
  private let path = "/docs/guide.md"
  private let text = "# Plan\n\n- [ ] write it\n- [x] test it\n> - [ ] quoted\n"

  private func boxes(_ h: Harness) -> [TargetArea] {
    h.layout.targets.filter { if case .task = $0.target { true } else { false } }
  }

  private func center(_ area: TargetArea) -> CGPoint { CGPoint(x: area.rect.midX, y: area.rect.midY) }

  private func checked(_ h: Harness) -> [Bool] {
    boxes(h).map { if case .task(_, let checked, _) = $0.target { checked } else { false } }
  }

  func testAClickOnABoxTicksItInTheFileAndTheReloadShowsIt() {
    var h = Harness(text, path: path)
    XCTAssertEqual(checked(h), [false, true, false])
    let effects = h.click(center(boxes(h)[0]))
    XCTAssertEqual(h.toggles.count, 1)
    XCTAssertTrue(effects.contains { if case .toggleTask = $0 { true } else { false } })
    XCTAssertEqual(h.system.files[path], "# Plan\n\n- [x] write it\n- [x] test it\n> - [ ] quoted\n")
    XCTAssertEqual(h.model.source, h.system.files[path])
    XCTAssertEqual(checked(h), [true, true, false], "the watcher's reload draws the new state")
    XCTAssertNil(h.model.edit, "a click on a box does not start editing")
  }

  func testClickingAgainClearsItAndAQuotedBoxToggles() {
    var h = Harness(text, path: path)
    h.click(center(boxes(h)[1]))
    XCTAssertEqual(h.system.files[path], "# Plan\n\n- [ ] write it\n- [ ] test it\n> - [ ] quoted\n")
    h.click(center(boxes(h)[1]))
    XCTAssertEqual(h.system.files[path], text)
    h.click(center(boxes(h)[2]))
    XCTAssertEqual(h.system.files[path], "# Plan\n\n- [ ] write it\n- [x] test it\n> - [x] quoted\n")
  }

  func testAFileChangedOnTheSameLineIsLeftAloneWithANotice() {
    var h = Harness(text, path: path)
    // Someone is typing in an editor beside the preview; the watcher has not reported it yet.
    h.system.files[path] = "# Plan\n\n- [ ] write it all\n- [x] test it\n> - [ ] quoted\n"
    h.click(center(boxes(h)[0]))
    XCTAssertEqual(h.toggles.count, 0)
    XCTAssertEqual(h.system.files[path], "# Plan\n\n- [ ] write it all\n- [x] test it\n> - [ ] quoted\n")
    XCTAssertEqual(h.model.status.message?.text, ViewerInteraction.taskChangedMessage)
  }

  func testAFileChangedElsewhereStillToggles() {
    var h = Harness(text, path: path)
    h.system.files[path] = "# Plan, renamed\n\n- [ ] write it\n- [x] test it\n> - [ ] quoted\nnew line"
    h.click(center(boxes(h)[0]))
    XCTAssertEqual(h.system.files[path], "# Plan, renamed\n\n- [x] write it\n- [x] test it\n> - [ ] quoted\nnew line")
  }

  func testTheBoxHasThePointerShape() {
    var h = Harness(text, path: path)
    XCTAssertTrue(h.mouse(.motion, at: center(boxes(h)[0]), button: 3).contains(.pointerShape(.pointer)))
    XCTAssertTrue(h.mouse(.motion, at: h.point(of: "write"), button: 3).contains(.pointerShape(.text)))
  }

  func testTabReachesTheBoxesAndEnterTogglesWithFocusKept() {
    var h = Harness(text, path: path)
    h.key(.tab)
    guard case .task(let id) = h.model.focus else { return XCTFail("focus \(String(describing: h.model.focus))") }
    XCTAssertEqual(h.model.overlay.focus, .target(boxes(h)[0].target), "the ring is drawn round the box")
    h.key(.enter)
    XCTAssertEqual(h.system.files[path], "# Plan\n\n- [x] write it\n- [x] test it\n> - [ ] quoted\n")
    guard case .task = h.model.focus else { return XCTFail("focus lost on reload") }
    XCTAssertEqual(h.model.overlay.focus, .target(boxes(h)[0].target), "the ring follows the redrawn box")
    h.key(.enter)
    XCTAssertEqual(h.system.files[path], text, "Enter again clears it")
    h.key(.tab)
    h.key(.tab)
    guard case .task(let third) = h.model.focus else { return XCTFail("focus") }
    XCTAssertNotEqual(third, id)
    h.key(.enter)
    XCTAssertEqual(h.system.files[path], "# Plan\n\n- [ ] write it\n- [x] test it\n> - [x] quoted\n")
  }

  func testARemotePreviewLeavesBoxesAsTheyAreAndSaysWhy() {
    var h = Harness(text, path: path)
    h.model.remote = RemoteOrigin(host: "build-host", path: "/h/p/plan.md")
    XCTAssertFalse(h.mouse(.motion, at: center(boxes(h)[0]), button: 3).contains(.pointerShape(.pointer)))
    h.click(center(boxes(h)[0]))
    XCTAssertEqual(h.toggles.count, 0)
    XCTAssertEqual(h.system.files[path], text)
    XCTAssertEqual(h.model.status.message?.text, ViewerInteraction.remoteEditMessage("build-host"))
    h.key(.tab)
    if case .task = h.model.focus { XCTFail("a remote preview's boxes take no focus") }
  }

  func testWhileEditingAClickOnABoxIsAClickInTheText() {
    var h = Harness(text, path: path)
    h.key(.char("i"))
    XCTAssertNotNil(h.model.edit)
    if let area = boxes(h).first { h.click(center(area)) }
    XCTAssertEqual(h.toggles.count, 0)
    XCTAssertNotNil(h.model.edit)
  }

  func testRefusedWhileAnEditorSyncsTheFileOrItCannotBeEdited() {
    var h = Harness(text, path: path)
    h.model.setEditRefusal("guide.md is not UTF-8; editing in place is off")
    h.click(center(boxes(h)[0]))
    XCTAssertEqual(h.toggles.count, 0)
    XCTAssertEqual(h.model.status.message?.text, "guide.md is not UTF-8; editing in place is off")
    h.model.setEditRefusal(nil)
    h.model.editorLink = EditorLink(name: "nvim", syncsLive: true, followsShownFile: true)
    h.click(center(boxes(h)[0]))
    XCTAssertEqual(h.toggles.count, 0)
    XCTAssertEqual(h.model.status.message?.text, ViewerInteraction.liveSyncTaskMessage)
  }

  func testATickedBoxIsTheReviewersOwnEdit() {
    var h = Harness(text, path: path)
    h.model.review.isOn = true
    h.model.review.snapshot = text
    h.click(center(boxes(h)[0]))
    XCTAssertEqual(h.model.review.snapshot, text, "the manual-edits diff still holds the tick")
    // Another writer's change moves the snapshot, as before.
    let other = "# Plan\n\n- [x] write it\n- [x] test it\n> - [ ] quoted\nagent line\n"
    h.reload(other)
    XCTAssertEqual(h.model.review.snapshot, text + "agent line\n")
  }
}
