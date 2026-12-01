import XCTest

@testable import TermDownCore

/// Finding an agent's pane from what is live, not from the `REX_BLOCK` it inherited. The shapes come from a live
/// repro: Claude Code's `REX_BLOCK` named a pane Rex no longer had, while the session ran in another one.
final class AgentPaneLocatorTests: XCTestCase {
  struct Table: ProcessTable {
    var parents: [Int32: Int32] = [:]
    var terminals: [Int32: Int32] = [:]
    func parent(of pid: Int32) -> Int32? { parents[pid] }
    func terminal(of pid: Int32) -> Int32? { terminals[pid] }
  }

  static let session = "session:s"
  static let gone = "block:gone"
  static let live = "block:live"
  static let other = "block:other"

  /// A Rex session with `live` and `other` panes. `gone` is the stale `REX_BLOCK`: Rex says it is not found.
  final class Rex {
    var blocks = [AgentPaneLocatorTests.live, AgentPaneLocatorTests.other]
    var processes: [String: PaneProcesses] = [:]
    var screens: [String: String] = [:]
    var names: [Int32: String] = [:]
    var existing: Set<String> = [AgentPaneLocatorTests.live, AgentPaneLocatorTests.other]
    var processesUnknown = false
    var captured: [String] = []

    func locator(_ table: Table) -> AgentPaneLocator {
      AgentPaneLocator(
        blocks: { _ in self.blocks },
        processes: { block, _ in self.processesUnknown || !self.existing.contains(block) ? nil : self.processes[block] },
        blockState: { block, _ in self.existing.contains(block) ? .found : .notFound },
        screen: { block, _ in
          self.captured.append(block)
          return self.screens[block]
        },
        sessionName: { self.names[$0] }, table: table)
    }
  }

  func fixture(_ name: String) throws -> Data {
    let url = try XCTUnwrap(Bundle.module.resourceURL).appendingPathComponent("Fixtures/\(name)")
    return try Data(contentsOf: url)
  }

  func screen(_ name: String) throws -> String {
    String(decoding: try fixture("agent-pane/\(name).vt"), as: UTF8.self)
  }

  // MARK: An agent run in the pane

  /// The agent runs in `live` (it shares the pane's terminal), but its `REX_BLOCK` names a pane that is gone.
  func testAStaleRexBlockIsIgnoredForThePaneThatRunsTheAgent() {
    let rex = Rex()
    rex.processes = [Self.live: PaneProcesses(child: 300, foreground: 500), Self.other: PaneProcesses(child: 310)]
    let table = Table(parents: [500: 400, 400: 300, 300: 1], terminals: [500: 7, 400: 7, 300: 7, 310: 8])
    let lookup = rex.locator(table).locate(pid: 500, environmentBlock: Self.gone, sessions: [Self.session])
    XCTAssertEqual(lookup, .found(AgentPane(block: Self.live, session: Self.session, evidence: .process)))
  }

  /// An agent under a wrapper in its pane is not the foreground, but it is on the pane's terminal.
  func testTheAgentIsFoundByItsTerminalWhenItIsNotInThePanesList() {
    let rex = Rex()
    rex.processes = [Self.other: PaneProcesses(child: 310), Self.live: PaneProcesses(child: 300, foreground: 450)]
    let table = Table(parents: [500: 450, 450: 300], terminals: [500: 7, 450: 7, 300: 7, 310: 8])
    let lookup = rex.locator(table).locate(pid: 500, environmentBlock: Self.gone, sessions: [Self.session])
    XCTAssertEqual(lookup, .found(AgentPane(block: Self.live, session: Self.session, evidence: .process)))
  }

