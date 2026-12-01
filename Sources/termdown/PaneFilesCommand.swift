import Foundation
import TermDownCore

/// `termdown pane-files --block <block> [--session <session>]`: the Markdown files a Rex pane is about, best guess
/// first, as JSON: `{"files":[{"path":…,"why":"on screen"|"edited"|"read"}]}`. The Review Markdown action in Rex
/// (Cmd-Shift-R) runs it, so it is left out of the usage text.
enum PaneFilesCommand {
  static let command = "pane-files"
  static let usage = "usage: termdown pane-files --block <block> [--session <session>]"
  static let terminal = "com.superlogical.terminal"
  /// How much of the pane's screen and scrollback is read, from its end.
  static let screenBytes = 200_000

  static func run(_ arguments: [String]) -> Never {
    var options: [String: String] = [:]
    var index = 0
    while index + 1 < arguments.count, arguments[index].hasPrefix("--") {
      options[String(arguments[index].dropFirst(2))] = arguments[index + 1]
      index += 2
    }
    guard index == arguments.count, let block = options["block"], !block.isEmpty else { fail(usage, status: 64) }
    guard let rex = OpenCommand.rexExecutable() else { fail("termdown: rex was not found", status: 1) }
    let runner = ProcessRunner(timeout: 10)
    func call(_ method: String, _ input: [String: Any] = [:]) -> [String: Any]? {
      var command = ["block", "call", "-b", block]
      if let session = options["session"], !session.isEmpty { command += ["-s", session] }
      let json = (try? JSONSerialization.data(withJSONObject: input)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
      guard let result = try? runner.run(rex, command + [method, json]), result.status == 0 else { return nil }
      return try? JSONSerialization.jsonObject(with: result.stdout) as? [String: Any]
    }

    guard let screen = call("format", ["format": "text", "trim": true, "unwrap": true, "max_bytes": screenBytes]),
      var text = screen["content"] as? String
    else { fail("termdown: could not read the pane \(block)", status: 1) }
    // More than fits: the end of the output is what the person is looking at.
    if let id = screen["id"] as? NSNumber {
      let total = (screen["total"] as? NSNumber)?.intValue ?? text.utf8.count + screenBytes
      let offset = max(text.utf8.count, total - screenBytes)
      if let tail = call("blob_read", ["id": id, "offset": offset, "max_bytes": screenBytes])?["data"] as? String {
        text = tail
      }
    }

    let process = call("process") ?? [:]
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
    if let pwd = call("pwd")?["pwd"] as? String, let path = URL(string: pwd)?.path, !path.isEmpty,
      !directories.contains(path)
    {
      directories.append(path)
    }

    var touched: [PaneFiles.Touched] = []
    let claude = ClaudeSessions.directory
    if let session = PaneFiles.session(pids: pids, claudeDirectory: claude) {
      let transcript = PaneFiles.transcript(sessionID: session.id, claudeDirectory: claude)
      touched = transcript.touched
      for directory in [session.directory, transcript.directory].compactMap({ $0 }) where !directory.isEmpty {
        directories.removeAll { $0 == directory }
        directories.insert(directory, at: 0)
      }
    }

    let files = PaneFiles.rank(text: text, directories: directories, touched: touched)
    let body: [String: Any] = ["files": files.map { ["path": $0.path, "why": $0.why.rawValue] }]
    let data = (try? JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes])) ?? Data("{}".utf8)
    FileHandle.standardOutput.write(data + Data("\n".utf8))
    exit(0)
  }
}
