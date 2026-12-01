import Foundation
import TermDownCore
import TermDownHost

/// `termdown bridge --pane <block> --agent-pid <pid> [--session <session>] [--cwd <dir>]`: the pane bridge that
/// `termdown claude` starts for its agent. Not for people to run, so it is left out of the usage text. It ends when
/// the agent's process does.
enum BridgeCommand {
  static let command = "bridge"
  static let usage = "usage: termdown bridge --pane <block> --agent-pid <pid> [--session <session>] [--cwd <dir>]"

  static func run(_ arguments: [String]) async -> Never {
    var options: [String: String] = [:]
    var index = 0
    while index + 1 < arguments.count, arguments[index].hasPrefix("--") {
      options[String(arguments[index].dropFirst(2))] = arguments[index + 1]
      index += 2
    }
    guard index == arguments.count, let pane = options["pane"], !pane.isEmpty,
      let agent = options["agent-pid"].flatMap({ Int32($0) }), agent > 0
    else { fail(usage, status: 64) }

    let folders = options["cwd"].map { [IDEBridge.trueCasePath($0)] } ?? []
    let bridge = PaneBridge(pane: pane, session: options["session"], workspaceFolders: folders)
    for signalNumber in [SIGTERM, SIGINT, SIGHUP] {
      signal(signalNumber, SIG_IGN)
      let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .global())
      source.setEventHandler {
        bridge.stop()
        exit(0)
      }
      source.resume()
      signalSources.append(source)
    }
    bridge.start()
    while kill(agent, 0) == 0 || errno != ESRCH {
      try? await Task.sleep(nanoseconds: 1_000_000_000)
    }
    bridge.stop()
    exit(0)
  }

  nonisolated(unsafe) private static var signalSources: [DispatchSourceSignal] = []

  /// Starts the bridge for `pane` in a session of its own, so nothing typed in the pane (Ctrl-C) or done to it
  /// (closing it) signals the bridge; it leaves when `agent` does. Returns its process, or nil when it did not start.
  static func spawn(pane: String, session: String?, agent: Int32, directory: String) -> pid_t? {
    var arguments = [ownExecutable().path, command, "--pane", pane, "--agent-pid", String(agent), "--cwd", directory]
    if let session, !session.isEmpty { arguments += ["--session", session] }
    var attributes: posix_spawnattr_t?
    posix_spawnattr_init(&attributes)
    defer { posix_spawnattr_destroy(&attributes) }
    posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID))
    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    for descriptor in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] {
      posix_spawn_file_actions_addopen(&actions, descriptor, "/dev/null", descriptor == STDIN_FILENO ? O_RDONLY : O_WRONLY, 0)
    }
    let argv = arguments.map { strdup($0) } + [nil]
    defer { for pointer in argv { free(pointer) } }
    var pid: pid_t = 0
    guard posix_spawn(&pid, arguments[0], &actions, &attributes, argv, environ) == 0 else { return nil }
    return pid
  }
}
