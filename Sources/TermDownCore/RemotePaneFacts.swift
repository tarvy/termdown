import Foundation

/// Ranks a remote pane's Markdown files from what the helper's probe found on the host, with the same rules a local
/// pane uses.
public enum RemotePaneFacts {
  /// The probe to send: the Markdown-looking words in `text`, each once, in the order they appear.
  public static func request(text: String, pids: [Int32], directories: [String], home: String) -> RemoteProbeRequest {
    var seen = Set<String>()
    let tokens = PaneFiles.tokens(in: text).map(\.token).filter { seen.insert($0).inserted }
    return RemoteProbeRequest(
      pids: pids, directories: directories, home: home, tokens: tokens, claudeDir: nil,
      searchTime: PaneFiles.searchTime, transcriptTail: PaneFiles.transcriptTail)
  }

  /// The files, best guess first. `result.files` holds every path the helper found, mapped to its resolved path, and
  /// `result.search` holds partial-path hits keyed by suffix.
  public static func rank(text: String, result: RemoteProbeResult, home: String) -> [PaneFile] {
    PaneFiles.rank(
      text: text, directories: result.directories,
      touched: result.touched.map { PaneFiles.Touched(path: $0.path, wrote: $0.wrote) }, home: home,
      exists: { result.files[$0] != nil || result.files.values.contains($0) },
      resolve: { result.files[$0] ?? $0 },
      search: { _, suffixes in result.search.filter { suffixes.contains($0.key) } })
  }
}