  /// `termdown review --check` from Claude Code's Bash tool: that shell has no terminal, so the caller's pane is the
  /// one on Claude Code's terminal.
  func testACallerWithNoTerminalBelongsToItsParentsPane() {
    let rex = Rex()
    rex.processes = [Self.live: PaneProcesses(child: 300, foreground: 500), Self.other: PaneProcesses(child: 310)]
    let table = Table(parents: [900: 800, 800: 500, 500: 300], terminals: [500: 7, 300: 7, 310: 8])
    let lookup = rex.locator(table).locate(pid: 900, environmentBlock: Self.gone, sessions: [Self.session])
    XCTAssertEqual(lookup, .found(AgentPane(block: Self.live, session: Self.session, evidence: .process)))
  }

  /// A live `REX_BLOCK` that runs the agent is checked first, and nothing else is read.
  func testALiveRexBlockThatRunsTheAgentIsTakenFirst() {
    let rex = Rex()
    rex.processes = [Self.live: PaneProcesses(child: 300, foreground: 500)]
    let table = Table(parents: [500: 300], terminals: [500: 7, 300: 7])
    let lookup = rex.locator(table).locate(pid: 500, environmentBlock: Self.live, sessions: [Self.session])
    XCTAssertEqual(lookup, .found(AgentPane(block: Self.live, session: Self.session, evidence: .process)))
    XCTAssertEqual(rex.captured, [])
  }

  /// A `REX_BLOCK` that exists but runs something else is never used: it would paste into another session.
  func testALiveRexBlockThatRunsSomethingElseIsNotTheAgentsPane() {
    let rex = Rex()
    rex.processes = [Self.live: PaneProcesses(child: 300), Self.other: PaneProcesses(child: 310)]
    let table = Table(parents: [500: 1], terminals: [500: 9, 300: 7, 310: 8])
    let lookup = rex.locator(table).locate(pid: 500, environmentBlock: Self.other, sessions: [Self.session])
    XCTAssertEqual(lookup, .notFound(AgentPaneMiss()))
  }

  // MARK: A Claude Code background session

  /// The live repro: the session runs as a background `claude bg-spare` (51976) on its own terminal under
  /// `bg-pty-host` (51965). Its `REX_BLOCK` is the pane that started its host, now gone. The pane that shows it runs
  /// `claude agents` (54409) and writes the session's name into the prompt box's top rule.
  func testABackgroundSessionIsFoundInThePaneThatShowsItsName() throws {
    let rex = Rex()
    let shown = try XCTUnwrap(PaneProcesses.parse(fixture("rex-block-process.json")))
    rex.processes = [Self.live: shown, Self.other: PaneProcesses(child: 310, foreground: 320)]
    rex.screens = [Self.live: try screen("idle-background-session"), Self.other: try screen("idle-placeholder")]
    rex.names = [51976: "meadows plan-build-verify rename"]
    let table = Table(
      parents: [51976: 51965, 51965: 1, 54409: 54304, 54304: 54303],
      terminals: [51976: 10, 54409: 12, 54304: 12, 54303: 12, 310: 8, 320: 8])
    let lookup = rex.locator(table).locate(pid: 51976, environmentBlock: Self.gone, sessions: [Self.session])
    XCTAssertEqual(
      lookup,
      .found(AgentPane(block: Self.live, session: Self.session, evidence: .sessionName("meadows plan-build-verify rename"))))
  }

  /// Claude Code's daemon can be a child of the pane that started it, so a background session's parents reach that
  /// pane's client. The session's own terminal stops the walk: it is not that pane's agent.
  func testADaemonStartedFromAPaneDoesNotTieItsSessionsToThatPane() throws {
    let rex = Rex()
    rex.processes = [Self.live: try XCTUnwrap(PaneProcesses.parse(fixture("rex-block-process.json")))]
    rex.blocks = [Self.live]
    let table = Table(
      parents: [19541: 19538, 19538: 19511, 19511: 54409, 54409: 54304, 54304: 54303],
      terminals: [19541: 13, 54409: 12, 54304: 12, 54303: 12])
    let lookup = rex.locator(table).locate(pid: 19541, environmentBlock: Self.live, sessions: [Self.session])
    XCTAssertEqual(lookup, .notFound(AgentPaneMiss()))
  }

