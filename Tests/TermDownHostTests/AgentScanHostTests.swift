import Foundation
import TermDownCore
import XCTest

@testable import TermDownHost
@testable import TermDownInteraction

/// `a` with no paired agent and no opener finds an agent pane by what runs in it, instead of copying to the clipboard.
@MainActor
final class AgentScanHostTests: XCTestCase {
  let request = AgentRequest(startLine: 1, endLine: 1, quote: "Title")

  func scanReplies(_ fixture: EditorFixture) throws {
    let session = EditorFixture.session
    let runner = fixture.runner
    runner.reply(
      to: "block ls -s \(session) --json --short=false", (0, try rexFixture("agent-scan/block-ls.json"), Data()))
    runner.reply(
      to: "session inspect \(session) --json", (0, try rexFixture("agent-scan/session-inspect.json"), Data()))
    for (block, file) in [("block:shell", "process-shell"), ("block:codex", "process-codex-node")] {
      runner.reply(
        to: "block call -s \(session) -b \(block) process", (0, try rexFixture("agent-scan/\(file).json"), Data()))
    }
    runner.reply(to: "block call -s \(session) -b block:claude process", (1, Data(), Data("gone".utf8)))
  }

  func testAskWithNothingPairedPastesIntoAScannedAgentPaneOffTheMainThread() throws {
    let fixture = try EditorFixture()
    try scanReplies(fixture)
    fixture.host.perform(.askAgent(request))
    XCTAssertEqual(fixture.status, ViewerHost.lookingForAgentMessage)
    spin(until: { fixture.status?.hasPrefix("Added to") == true || fixture.status?.hasPrefix("No agent") == true })

    XCTAssertEqual(fixture.status, "Added to codex's prompt")
    let send = try XCTUnwrap(fixture.runner.rexCalls.first { $0.first == "send" })
    XCTAssertEqual(Array(send.prefix(5)), ["send", "-b", "block:codex", "-s", EditorFixture.session])
    XCTAssertTrue(send.last?.contains("In @\(fixture.file.path) line 1") == true)
    let scan = fixture.runner.calls.filter { ["block", "session"].contains($0.arguments.first) }
    XCTAssertFalse(scan.isEmpty)
    XCTAssertFalse(scan.contains { $0.onMainThread }, "the scan never blocks the UI")
    XCTAssertTrue(fixture.hostFixture.pasteboard.writes.isEmpty)
  }

  /// Holds the scan at its first Rex call until `release` is signalled.
  func holdScan(_ fixture: EditorFixture) -> (started: DispatchSemaphore, release: DispatchSemaphore) {
    let started = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    fixture.runner.onCall = { arguments in
      guard arguments.prefix(2) == ["block", "ls"] else { return }
      started.signal()
      release.wait()
    }
    return (started, release)
  }

  func testAnotherAskWhileTheScanRunsIsIgnored() throws {
    let fixture = try EditorFixture()
    try scanReplies(fixture)
    let (started, release) = holdScan(fixture)
    fixture.host.perform(.askAgent(request))
    XCTAssertEqual(started.wait(timeout: .now() + 5), .success)
    fixture.host.perform(.askAgent(request))
    XCTAssertEqual(fixture.status, ViewerHost.lookingForAgentMessage)
    release.signal()
    spin(until: { fixture.status?.hasPrefix("Added to") == true })
    spin(0.1)

    XCTAssertEqual(fixture.runner.rexCalls.filter { $0.prefix(2) == ["block", "ls"] }.count, 1)
    XCTAssertEqual(fixture.runner.rexCalls.filter { $0.first == "send" }.count, 1)
  }

  func testAnAgentThatPairsDuringTheScanGetsTheQuestion() throws {
    let fixture = try EditorFixture()
    try scanReplies(fixture)
    let (started, release) = holdScan(fixture)
    fixture.host.perform(.askAgent(request))
    XCTAssertEqual(started.wait(timeout: .now() + 5), .success)
    let ide = IDEBridge(workspaceFolders: [], file: fixture.file)
    ide.standIns = [ConnectedAgent(id: 1, block: "block:paired")]
    fixture.host.ide = ide
    release.signal()
    spin(until: { fixture.status?.hasPrefix("Added to") == true })

    XCTAssertEqual(fixture.status, "Added to the agent's prompt")
    let sends = fixture.runner.rexCalls.filter { $0.first == "send" }
    XCTAssertEqual(sends.map { $0[2] }, ["block:paired"])
  }

  func testAskWithNoAgentPaneFallsBackToTheClipboard() throws {
    let fixture = try EditorFixture()
    try scanReplies(fixture)
    fixture.runner.reply(
      to: "block call -s \(EditorFixture.session) -b block:codex process",
      (0, try rexFixture("agent-scan/process-shell.json"), Data()))
    fixture.host.perform(.askAgent(request))
    spin(until: { fixture.status?.hasPrefix("No agent") == true })

    XCTAssertEqual(fixture.status, "No agent pane; copied the reference to the clipboard")
    XCTAssertFalse(fixture.runner.rexCalls.contains { $0.first == "send" })
    XCTAssertEqual(fixture.hostFixture.pasteboard.writes.count, 1)
  }

  func testAnOpenerIsUsedAsBeforeWithoutAScan() throws {
    let fixture = try EditorFixture(opener: "block:opener")
    try scanReplies(fixture)
    fixture.host.perform(.askAgent(request))

    XCTAssertEqual(fixture.status, "Added to the agent's prompt")
    XCTAssertEqual(fixture.runner.rexCalls.first { $0.first == "send" }?[2], "block:opener")
    XCTAssertFalse(fixture.runner.rexCalls.contains { $0.prefix(2) == ["block", "call"] })
  }
}
