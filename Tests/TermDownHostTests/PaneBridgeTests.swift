import Foundation
import TermDownCore
import XCTest

@testable import TermDownHost

/// An agent that connected to its pane's bridge before any preview existed is introduced to each preview the pane
/// opens, and gets what is selected there, without `/ide`.
final class PaneBridgeTests: XCTestCase {
  func testAnAgentOnTheBridgeIsPairedWithPreviewsOpenedLater() async throws {
    let config = FileManager.default.temporaryDirectory.appendingPathComponent("bridge-\(UUID().uuidString)")
    setenv("CLAUDE_CONFIG_DIR", config.path, 1)
    defer { unsetenv("CLAUDE_CONFIG_DIR") }
    try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
    // A process whose environment names the pane, as Claude Code's does. The copy is signed so its environment reads.
    let sleep = config.appendingPathComponent("agent")
    try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: sleep)
    let sign = Process()
    sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
    sign.arguments = ["-f", "-s", "-", sleep.path]
    sign.standardError = FileHandle.nullDevice
    try sign.run()
    sign.waitUntilExit()
    let agent = Process()
    agent.executableURL = sleep
    agent.arguments = ["30"]
    agent.environment = ["REX_BLOCK": "block:pane", "REX_SESSION": "session:test"]
    try agent.run()
    defer { agent.terminate() }
    let pid = agent.processIdentifier

    let directory = config.appendingPathComponent("ide")
    let bridge = PaneBridge(pane: "block:pane", session: "session:test", workspaceFolders: ["/tmp/vault"])
    bridge.start()
    defer { bridge.stop() }
    func wait(_ what: String, _ condition: () -> Bool) async throws {
      for _ in 0..<100 {
        if condition() { return }
        try await Task.sleep(nanoseconds: 50_000_000)
      }
      XCTFail("timed out waiting for \(what)")
    }
    var lock: ViewerLock?
    try await wait("the bridge's lock") {
      lock = ViewerLocks.read(directory).first { $0.isPaneBridge }
      return lock != nil
    }
    let bridgeLock = try XCTUnwrap(lock)
    XCTAssertEqual(bridgeLock.opener, "block:pane")
    XCTAssertNil(ViewerLocks.pick(ViewerLocks.read(directory), pane: "block:pane", session: nil, file: nil))

    // Claude Code, started by `termdown claude` with the bridge's port, connects before any preview is open.
    var request = URLRequest(url: URL(string: "ws://127.0.0.1:\(bridgeLock.port)")!)
    request.setValue(try XCTUnwrap(bridgeLock.authToken), forHTTPHeaderField: "x-claude-code-ide-authorization")
    let socket = URLSession.shared.webSocketTask(with: request)
    socket.resume()
    try await socket.send(.string(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#))
    _ = try await socket.receive()
    try await socket.send(.string(#"{"jsonrpc":"2.0","method":"ide_connected","params":{"pid":\#(pid)}}"#))
    try await wait("the bridge to know its agent") { bridge.agentPID == pid }

    func viewer(_ name: String) -> IDEBridge {
      IDEBridge(
        workspaceFolders: ["/tmp/vault"], file: URL(fileURLWithPath: "/tmp/vault/\(name)"), pairing: .opener,
        rex: IDEBridge.RexPlacement(session: "session:test", block: "block:\(name)", opener: "block:pane"))
    }
    func selection(_ text: String, in name: String) -> IDESelection {
      IDESelection(filePath: "/tmp/vault/\(name)", text: text, startLine: 1, startCharacter: 0, endLine: 1, endCharacter: 4)
    }
    func pushed() async throws -> [String: Any] {
      guard case .string(let text) = try await socket.receive(),
        let json = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
      else { throw URLError(.cannotParseResponse) }
      XCTAssertEqual(json["method"] as? String, "selection_changed")
      return try XCTUnwrap(json["params"] as? [String: Any])
    }

    // The pane opens a preview: the bridge introduces the agent, so the preview pairs with it and can review with it.
    let plan = viewer("plan.md")
    plan.start()
    defer { plan.stop() }
    try await wait("the preview to meet the agent") { plan.agentState().agents.contains { $0.pid == pid } }
    XCTAssertEqual(plan.reviewAgent?.pid, pid, "a review goes to the agent itself, found by its own process")
    XCTAssertEqual(plan.reviewAgent?.block, "block:pane")
    plan.update(selection("plan", in: "plan.md"))
    let first = try await pushed()
    XCTAssertEqual(first["text"] as? String, "plan")
    XCTAssertEqual(first["filePath"] as? String, "/tmp/vault/plan.md")

    // A second preview from the same pane is joined too; a preview another pane opened is left alone.
    let notes = viewer("notes.md")
    notes.start()
    defer { notes.stop() }
    let foreign = IDEBridge(
      workspaceFolders: ["/tmp/vault"], file: URL(fileURLWithPath: "/tmp/vault/other.md"),
      rex: IDEBridge.RexPlacement(session: "session:test", opener: "block:elsewhere"))
    foreign.start()
    defer { foreign.stop() }
    try await wait("the second preview to meet the agent") { notes.agentState().agents.contains { $0.pid == pid } }
    notes.update(selection("note", in: "notes.md"))
    let second = try await pushed()
    XCTAssertEqual(second["filePath"] as? String, "/tmp/vault/notes.md")
    XCTAssertTrue(foreign.agentState().agents.isEmpty)

    // The agent leaves: the previews stop counting it as connected.
    socket.cancel(with: .goingAway, reason: nil)
    try await wait("the previews to lose the agent") {
      plan.agentState().agents.isEmpty && notes.agentState().agents.isEmpty
    }
  }
}