  func testABackgroundSessionNoPaneShowsIsNotFoundAndSaysSo() throws {
    let rex = Rex()
    rex.processes = [Self.live: PaneProcesses(child: 300), Self.other: PaneProcesses(child: 310)]
    rex.screens = [Self.live: try screen("idle-placeholder"), Self.other: try screen("idle-placeholder")]
    rex.names = [51976: "meadows plan-build-verify rename"]
    let table = Table(parents: [51976: 51965], terminals: [51976: 10, 300: 7, 310: 8])
    let lookup = rex.locator(table).locate(pid: 51976, environmentBlock: Self.gone, sessions: [Self.session])
    let miss = AgentPaneMiss(staleBlock: Self.gone, backgroundSession: "meadows plan-build-verify rename")
    XCTAssertEqual(lookup, .notFound(miss))
    XCTAssertTrue(miss.message.hasPrefix("Can't find the agent's pane"))
    XCTAssertTrue(miss.message.contains("runs in the background"))
    XCTAssertFalse(miss.message.contains("busy"))
  }

  /// Two panes showing the same name cannot say which is the agent's.
  func testTwoPanesShowingTheNameIsNotAnAnswer() throws {
    let rex = Rex()
    rex.processes = [Self.live: PaneProcesses(child: 300), Self.other: PaneProcesses(child: 310)]
    rex.screens = [Self.live: try screen("idle-background-session"), Self.other: try screen("idle-background-session")]
    rex.names = [51976: "meadows plan-build-verify rename"]
    let table = Table(terminals: [51976: 10, 300: 7, 310: 8])
    let lookup = rex.locator(table).locate(pid: 51976, environmentBlock: nil, sessions: [Self.session])
    XCTAssertEqual(lookup, .notFound(AgentPaneMiss(backgroundSession: "meadows plan-build-verify rename")))
  }

  /// The viewer's own session is searched after the agent's.
  func testFurtherSessionsAreSearchedAfterTheAgentsOwn() {
    let rex = Rex()
    var listed: [String] = []
    rex.processes = [Self.live: PaneProcesses(child: 300)]
    let table = Table(terminals: [500: 7, 300: 7])
    var locator = rex.locator(table)
    locator.blocks = { session in
      listed.append(session)
      return session == "session:viewer" ? [Self.live] : []
    }
    let lookup = locator.locate(pid: 500, environmentBlock: Self.gone, sessions: [Self.session, "session:viewer"])
    XCTAssertEqual(lookup, .found(AgentPane(block: Self.live, session: "session:viewer", evidence: .process)))
    XCTAssertEqual(listed, [Self.session, "session:viewer"])
  }

  // MARK: What is left

  /// A Rex that cannot say what runs in a pane leaves only the `REX_BLOCK`, while it exists.
  func testWhenRexCannotListProcessesALiveRexBlockIsKept() {
    let rex = Rex()
    rex.processesUnknown = true
    let lookup = rex.locator(Table(terminals: [500: 7])).locate(
      pid: 500, environmentBlock: Self.live, sessions: [Self.session])
    XCTAssertEqual(lookup, .found(AgentPane(block: Self.live, session: Self.session, evidence: .environment)))

    let stale = rex.locator(Table(terminals: [500: 7])).locate(
      pid: 500, environmentBlock: Self.gone, sessions: [Self.session])
    XCTAssertEqual(stale, .notFound(AgentPaneMiss(staleBlock: Self.gone)))
    XCTAssertTrue(AgentPaneMiss(staleBlock: Self.gone).message.contains("its REX_BLOCK (block:gone) is gone"))
  }

  /// Before the agent names its process there is nothing to look for: a live `REX_BLOCK` stands, unlisted.
  func testWithoutAProcessOnlyTheRexBlockIsChecked() {
    let rex = Rex()
    var listed = false
    var locator = rex.locator(Table())
    locator.blocks = { _ in
      listed = true
      return []
    }
    XCTAssertEqual(
      locator.locate(pid: nil, environmentBlock: Self.live, sessions: [Self.session]),
      .found(AgentPane(block: Self.live, session: Self.session, evidence: .environment)))
    XCTAssertEqual(
      locator.locate(pid: nil, environmentBlock: Self.gone, sessions: [Self.session]),
      .notFound(AgentPaneMiss(staleBlock: Self.gone)))
    XCTAssertFalse(listed)
  }

