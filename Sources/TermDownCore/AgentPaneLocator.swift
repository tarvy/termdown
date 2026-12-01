import Foundation

/// A local process's parent and controlling terminal.
public protocol ProcessTable {
  func parent(of pid: Int32) -> Int32?
  /// The device of the process's controlling terminal, or nil when it has none or is gone.
  func terminal(of pid: Int32) -> Int32?
}

/// The process table as the kernel reports it, through `KERN_PROC_PID`.
public struct SystemProcessTable: ProcessTable {
  public init() {}

  public func parent(of pid: Int32) -> Int32? {
    info(pid).map { $0.kp_eproc.e_ppid }
  }

  public func terminal(of pid: Int32) -> Int32? {
    guard let info = info(pid), info.kp_eproc.e_tdev != -1 else { return nil }  // -1 is NODEV
    return info.kp_eproc.e_tdev
  }

  private func info(_ pid: Int32) -> kinfo_proc? {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
    return info
  }
}

/// The processes Rex reports for a terminal pane, from `rex do com.superlogical.terminal.process --json`: the process
/// it started (`login`), the one in the foreground, and the foreground's ancestors up to the started one.
public struct PaneProcesses: Equatable, Sendable {
  public var child: Int32?
  public var foreground: Int32?
  public var ancestors: [Int32]

  public init(child: Int32? = nil, foreground: Int32? = nil, ancestors: [Int32] = []) {
    self.child = child
    self.foreground = foreground
    self.ancestors = ancestors
  }

  public var pids: Set<Int32> { Set([child, foreground].compactMap { $0 } + ancestors) }

  public static func arguments(block: String, session: String) -> [String] {
    ["do", "com.superlogical.terminal.process", "-s", session, "-b", block, "--json"]
  }

  public static func parse(_ data: Data) -> PaneProcesses? {
    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    func pid(_ value: Any?) -> Int32? { ((value as? [String: Any])?["pid"] as? NSNumber)?.int32Value }
    let ancestors = (object["ancestors"] as? [Any] ?? []).compactMap(pid)
    let processes = PaneProcesses(child: pid(object["child"]), foreground: pid(object["foreground"]), ancestors: ancestors)
    return processes.pids.isEmpty ? nil : processes
  }
}

/// The Rex pane an agent runs in, found from what is live now.
public struct AgentPane: Equatable, Sendable {
  public enum Evidence: Equatable, Sendable {
    /// The pane runs the process, or shares its terminal.
    case process
    /// The pane shows the agent's Claude Code session by name: a background session, run by Claude Code's daemon on a
    /// terminal of its own, has no pane but the one attached to it.
    case sessionName(String)
    /// Only the inherited `REX_BLOCK`, kept because Rex could not say what runs in it.
    case environment
  }

  public var block: String
  public var session: String
  public var evidence: Evidence

  public init(block: String, session: String, evidence: Evidence) {
    self.block = block
    self.session = session
    self.evidence = evidence
  }
}

/// Why no pane was found for an agent in Rex.
public struct AgentPaneMiss: Equatable, Sendable {
  /// The agent's `REX_BLOCK`, when Rex says that pane no longer exists.
  public var staleBlock: String?
  /// The agent's Claude Code session name, when it runs as a background session that no pane shows now.
  public var backgroundSession: String?

  public init(staleBlock: String? = nil, backgroundSession: String? = nil) {
    self.staleBlock = staleBlock
    self.backgroundSession = backgroundSession
  }

  /// What the person sees: what happened and what to do.
  public var message: String {
    if let name = backgroundSession {
      return "Can't find the agent's pane: \"\(name)\" runs in the background and no Rex pane shows it. "
        + "Open it in a pane, then press s again"
    }
    if let block = staleBlock {
      return "Can't find the agent's pane: its REX_BLOCK (\(block)) is gone and no Rex pane runs it. Nothing was sent"
    }
    return "Can't find the agent's pane: no Rex pane runs it. Nothing was sent"
  }
}

public enum AgentPaneLookup: Equatable, Sendable {
  case found(AgentPane)
  /// The process has no Rex session at all.
  case notInRex
  case notFound(AgentPaneMiss)
}

/// Finds the Rex pane a process runs in. A process keeps the `REX_BLOCK` it was started with, which goes stale when its
/// pane is replaced, and which Claude Code's background sessions take from whichever pane started their host. So the
/// environment is only a hint: the pane is the one Rex says runs the process, else the one showing its session.
public struct AgentPaneLocator {
  /// The terminal blocks of a session, or nil when Rex cannot list them.
  public var blocks: (_ session: String) -> [String]?
  /// What runs in a pane, or nil when Rex cannot say.
  public var processes: (_ block: String, _ session: String) -> PaneProcesses?
  public var blockState: (_ block: String, _ session: String) -> BlockState
  /// The pane's screen as `rex capture --format vt --trim` gives it.
  public var screen: (_ block: String, _ session: String) -> String?
  /// The name of the Claude Code session a process runs, if it is one.
  public var sessionName: (_ pid: Int32) -> String?
  public var table: ProcessTable

  public init(
    blocks: @escaping (String) -> [String]?,
    processes: @escaping (String, String) -> PaneProcesses?,
    blockState: @escaping (String, String) -> BlockState,
    screen: @escaping (String, String) -> String?,
    sessionName: @escaping (Int32) -> String?,
    table: ProcessTable = SystemProcessTable()
  ) {
    self.blocks = blocks
    self.processes = processes
    self.blockState = blockState
    self.screen = screen
    self.sessionName = sessionName
    self.table = table
  }

