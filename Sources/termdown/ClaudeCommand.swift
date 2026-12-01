import Foundation
import TermDownCore
import TermDownHost

/// `termdown claude [file] [-- agent arguments]`: start the agent (the `agent` setting, `claude` by default) in this
/// pane, pinned to the viewer this pane opened, so the viewer's highlights reach this agent and no other. With a file,
/// open its preview beside the pane first. With no preview, the agent is pinned to a pane bridge, which joins every
/// preview the pane opens afterwards.
enum ClaudeCommand {
  static let usage = "usage: termdown claude [<file>] [-- <agent arguments>]"
  static let lockWait: TimeInterval = 10

  static func run(_ arguments: [String]) -> Never {
    let split = arguments.firstIndex(of: "--")
    let own = split.map { Array(arguments[..<$0]) } ?? arguments
    let extra = split.map { Array(arguments[($0 + 1)...]) } ?? []
    guard own.count <= 1, !(own.first?.hasPrefix("-") ?? false) else { fail(usage, status: 64) }
    let file = own.first

    let settings = SettingsStore.load(currentPaths())
    guard let words = ShellWords.split(settings.agent), !words.isEmpty else {
      fail("termdown: the agent setting is not a command: \(settings.agent)", status: 64)
    }

    let environment = ProcessInfo.processInfo.environment
    var port: Int?
    // The live pane, as `open` names its opener: $REX_BLOCK can be stale. The agent starts with it in its environment.
    let caller = CallerPane.locate(environment: environment, rex: OpenCommand.rexExecutable())
    if let live = caller?.block, live != environment[callerBlockVariable] { setenv(callerBlockVariable, live, 1) }
    if let pane = caller?.block ?? environment[callerBlockVariable], !pane.isEmpty {
      let session = environment["REX_SESSION"]
      var name: String?
      if let file {
        open(file)
        name = URL(fileURLWithPath: file).lastPathComponent
      }
      // The agent connects to a pane bridge, which joins the preview just opened and each one this pane opens later.
      // The agent keeps this process, so the bridge can watch it by this pid.
      port = bridgePort(pane: pane, session: session)
      if port == nil {
        // No bridge: pin to the viewer itself, as before bridges.
        let deadline = Date().addingTimeInterval(file == nil ? 0 : lockWait)
        repeat {
          port = ViewerLocks.pick(ViewerLocks.read(IDEBridge.lockDirectory), pane: pane, session: session, file: name)?.port
          if port != nil || Date() >= deadline { break }
          Thread.sleep(forTimeInterval: 0.1)
        } while true
      }
      if port == nil {
        note("the pane bridge did not start; starting \(words[0]) without a preview (run /ide once one is open)")
      }
    } else {
      note("not in a Rex pane; starting \(words[0]) without a preview")
    }

    if let port { setenv("CLAUDE_CODE_SSE_PORT", String(port), 1) }
    let argv = (words + extra).map { strdup($0) } + [nil]
    execvp(words[0], argv)
    fail("termdown: could not run \(words[0]): \(String(cString: strerror(errno)))", status: 127)
  }

  static let bridgeWait: TimeInterval = 5

  /// Starts this pane's bridge and waits for its lock file. Nil when it did not come up.
  static func bridgePort(pane: String, session: String?) -> Int? {
    guard
      let bridge = BridgeCommand.spawn(
        pane: pane, session: session, agent: getpid(), directory: FileManager.default.currentDirectoryPath)
    else { return nil }
    let deadline = Date().addingTimeInterval(bridgeWait)
    repeat {
      if let lock = ViewerLocks.read(IDEBridge.lockDirectory).first(where: { $0.isPaneBridge && $0.pid == bridge }) {
        return lock.port
      }
      Thread.sleep(forTimeInterval: 0.05)
    } while Date() < deadline
    kill(bridge, SIGTERM)
    return nil
  }

  /// Opens the file's preview beside this pane, as `termdown open` does.
  static func open(_ file: String) {
    let process = Process()
    process.executableURL = ownExecutable()
    process.arguments = ["open", file]
    do {
      try process.run()
      process.waitUntilExit()
    } catch {
      fail("termdown: could not open \(file): \(error)", status: 1)
    }
    if process.terminationStatus != 0 { exit(process.terminationStatus) }
  }

  static func note(_ message: String) {
    FileHandle.standardError.write(Data("termdown: \(message)\n".utf8))
  }
}
