import Foundation
import TermDownCore

/// The Rex pane this command was run from, found from its own process. $REX_BLOCK is only a hint: a process keeps it
/// when its pane is replaced, and a Claude Code background session takes it from whichever pane started its host, so
/// an agent's shell can carry a pane that is gone or is not its own.
struct CallerPane {
  /// The live pane, nil when none was found.
  var block: String?
  /// $REX_BLOCK when it is not the live pane.
  var staleBlock: String?
  /// This process and its parents: an agent connected to a preview is one of them.
  var processes: [Int32]

  /// Nil when $REX_BLOCK is unset or empty: a command started by clicking a file has no caller pane, and its preview
  /// goes to the focused pane instead.
  static func locate(
    environment: [String: String] = ProcessInfo.processInfo.environment, runner: ProcessRunning = ProcessRunner(),
    rex: String?
  ) -> CallerPane? {
    guard let hint = environment[callerBlockVariable], !hint.isEmpty else { return nil }
    guard let rex else { return CallerPane(block: hint, staleBlock: nil, processes: []) }
    let locator = AgentPaneLocator.rex(run: { try? runner.run(rex, $0, timeout: 5) })
    let pid = getpid()
    let processes = locator.ancestry(pid)
    switch locator.locate(pid: pid, environmentBlock: hint, sessions: [environment["REX_SESSION"]]) {
    case .found(let pane):
      return CallerPane(block: pane.block, staleBlock: pane.block == hint ? nil : hint, processes: processes)
    case .notFound, .notInRex:
      return CallerPane(block: nil, staleBlock: hint, processes: processes)
    }
  }

  /// The environment with $REX_BLOCK naming the live pane, or without it when there is none, so the preview opens
  /// beside the pane the command really runs in.
  func environment(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
    var environment = environmentWithoutCallerBlock(environment)
    if let block { environment[callerBlockVariable] = block }
    return environment
  }
}
