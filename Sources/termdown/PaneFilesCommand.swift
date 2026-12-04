import Foundation
import TermDownCore

/// `termdown pane-files --block <block> [--session <session>]`: the Markdown files a Rex pane is about, best guess
/// first, as JSON: `{"files":[{"path":…,"why":"on screen"|"edited"|"read"}]}`. A pane on another Rex server adds
/// `"server":{"label":…,"endpoint":…}`, and its files are checked on that host by the remote helper. The Review
/// Markdown action in Rex (Cmd-Shift-R) runs it, so it is left out of the usage text.
enum PaneFilesCommand {
  static let command = "pane-files"
  static let usage = "usage: termdown pane-files --block <block> [--session <session>]"
  static let terminal = "com.superlogical.terminal"
  /// How much of the pane's screen and scrollback is read, from its end.
  static let screenBytes = 200_000

  /// What the three block calls tell about a pane.
  struct PaneReading {
    var text: String
    var pids: [Int32]
    var directories: [String]
    /// The pane's home directory, from `process`.
    var home: String?
  }

  static func run(_ arguments: [String]) -> Never {
    var options: [String: String] = [:]
    var index = 0
    while index + 1 < arguments.count, arguments[index].hasPrefix("--") {
      options[String(arguments[index].dropFirst(2))] = arguments[index + 1]
      index += 2
    }
    guard index == arguments.count, let block = options["block"], !block.isEmpty else { fail(usage, status: 64) }
    guard let rex = OpenCommand.rexExecutable() else { fail("termdown: rex was not found", status: 1) }
    let session = options["session"].flatMap { $0.isEmpty ? nil : $0 }
    // A remote pane's whole run, discovery included, fits in this; a local pane's reads are not capped.
    let budget = RemoteBudget()
    let runner = ProcessRunner(timeout: 10)
    let paths = SupportPaths(home: FileManager.default.homeDirectoryForCurrentUser)
    let server: RexServer
    do {
      server = try RexServerLocator(
        rex: rex, runner: budget.capping(runner), cache: paths.serverCache, lock: paths.serverCacheLock
      ).locate(block: block, session: session)
    } catch RexServerLocatorError.notFound(let noAnswer, _) where noAnswer.isEmpty {
      fail("termdown: could not read the pane \(block)", status: 1)
    } catch {
      fail("\(error)", status: 1)
    }

    var command = ["block", "call", "-b", block]
    if let session { command += ["-s", session] }
    let prefix = server.rexArguments(command)
    let reader: ProcessRunning = server.isLocal ? runner : budget.capping(runner)
    func call(_ method: String, _ input: [String: Any]) -> [String: Any]? {
      let json =
        (try? JSONSerialization.data(withJSONObject: input)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
      guard let result = try? reader.run(rex, prefix + [method, json]), result.status == 0 else { return nil }
      return try? JSONSerialization.jsonObject(with: result.stdout) as? [String: Any]
    }
    guard let pane = readPane(call: call) else {
      if !server.isLocal, budget.isSpent {
        fail(RemoteProbeError.outOfTime(host: server.label, after: budget.total).description, status: 1)
      }
      fail("termdown: could not read the pane \(block)", status: 1)
    }
    if server.isLocal { finishLocal(pane) }
    guard let session else {
      fail("termdown: name the session of the pane on \(server.label) with --session", status: 1)
    }

    let home = pane.home ?? ""
    let host = RexRemoteProbeHost(
      rex: rex, server: server, anchor: block, session: session, runner: runner, cache: paths.serverCache,
      cacheLock: paths.serverCacheLock)
    host.log = warn
    host.budget = budget
    var probe = RemoteProbe(host: host, listener: { try RelayListener(host: server.label) })
    probe.log = { warn("termdown: \($0)") }
    probe.budget = budget
    // Killed by the action (or Ctrl-C): undo what is running on the host before going.
    let signals = ExitSignals { _ in
      host.release()
      exit(1)
    }
    let result: RemoteProbeResult
    do {
      result = try probe.run(
        RemotePaneFacts.request(text: pane.text, pids: pane.pids, directories: pane.directories, home: home))
    } catch {
      fail("\(error)", status: 1)
    }
    signals.cancel()
    let files = RemotePaneFacts.rank(text: pane.text, result: result, home: home)
    let body: [String: Any] = [
      "server": ["label": server.label, "endpoint": server.endpoint],
      "files": files.map { ["path": $0.path, "why": $0.why.rawValue] },
    ]
    let data =
      (try? JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes, .sortedKeys]))
      ?? Data("{}".utf8)
    FileHandle.standardOutput.write(data + Data("\n".utf8))
    exit(0)
  }

  /// A pane on this Mac's own server: its Claude Code session is read here and the files are checked here.
  private static func finishLocal(_ pane: PaneReading) -> Never {
    var directories = pane.directories
    var touched: [PaneFiles.Touched] = []
    let claude = ClaudeSessions.directory
    if let session = PaneFiles.session(pids: pane.pids, claudeDirectory: claude) {
      let transcript = PaneFiles.transcript(sessionID: session.id, claudeDirectory: claude)
      touched = transcript.touched
      for directory in [session.directory, transcript.directory].compactMap({ $0 }) where !directory.isEmpty {
        directories.removeAll { $0 == directory }
        directories.insert(directory, at: 0)
      }
    }

    let files = PaneFiles.rank(text: pane.text, directories: directories, touched: touched)
    let body: [String: Any] = ["files": files.map { ["path": $0.path, "why": $0.why.rawValue] }]
    let data =
      (try? JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes])) ?? Data("{}".utf8)
    FileHandle.standardOutput.write(data + Data("\n".utf8))
    exit(0)
  }

  /// The pane's screen text (its end, when it is longer than `screenBytes`), the pids and working directories of
  /// its processes, and its home, through `call(method, input)`. Nil when the screen cannot be read.
  static func readPane(call: (String, [String: Any]) -> [String: Any]?) -> PaneReading? {
    guard let screen = call("format", ["format": "text", "trim": true, "unwrap": true, "max_bytes": screenBytes]),
      var text = screen["content"] as? String
    else { return nil }
    // More than fits: the end of the output is what the person is looking at.
    if let id = screen["id"] as? NSNumber {
      let total = (screen["total"] as? NSNumber)?.intValue ?? text.utf8.count + screenBytes
      let offset = max(text.utf8.count, total - screenBytes)
      if let tail = call("blob_read", ["id": id, "offset": offset, "max_bytes": screenBytes])?["data"] as? String {
        text = tail
      }
    }

    let process = call("process", [:]) ?? [:]
    var pids: [Int32] = []
    var directories: [String] = []
    func note(_ entry: Any?) {
      guard let entry = entry as? [String: Any] else { return }
      if let pid = (entry["pid"] as? NSNumber)?.int32Value { pids.append(pid) }
      if let cwd = entry["cwd"] as? String, !cwd.isEmpty, !directories.contains(cwd) { directories.append(cwd) }
    }
    note(process["foreground"])
    (process["ancestors"] as? [Any])?.forEach(note)
    note(process["child"])
    if let pwd = call("pwd", [:])?["pwd"] as? String, let path = URL(string: pwd)?.path, !path.isEmpty,
      !directories.contains(path)
    {
      directories.append(path)
    }
    let home = (process["home"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    return PaneReading(text: text, pids: pids, directories: directories, home: home)
  }

  private static func warn(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
  }
}
