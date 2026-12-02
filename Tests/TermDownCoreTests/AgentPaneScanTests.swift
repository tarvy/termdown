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

  func testAPythonAgentCountsByItsScript() throws {
    XCTAssertEqual(AgentPaneScan.agent(processJSON: try fixture("process-aider.json")), "aider")
  }

  /// An agent that started a program (git here; a pager, an editor or a REPL alike) has given it the keyboard, so the
  /// pane is not an agent prompt until the program ends.
  func testAnAgentOnlyAsTheStartedProcessOrAnAncestorDoesNotCount() throws {
    XCTAssertNil(AgentPaneScan.agent(processJSON: try fixture("process-aider-tool.json")))
  }

  func testASharedNameNeedsTheAgentsPackage() throws {
    let npm = ["/opt/homebrew/bin/amp": "/opt/homebrew/lib/node_modules/@sourcegraph/amp/dist/main.js"]
    let resolve: (String) -> String = { npm[$0] ?? $0 }
    XCTAssertNil(
      AgentPaneScan.agent(processJSON: try fixture("process-amp-editor.json"), resolve: resolve), "the editor")
    XCTAssertEqual(AgentPaneScan.agent(processJSON: try fixture("process-amp-agent.json"), resolve: resolve), "amp")
    XCTAssertNil(
      AgentPaneScan.agent(processJSON: try fixture("process-amp-agent.json"), resolve: { $0 }),
      "a bare name is not enough")
    XCTAssertNil(AgentPaneScan.agentName("goose"))
    XCTAssertNil(AgentPaneScan.agentName("windsurf"))
    XCTAssertNil(AgentPaneScan.agentName("pi"), "pi counts only by its package")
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

    var timeouts: [TimeInterval] = []
    /// Seconds each call takes on the fake clock.
    var cost: TimeInterval = 0
    var now: TimeInterval = 100

    func run(_ arguments: [String], timeout: TimeInterval) -> (status: Int32, stdout: Data, stderr: Data)? {
      calls.append(arguments)
      timeouts.append(timeout)
      now += cost
      guard let data = replies[arguments.joined(separator: " ")] else { return (1, Data(), Data("no such".utf8)) }
      return (0, data, Data())
    }
  }

  func scan(_ rex: FakeRex, own: String? = "block:preview") -> ScannedAgentPane? {
    AgentPaneScan.find(session: "session:1", ownBlock: own, clock: { rex.now }, resolve: { $0 }, run: rex.run)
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
    let found = scan(rex)
    XCTAssertEqual(found, ScannedAgentPane(block: "block:claude", window: "window:two", command: "claude"))
    let asked = rex.calls.filter { $0.prefix(2) == ["block", "call"] }.map { $0[5] }
    XCTAssertEqual(asked, ["block:shell", "block:codex", "block:claude"], "never the viewer's own pane or a browser")
  }

  func testAPaneRexCannotDescribeIsSkipped() throws {
    let rex = try rex(withClaude: false)
    let found = scan(rex)
    XCTAssertEqual(found?.block, "block:codex")
    XCTAssertFalse(rex.calls.contains { $0.first == "session" }, "one agent needs no focus lookup")
  }

  func testNoListingOrNoAgentFindsNothing() throws {
    XCTAssertNil(scan(FakeRex(), own: nil))
    let rex = try rex()
    rex.replies["block call -s session:1 -b block:codex process"] = try fixture("process-shell.json")
    rex.replies["block call -s session:1 -b block:claude process"] = try fixture("process-shell.json")
    XCTAssertNil(scan(rex))
  }

  func testEachCallGetsASecondAndTheScanStopsWhenItsBudgetRunsOut() throws {
    let rex = try rex()
    XCTAssertNotNil(scan(rex))
    XCTAssertEqual(Set(rex.timeouts), [AgentPaneScan.callTimeout])

    let slow = try self.rex()
    slow.cost = 1.45
    XCTAssertEqual(scan(slow)?.block, "block:codex", "the budget ran out before the focused agent's pane was asked")
    XCTAssertEqual(slow.calls.count, 3, "the list and two panes fit in the 3s budget; nothing after them")
    XCTAssertEqual(slow.timeouts.last ?? 0, 0.1, accuracy: 0.001, "the last call gets only what is left")
  }

  func testFixturesNameNoRealHome() throws {
    for name in [
      "process-shell.json", "process-codex-node.json", "process-claude-native.json", "process-aider-tool.json",
      "process-aider.json", "process-amp-editor.json", "process-amp-agent.json",
    ] {
      let text = String(decoding: try fixture(name), as: UTF8.self)
      XCTAssertFalse(text.range(of: #"/Users/(?!sample\b)"#, options: .regularExpression) != nil, name)
    }
  }
}
