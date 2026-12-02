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
/// the session and take one that runs a known agent CLI, preferring the focused pane, then one in the viewer's own
/// window. It never replaces pairing; it is only asked when there is no paired agent and no opener.
public enum AgentPaneScan {
  /// Commands that are agent CLIs, matched against the last path component of a process's script, argv0, invoked path,
  /// path or name, so one started through a runtime (`node …/codex.js`) still counts.
  public static let agents: [String] = [
    "claude", "claude-code", "codex", "opencode", "open-code", "gemini", "aider", "cursor-agent", "amp", "goose",
    "crush", "droid", "qwen", "kilo", "cline", "roo", "windsurf", "copilot", "auggie", "grok", "devin", "pi",
  ]

  /// Each Rex call is given this long; a scan never waits on a slow pane for longer.
  public static let callTimeout: TimeInterval = 1
  /// At most this many panes are asked what they run.
  public static let paneLimit = 24

  /// The agent `word` names, or nil: `/opt/bin/Codex`, `codex.js` and `codex.exe` all name `codex`.
  public static func agentName(_ word: String) -> String? {
    var name = (word as NSString).lastPathComponent.lowercased()
    for suffix in [".js", ".mjs", ".cjs", ".exe"] where name.hasSuffix(suffix) {
      name = String(name.dropLast(suffix.count))
      break
    }
    return agents.first { $0 == name }
  }

  /// The agent a pane runs, from `rex block call -b B process` JSON: the foreground process first, then the one Rex
  /// started, then the foreground's ancestors.
  public static func agent(processJSON: Data) -> String? {
    guard let object = try? JSONSerialization.jsonObject(with: processJSON) as? [String: Any] else { return nil }
    let processes = [object["foreground"], object["child"]].compactMap { $0 } + (object["ancestors"] as? [Any] ?? [])
    for case let process as [String: Any] in processes {
      for key in ["script", "argv0", "invoked_path", "path", "name"] {
        if let word = process[key] as? String, let name = agentName(word) { return name }
      }
    }
    return nil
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

  /// Scans `session` through `run` (one `rex` call, given `callTimeout`), skipping the viewer's own pane. Nil when Rex
  /// cannot list the panes or none runs an agent.
  public static func find(
    session: String, ownBlock: String?, run: ([String]) -> (status: Int32, stdout: Data, stderr: Data)?
  ) -> ScannedAgentPane? {
    guard let listed = run(blockListArguments(session: session)), listed.status == 0,
      let panes = terminalPanes(blockListJSON: listed.stdout)
    else { return nil }
    let window = panes.first { $0.block == ownBlock }?.window
    var agents: [ScannedAgentPane] = []
    for pane in panes.filter({ $0.block != ownBlock }).prefix(paneLimit) {
      guard let result = run(processArguments(block: pane.block, session: session)), result.status == 0,
        let command = agent(processJSON: result.stdout)
      else { continue }
      agents.append(ScannedAgentPane(block: pane.block, window: pane.window, command: command))
    }
    guard agents.count > 1 else { return agents.first }
    let focused = run(sessionArguments(session: session)).flatMap {
      $0.status == 0 ? focusedPane(sessionJSON: $0.stdout) : nil
    }
    return best(agents, focused: focused, window: window)
  }
}
