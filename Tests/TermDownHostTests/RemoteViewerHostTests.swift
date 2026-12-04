import Foundation
import TermDownCore
import XCTest

@testable import TermDownHost

@MainActor
final class RemoteViewerHostTests: XCTestCase {
  func testRemoteOriginReachesTheInteractionAndNoticeShows() throws {
    let fixture = try HostFixture("# Plan", start: false)
    let host = fixture.host
    host.remote = RemoteOrigin(host: "build-host", path: "/h/p/plan.md")
    host.start(file: fixture.file, windowSize: testPaneSize)
    host.showNotice(RemoteOrigin.reviewNotice(host: "build-host"))
    fixture.acknowledgeFrames()
    XCTAssertEqual(host.statusForTesting.message?.text, "Review isn't available for files on build-host yet")
    XCTAssertEqual(host.statusForTesting.folder?.hasPrefix("build-host:"), true)
    XCTAssertEqual(host.statusForTesting.fileName, "plan.md")
    XCTAssertEqual(host.interaction.remote, RemoteOrigin(host: "build-host", path: "/h/p/plan.md"))
  }

  func testAQueuedNoticeThenItsClearAreDeliveredInOrder() throws {
    let fixture = try HostFixture("# Plan", start: false)
    let control = ViewerControl()
    control.notice("Fetching images")
    control.notice(nil)
    fixture.host.start(file: fixture.file, windowSize: testPaneSize)
    control.attach(fixture.host)
    fixture.acknowledgeFrames()
    XCTAssertNil(fixture.host.statusForTesting.message, "the clear came after the show, so the bar ends empty")
    XCTAssertNil(fixture.host.lastNotice)
  }

  func testAQueuedNoticeShowsOnceTheHostAttaches() throws {
    let fixture = try HostFixture("# Plan", start: false)
    let control = ViewerControl()
    control.notice("Fetching images")
    fixture.host.start(file: fixture.file, windowSize: testPaneSize)
    control.attach(fixture.host)
    fixture.acknowledgeFrames()
    XCTAssertEqual(fixture.host.statusForTesting.message?.text, "Fetching images")
  }

  /// Remote mode has no editor, but the viewer's environment names the relay pane (and `REX_SERVER` its host), so
  /// an unsized relay pane is still nudged: the pane's size is asked of `rex` for the relay block.
  func testAnUnsizedRemotePaneIsNudgedWithoutAnEditor() throws {
    let directory = try TestDirectory()
    let calls = directory.url.appendingPathComponent("calls")
    let rex = try directory.write("rex", "#!/bin/sh\necho \"$@\" >> '\(calls.path)'\n")
    XCTAssertEqual(chmod(rex.path, 0o755), 0)
    let logged = LogLines()
    let fixture = try HostFixture("# Plan", start: false, log: { logged.add($0) })
    fixture.host.remote = RemoteOrigin(host: "build-host", path: "/h/p/plan.md")
    fixture.host.paneTarget = PaneNudge.Target(
      environment: ["REX_SERVER": "build-host", "REX_SESSION": "session:sample-1", "REX_BLOCK": "block:sample-1"],
      rexPath: rex.path)
    XCTAssertNil(fixture.host.editor)
    fixture.host.nudgeUnsizedPane(PaneNudge.placeholder)
    let deadline = Date().addingTimeInterval(5)
    var asked = ""
    while Date() < deadline, !asked.contains("size") {
      RunLoop.main.run(until: Date().addingTimeInterval(0.05))
      asked = (try? String(contentsOf: calls, encoding: .utf8)) ?? ""
    }
    XCTAssertEqual(asked.split(separator: "\n").first, "block call -b block:sample-1 size")
    XCTAssertFalse(logged.lines.contains { $0.contains("cannot be asked") })
  }

  func testTheNudgeTargetComesFromTheEnvironment() {
    XCTAssertEqual(
      PaneNudge.Target(
        environment: ["REX_SESSION": "session:sample-1", "REX_BLOCK": "block:sample-1"], rexPath: "rex"),
      PaneNudge.Target(rexPath: "rex", session: "session:sample-1", block: "block:sample-1"))
    XCTAssertNil(PaneNudge.Target(environment: ["REX_SESSION": "session:sample-1"], rexPath: "rex"))
    XCTAssertNil(PaneNudge.Target(environment: ["REX_SESSION": "s", "REX_BLOCK": ""], rexPath: "rex"))
    XCTAssertNil(PaneNudge.Target(environment: ["REX_SESSION": "s", "REX_BLOCK": "b"], rexPath: nil))
  }
}
