import XCTest

@testable import TermDownCore

final class AgentPaneScanTests: XCTestCase {
  func fixture(_ name: String) throws -> Data {
    let url = try XCTUnwrap(Bundle.module.resourceURL).appendingPathComponent("Fixtures/agent-scan/\(name)")
    return try Data(contentsOf: url)
  }

  func testAgentNamesComeFromTheLastPathComponent() {
    XCTAssertEqual(AgentPaneScan.agentName("/opt/bin/Codex"), "codex")
    XCTAssertEqual(AgentPaneScan.agentName("codex.js"), "codex")
    XCTAssertEqual(AgentPaneScan.agentName("gemini.mjs"), "gemini")
    XCTAssertEqual(AgentPaneScan.agentName("cursor-agent"), "cursor-agent")
    XCTAssertEqual(AgentPaneScan.agentName("claude.exe"), "claude")
    XCTAssertNil(AgentPaneScan.agentName("/bin/zsh"))
    XCTAssertNil(AgentPaneScan.agentName("pipx"), "a whole name, not a prefix")
    XCTAssertNil(AgentPaneScan.agentName("/Users/sample/claude/notes.md"))
  }

  func testTheForegroundScriptNamesANodeAgent() throws {
    XCTAssertEqual(AgentPaneScan.agent(processJSON: try fixture("process-codex-node.json")), "codex")
  }

  func testArgv0NamesANativeAgentWhoseBinaryIsAVersion() throws {
    XCTAssertEqual(AgentPaneScan.agent(processJSON: try fixture("process-claude-native.json")), "claude")
  }

  func testTheStartedProcessCountsWhenAToolRunsInTheForeground() throws {
    XCTAssertEqual(AgentPaneScan.agent(processJSON: try fixture("process-aider-tool.json")), "aider")
  }

  func testAShellIsNoAgent() throws {
    XCTAssertNil(AgentPaneScan.agent(processJSON: try fixture("process-shell.json")))
    XCTAssertNil(AgentPaneScan.agent(processJSON: Data("not json".utf8)))
  }

  func testOnlyTerminalPanesAreListed() throws {
    let panes = try XCTUnwrap(AgentPaneScan.terminalPanes(blockListJSON: fixture("block-ls.json")))
    XCTAssertEqual(panes.map(\.block), ["block:preview", "block:shell", "block:codex", "block:claude"])
    XCTAssertEqual(panes.map(\.window), ["window:one", "window:one", "window:one", "window:two"])
  }

  func testTheFocusedPaneIsTheActiveWindows() throws {
    XCTAssertEqual(AgentPaneScan.focusedPane(sessionJSON: try fixture("session-inspect.json")), "block:claude")
  }

  func testFocusedThenSameWindowThenFirst() {
    let codex = ScannedAgentPane(block: "block:codex", window: "window:one", command: "codex")
    let claude = ScannedAgentPane(block: "block:claude", window: "window:two", command: "claude")
    XCTAssertEqual(AgentPaneScan.best([codex, claude], focused: "block:claude", window: "window:one"), claude)
    XCTAssertEqual(AgentPaneScan.best([claude, codex], focused: "block:shell", window: "window:one"), codex)
    XCTAssertEqual(AgentPaneScan.best([claude, codex], focused: nil, window: nil), claude)
    XCTAssertNil(AgentPaneScan.best([], focused: nil, window: nil))
  }

  /// A fake `rex`: replies by the joined arguments, and records each call.
  final class FakeRex {
    var replies: [String: Data] = [:]
    var calls: [[String]] = []

    func run(_ arguments: [String]) -> (status: Int32, stdout: Data, stderr: Data)? {
      calls.append(arguments)
      guard let data = replies[arguments.joined(separator: " ")] else { return (1, Data(), Data("no such".utf8)) }
      return (0, data, Data())
    }
  }

  func rex(withClaude: Bool = true) throws -> FakeRex {
    let rex = FakeRex()
    rex.replies["block ls -s session:1 --json --short=false"] = try fixture("block-ls.json")
    rex.replies["session inspect session:1 --json"] = try fixture("session-inspect.json")
    rex.replies["block call -s session:1 -b block:shell process"] = try fixture("process-shell.json")
    rex.replies["block call -s session:1 -b block:codex process"] = try fixture("process-codex-node.json")
    if withClaude {
      rex.replies["block call -s session:1 -b block:claude process"] = try fixture("process-claude-native.json")
    }
    return rex
  }

  func testScanPrefersTheFocusedAgentAndSkipsTheViewerAndNonTerminals() throws {
    let rex = try rex()
    let found = AgentPaneScan.find(session: "session:1", ownBlock: "block:preview", run: rex.run)
    XCTAssertEqual(found, ScannedAgentPane(block: "block:claude", window: "window:two", command: "claude"))
    let asked = rex.calls.filter { $0.prefix(2) == ["block", "call"] }.map { $0[5] }
    XCTAssertEqual(asked, ["block:shell", "block:codex", "block:claude"], "never the viewer's own pane or a browser")
  }

  func testAPaneRexCannotDescribeIsSkipped() throws {
    let rex = try rex(withClaude: false)
    let found = AgentPaneScan.find(session: "session:1", ownBlock: "block:preview", run: rex.run)
    XCTAssertEqual(found?.block, "block:codex")
    XCTAssertFalse(rex.calls.contains { $0.first == "session" }, "one agent needs no focus lookup")
  }

  func testNoListingOrNoAgentFindsNothing() throws {
    XCTAssertNil(AgentPaneScan.find(session: "session:1", ownBlock: nil, run: FakeRex().run))
    let rex = try rex()
    rex.replies["block call -s session:1 -b block:codex process"] = try fixture("process-shell.json")
    rex.replies["block call -s session:1 -b block:claude process"] = try fixture("process-shell.json")
    XCTAssertNil(AgentPaneScan.find(session: "session:1", ownBlock: "block:preview", run: rex.run))
  }

  func testFixturesNameNoRealHome() throws {
    for name in [
      "process-shell.json", "process-codex-node.json", "process-claude-native.json", "process-aider-tool.json",
    ] {
      let text = String(decoding: try fixture(name), as: UTF8.self)
      XCTAssertFalse(text.range(of: #"/Users/(?!sample\b)"#, options: .regularExpression) != nil, name)
    }
  }
}