  func testOutsideRexThereIsNoPane() {
    let rex = Rex()
    XCTAssertEqual(rex.locator(Table()).locate(pid: 500, environmentBlock: Self.live, sessions: [nil, ""]), .notInRex)
  }

  // MARK: Reading Rex and Claude Code

  func testPaneProcessesReadRexsProcessReply() throws {
    let processes = try XCTUnwrap(PaneProcesses.parse(fixture("rex-block-process.json")))
    XCTAssertEqual(processes, PaneProcesses(child: 54303, foreground: 54409, ancestors: [54304, 54303]))
    XCTAssertEqual(processes.pids, [54303, 54409, 54304])
    XCTAssertNil(PaneProcesses.parse(Data("{}".utf8)))
    XCTAssertNil(PaneProcesses.parse(Data("Error".utf8)))
    XCTAssertEqual(
      PaneProcesses.arguments(block: "block:b", session: "session:s"),
      ["do", "com.superlogical.terminal.process", "-s", "session:s", "-b", "block:b", "--json"])
  }

  func testTheSessionNameIsReadFromThePromptBoxsTopRule() throws {
    XCTAssertEqual(AgentPaneState.sessionName(vt: try screen("idle-background-session")), "meadows plan-build-verify rename")
    XCTAssertEqual(AgentPaneState.classify(vt: try screen("idle-background-session")), .ready)
    XCTAssertNil(AgentPaneState.sessionName(vt: try screen("idle-placeholder")))
    XCTAssertNil(AgentPaneState.sessionName(vt: "plain text\n"))
  }

  func testClaudeSessionsNameTheSessionAProcessRuns() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(
      at: directory.appendingPathComponent("sessions"), withIntermediateDirectories: true)
    try Data(#"{"pid":51976,"kind":"bg","name":"meadows plan-build-verify rename"}"#.utf8)
      .write(to: directory.appendingPathComponent("sessions/51976.json"))
    try Data(#"{"pid":7,"name":"someone else"}"#.utf8).write(to: directory.appendingPathComponent("sessions/8.json"))
    try Data(#"{"pid":9}"#.utf8).write(to: directory.appendingPathComponent("sessions/9.json"))
    XCTAssertEqual(ClaudeSessions.name(pid: 51976, directory: directory), "meadows plan-build-verify rename")
    XCTAssertNil(ClaudeSessions.name(pid: 8, directory: directory), "a record for another process")
    XCTAssertNil(ClaudeSessions.name(pid: 9, directory: directory), "no name")
    XCTAssertNil(ClaudeSessions.name(pid: 10, directory: directory), "no record")
  }

  func testOnlyTerminalBlocksAreCandidates() {
    let text =
      #"{"blocks":[{"block_id":"block:t","flavor":"com.superlogical.terminal.shell"},"#
      + #"{"block_id":"block:w","flavor":"com.superlogical.web"},{"block_id":"block:old"}]}"#
    let json = Data(text.utf8)
    XCTAssertEqual(AgentPaneLocator.terminalBlocks(blockListJSON: json), ["block:t", "block:old"])
  }

  func testTheAncestryStopsAtLaunchdAndAtALoop() {
    let locator = Rex().locator(Table(parents: [5: 4, 4: 1, 7: 8, 8: 7]))
    XCTAssertEqual(locator.ancestry(5), [5, 4])
    XCTAssertEqual(locator.ancestry(7), [7, 8])
  }

  func testTheSystemTableReadsThisProcess() {
    let table = SystemProcessTable()
    XCTAssertEqual(table.parent(of: getpid()), getppid())
    XCTAssertNil(table.parent(of: -5))
  }
}
