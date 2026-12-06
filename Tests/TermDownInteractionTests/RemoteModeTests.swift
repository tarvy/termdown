import XCTest

@testable import TermDownCore
@testable import TermDownInteraction

final class RemoteModeTests: XCTestCase {
  func remote() -> Harness {
    var h = Harness(
      "Text [other](other.md) and [web](https://example.net) and [top](#top).\n", path: "/m/root/h/p/plan.md",
      files: ["/m/root/h/p/other.md": "x"])
    h.model.remote = RemoteOrigin(host: "build-host", path: "/h/p/plan.md")
    return h
  }

  func testOutOfScopeKeysExplainThemselves() {
    let host = "build-host"
    let edit = ViewerInteraction.remoteEditMessage(host)
    let review = ViewerInteraction.remoteReviewMessage(host)
    let agent = ViewerInteraction.remoteAgentMessage(host)
    let cases: [(Key, String)] = [
      (.char("e"), edit), (.char("E"), edit), (.char(","), edit), (.char("i"), edit),
      (.char("m"), review), (.char("M"), review), (.char("s"), review), (.char("w"), review), (.char("3"), review),
      (.char("a"), agent), (.command("l"), agent), (.char("A"), agent),
      (.char("D"), ViewerInteraction.remoteChangesMessage(host)),
    ]
    for (key, message) in cases {
      var h = remote()
      let effects = h.key(key)
      XCTAssertFalse(
        effects.contains {
          switch $0 {
          case .edit, .openAgentPicker, .askAgent, .openEditorPicker: true
          default: false
          }
        }, "\(key)")
      XCTAssertFalse(h.model.review.isOn, "\(key)")
      XCTAssertEqual(h.model.status.message?.text, message, "\(key)")
    }
  }

  func testAClickOnTextDoesNotEditTheMirrorCopy() {
    var h = remote()
    let effects = h.click(h.point(of: "Text", at: 0.2))
    XCTAssertFalse(h.model.isEditing)
    XCTAssertFalse(effects.contains { if case .edit = $0 { true } else { false } })
    XCTAssertNotEqual(h.model.status.message?.text, "Editing: Esc to finish")
  }

  func testEveryRouteIntoEditingIsRefused() {
    var h = remote()
    h.run(h.model.beginEditing(at: h.now))
    XCTAssertFalse(h.model.isEditing)
    XCTAssertEqual(h.model.status.message?.text, ViewerInteraction.remoteEditMessage("build-host"))
  }

  func testReviewCannotStartFromOutsideTheKeys() {
    var h = remote()
    h.run(h.model.startReview(at: h.now))
    XCTAssertFalse(h.model.review.isOn)
    XCTAssertEqual(h.model.status.message?.text, ViewerInteraction.remoteReviewMessage("build-host"))
  }

  /// A `termdown review --speedy` style asked of a remote preview is dropped with the review it asked for.
  func testASpeedyReviewRequestIsDroppedWithTheReview() {
    var h = remote()
    h.model.reviewStyleRequest = .speedy
    h.run(h.model.startReview(at: h.now))
    XCTAssertFalse(h.model.review.isOn)
    XCTAssertNil(h.model.reviewStyleRequest)
    XCTAssertEqual(h.model.status.message?.text, ViewerInteraction.remoteReviewMessage("build-host"))
  }

  /// Clearing a notice takes back only that notice; a later message stays.
  func testClearingANoticeLeavesALaterMessage() {
    var h = remote()
    h.run(h.model.show("plan.md was deleted on build-host; showing the last copy", kind: .info, at: h.now))
    h.key(.char("p"))
    XCTAssertTrue(h.model.clearMessage("plan.md was deleted on build-host; showing the last copy").isEmpty)
    XCTAssertEqual(h.model.status.message?.text, "Copied build-host:/h/p/plan.md")
    XCTAssertEqual(h.model.clearMessage("Copied build-host:/h/p/plan.md"), [.redrawStatusBar])
    XCTAssertNil(h.model.status.message)
  }

  func testReviewMessageComesFromRemoteOrigin() {
    XCTAssertEqual(ViewerInteraction.remoteReviewMessage("build-host"), RemoteOrigin.reviewNotice(host: "build-host"))
  }

  func testStatusShowsRemoteHostAndName() {
    let h = remote()
    XCTAssertEqual(h.model.status.fileName, "plan.md")
    XCTAssertEqual(h.model.status.folder, "build-host:/h/p")
  }

  func testCopyPathCopiesTheRemotePath() {
    var h = remote()
    h.key(.char("p"))
    XCTAssertEqual(h.clipboard.last, "/h/p/plan.md")
    XCTAssertEqual(h.model.status.message?.text, "Copied build-host:/h/p/plan.md")
  }

  func testLinkToAnotherMarkdownFileExplainsInsteadOfOpening() {
    var h = remote()
    h.run(h.model.follow("other.md", at: h.now))
    XCTAssertTrue(h.loads.isEmpty)
    XCTAssertEqual(h.model.status.message?.text, ViewerInteraction.remoteLinkMessage("build-host"))
    h.run(h.model.follow("https://example.net", at: h.now))
    XCTAssertEqual(h.system.opened.map(\.absoluteString), ["https://example.net"])
  }

  func testAnchorLinksStillWork() {
    var h = Harness("[Down](#end)\n\n" + longDocument(paragraphs: 30) + "\n\n## End", path: "/m/root/h/p/plan.md")
    h.model.remote = RemoteOrigin(host: "build-host", path: "/h/p/plan.md")
    h.run(h.model.follow("#end", at: h.now))
    XCTAssertNotEqual(h.model.status.message?.text, ViewerInteraction.remoteLinkMessage("build-host"))
    XCTAssertEqual(h.model.offset, h.model.snapped(h.layout.anchorPosition("end")!.y))
    XCTAssertGreaterThan(h.model.offset, 0)
  }

  func testLocalPreviewUnchanged() {
    var h = Harness("Hello\n", path: "/docs/guide.md")
    let effects = h.key(.char("e"))
    XCTAssertTrue(effects.contains { if case .edit = $0 { true } else { false } })
    XCTAssertEqual(h.model.status.fileName, "guide.md")
  }
}
