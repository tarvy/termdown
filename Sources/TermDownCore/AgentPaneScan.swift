import Foundation

/// A Rex pane that runs a known agent CLI, found by scanning the session's panes.
public struct ScannedAgentPane: Equatable, Sendable {
  public var block: String
  public var window: String?
  /// The agent's command name, such as `codex`.
  public var command: String

  public init(block: String, window: String?, command: String) {
    self.block = block
    self.window = window
    self.command = command
  }
}

/// The fallback for finding an agent when none is paired with the viewer: look at what runs in each terminal pane of
/// the session and take one whose foreground process is a known agent CLI, preferring the focused pane, then one in
/// the viewer's own window. It never replaces pairing; it is only asked when there is no paired agent and no opener.
public enum AgentPaneScan {
  /// Commands that are agent CLIs by name alone, matched against the last path component of the foreground process's
  /// script, argv0, invoked path, path or name, so one started through a runtime (`node …/codex.js`) still counts.
  public static let agents: [String] = [
    "claude", "claude-code", "codex", "opencode", "open-code", "gemini", "aider", "cursor-agent", "crush", "droid",
    "qwen", "cline", "copilot", "auggie", "devin",
  ]

  /// Agent CLIs whose names other programs also use (`amp` is also a modal editor): they count only when the process's
  /// script or path lies inside the agent's own package.
  public static let packagedAgents: [String: [String]] = [
    "amp": ["/@sourcegraph/amp/", "/.amp/bin/"],
    "pi": ["/@mariozechner/pi-coding-agent/"],
    "grok": ["/@vibe-kit/grok-cli/"],
    "kilo": ["/@kilocode/cli/"],
  ]

  /// Each Rex call is given at most this long.
  public static let callTimeout: TimeInterval = 1
  /// A whole scan stops asking Rex after this long, so it never holds up the editor queue for long.
  public static let scanBudget: TimeInterval = 3
  /// At most this many panes are asked what they run.
  public static let paneLimit = 24

  /// The command `word` names, lowercased and without a runtime suffix: `/opt/bin/Codex`, `codex.js` and `codex.exe`
  /// all name `codex`.
  static func commandName(_ word: String) -> String {
    let name = (word as NSString).lastPathComponent.lowercased()
    for suffix in [".js", ".mjs", ".cjs", ".exe"] where name.hasSuffix(suffix) {
      return String(name.dropLast(suffix.count))
    }
    return name
  }

  /// The agent `word` names by name alone, or nil.
  public static func agentName(_ word: String) -> String? {
    let name = commandName(word)
    return agents.first { $0 == name }
  }

  /// A path with its symbolic links resolved: an npm `bin` link leads to the script inside its package.
  public static func resolvedPath(_ path: String) -> String {
    URL(fileURLWithPath: path).resolvingSymlinksInPath().path
  }

  /// The agent one process is, or nil. A name shared with other programs counts only by its package: the script or
  /// path, as named or with links resolved by `resolve`, lies inside the agent's package.
  static func agent(process: [String: Any], resolve: (String) -> String) -> String? {
    let words = ["script", "argv0", "invoked_path", "path", "name"].compactMap { process[$0] as? String }
    if let name = words.lazy.map(commandName).first(where: agents.contains) { return name }
    let named = ["script", "path", "invoked_path"].compactMap { process[$0] as? String }.filter { $0.hasPrefix("/") }
    let places = named + named.map(resolve)
    for (name, markers) in packagedAgents.sorted(by: { $0.key < $1.key })
    where places.contains(where: { place in markers.contains { place.contains($0) } }) {
      return name
    }
    return nil
  }

  /// The agent a pane runs, from `rex block call -b B process` JSON. Only the foreground process counts: when an agent
  /// has started a pager, an editor or a REPL, that program has the keyboard, and a paste would reach it instead.
  /// Rex reports `script` only for interpreters (node, python, bun, deno), so a runtime counts by its script.
  public static func agent(processJSON: Data, resolve: (String) -> String = resolvedPath) -> String? {
    guard let object = try? JSONSerialization.jsonObject(with: processJSON) as? [String: Any],
      let foreground = object["foreground"] as? [String: Any]
    else { return nil }
    return agent(process: foreground, resolve: resolve)
  }

  /// The session's terminal panes with their windows, from `rex block ls --json --short=false`.
  public static func terminalPanes(blockListJSON: Data) -> [(block: String, window: String?)]? {
    guard let list = try? JSONDecoder().decode(BlockList.self, from: blockListJSON) else { return nil }
    return list.blocks.filter { $0.flavor?.hasPrefix(AgentPaneLocator.terminalFlavor) ?? true }.map {
      ($0.blockID, $0.windowID)
    }
  }

  /// The focused pane of the session's active window, from `rex session inspect S --json`.
  public static func focusedPane(sessionJSON: Data) -> String? {
    guard let object = try? JSONSerialization.jsonObject(with: sessionJSON) as? [String: Any],
      let active = object["active_window_id"] as? String,
      let windows = object["windows"] as? [[String: Any]]
    else { return nil }
    return windows.first { $0["window_id"] as? String == active }?["focused_block_id"] as? String
  }

  /// The focused agent pane, else the first in the viewer's window, else the first found.
  public static func best(_ panes: [ScannedAgentPane], focused: String?, window: String?) -> ScannedAgentPane? {
    if let focused, let pane = panes.first(where: { $0.block == focused }) { return pane }
    if let window, let pane = panes.first(where: { $0.window == window }) { return pane }
    return panes.first
  }

  public static func blockListArguments(session: String) -> [String] {
    ["block", "ls", "-s", session, "--json", "--short=false"]
  }

  public static func sessionArguments(session: String) -> [String] {
    ["session", "inspect", session, "--json"]
  }

  public static func processArguments(block: String, session: String) -> [String] {
    ["block", "call", "-s", session, "-b", block, "process"]
  }

  public typealias Run = (_ arguments: [String], _ timeout: TimeInterval) -> (
    status: Int32, stdout: Data, stderr: Data
  )?

  /// Scans `session` through `run`, which makes one `rex` call within the timeout it is given, skipping the viewer's
  /// own pane. No call starts once `budget` has run out by `clock`, and none is given longer than what is left. Nil
  /// when Rex cannot list the panes or none runs an agent.
  public static func find(
    session: String, ownBlock: String?, budget: TimeInterval = scanBudget,
    clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
    resolve: (String) -> String = resolvedPath, run: Run
  ) -> ScannedAgentPane? {
    let deadline = clock() + budget
    func call(_ arguments: [String]) -> (status: Int32, stdout: Data, stderr: Data)? {
      let left = deadline - clock()
      guard left > 0.05 else { return nil }
      return run(arguments, min(callTimeout, left))
    }
    guard let listed = call(blockListArguments(session: session)), listed.status == 0,
      let panes = terminalPanes(blockListJSON: listed.stdout)
    else { return nil }
    let window = panes.first { $0.block == ownBlock }?.window
    var agents: [ScannedAgentPane] = []
    for pane in panes.filter({ $0.block != ownBlock }).prefix(paneLimit) {
      guard let result = call(processArguments(block: pane.block, session: session)), result.status == 0,
        let command = agent(processJSON: result.stdout, resolve: resolve)
      else { continue }
      agents.append(ScannedAgentPane(block: pane.block, window: pane.window, command: command))
    }
    guard agents.count > 1 else { return agents.first }
    let focused = call(sessionArguments(session: session)).flatMap {
      $0.status == 0 ? focusedPane(sessionJSON: $0.stdout) : nil
    }
    return best(agents, focused: focused, window: window)
  }
}