  /// A locator that asks Rex through `rex`, the way both the viewer and the CLI call it.
  public static func rex(
    run: @escaping ([String]) -> (status: Int32, stdout: Data, stderr: Data)?,
    claudeDirectory: URL = ClaudeSessions.directory, table: ProcessTable = SystemProcessTable()
  ) -> AgentPaneLocator {
    AgentPaneLocator(
      blocks: { session in
        guard let result = run(RexEditorPane.blockListArguments(session: session)), result.status == 0 else {
          return nil
        }
        return terminalBlocks(blockListJSON: result.stdout)
      },
      processes: { block, session in
        guard let result = run(PaneProcesses.arguments(block: block, session: session)), result.status == 0 else {
          return nil
        }
        return PaneProcesses.parse(result.stdout)
      },
      blockState: { block, session in
        guard let result = run(RexEditorPane.inspectArguments(block: block, session: session)) else { return .unknown }
        return RexEditorPane.classifyInspect(block: block, status: result.status, stderr: result.stderr)
      },
      screen: { block, session in
        guard let result = run(["capture", "-b", block, "-s", session, "--format", "vt", "--trim"]), result.status == 0
        else { return nil }
        return String(decoding: result.stdout, as: UTF8.self)
      },
      sessionName: { ClaudeSessions.name(pid: $0, directory: claudeDirectory) },
      table: table)
  }

  /// `pid`, then its parents, without launchd.
  public func ancestry(_ pid: Int32) -> [Int32] {
    var chain: [Int32] = []
    var next: Int32? = pid
    while let current = next, current > 1, chain.count < 64, !chain.contains(current) {
      chain.append(current)
      next = table.parent(of: current)
    }
    return chain
  }

  /// The terminal a process works in: its own controlling terminal, else its nearest parent's. A tool's shell that
  /// Claude Code starts without a terminal belongs to Claude Code's.
  func terminal(_ chain: [Int32]) -> Int32? {
    chain.lazy.compactMap(table.terminal(of:)).first
  }

  func terminal(of pane: PaneProcesses) -> Int32? {
    ([pane.child, pane.foreground].compactMap { $0 } + pane.ancestors).lazy.compactMap(table.terminal(of:)).first
  }

  /// The pane `pid` runs in, or shows it. `environmentBlock` and `sessions` come from its `REX_BLOCK` and
  /// `REX_SESSION`; further sessions (the viewer's own) are searched after them.
  public func locate(pid: Int32?, environmentBlock: String?, sessions: [String?]) -> AgentPaneLookup {
    var seen = Set<String>()
    let sessions = sessions.compactMap { $0 }.filter { !$0.isEmpty && seen.insert($0).inserted }
    guard let home = sessions.first else { return .notInRex }
    let hint = environmentBlock.flatMap { $0.isEmpty ? nil : $0 }
    let chain = pid.map(ancestry) ?? []
    // The panes Rex lists, the hint first when it is one of them. A hint Rex does not list is gone and is never
    // probed. With no process to look for, or when Rex cannot list, only the hint is left.
    var candidates: [(block: String, session: String)] = []
    var listed = false
    if !chain.isEmpty {
      for session in sessions {
        guard let found = blocks(session) else { continue }
        listed = true
        candidates += found.map { ($0, session) }
      }
    }
    if let hint {
      if let index = candidates.firstIndex(where: { $0.block == hint && $0.session == home }) {
        candidates.insert(candidates.remove(at: index), at: 0)
      } else if !listed {
        candidates = [(hint, home)]
      }
    }

    var unchecked = Set<String>()
    if let pid {
      let wanted = terminal(chain)
      for candidate in candidates {
        guard let pane = processes(candidate.block, candidate.session) else {
          unchecked.insert(candidate.block)
          continue
        }
        if pane.pids.contains(pid) || (wanted != nil && terminal(of: pane) == wanted) {
          return .found(AgentPane(block: candidate.block, session: candidate.session, evidence: .process))
        }
      }
    }

    let name = chain.lazy.compactMap(sessionName).first
    if let name {
      let showing = candidates.filter { candidate in
        screen(candidate.block, candidate.session).flatMap(AgentPaneState.sessionName(vt:)) == name
      }
      if showing.count == 1, let pane = showing.first {
        return .found(AgentPane(block: pane.block, session: pane.session, evidence: .sessionName(name)))
      }
    }

    var staleBlock: String?
    if let hint {
      switch blockState(hint, home) {
      case .found where chain.isEmpty || unchecked.contains(hint):
        return .found(AgentPane(block: hint, session: home, evidence: .environment))
      case .notFound: staleBlock = hint
      default: break
      }
    }
    return .notFound(AgentPaneMiss(staleBlock: staleBlock, backgroundSession: name))
  }

  static func terminalBlocks(blockListJSON: Data) -> [String]? {
    guard let list = try? JSONDecoder().decode(BlockList.self, from: blockListJSON) else { return nil }
    return list.blocks.filter { $0.flavor?.hasPrefix(terminalFlavor) ?? true }.map(\.blockID)
  }

  static let terminalFlavor = "com.superlogical.terminal"
}

/// Claude Code's record of its running sessions: `sessions/<pid>.json` under its config directory.
public enum ClaudeSessions {
  /// $CLAUDE_CONFIG_DIR or ~/.claude.
  public static var directory: URL {
    if let config = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], !config.isEmpty {
      return URL(fileURLWithPath: config, isDirectory: true)
    }
    return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude", isDirectory: true)
  }

  /// The session's name, as Claude Code writes it into its prompt box's top rule.
  public static func name(pid: Int32, directory: URL) -> String? {
    let file = directory.appendingPathComponent("sessions/\(pid).json")
    guard let data = try? Data(contentsOf: file),
      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      (object["pid"] as? NSNumber)?.int32Value == pid,
      let name = (object["name"] as? String)?.trimmingCharacters(in: .whitespaces), !name.isEmpty
    else { return nil }
    return name
  }
}
