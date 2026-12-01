import Foundation

/// A Markdown file a Rex pane is about, and how that is known.
public struct PaneFile: Equatable, Sendable {
  public enum Why: String, Sendable {
    case onScreen = "on screen"
    case edited
    case read
  }

  public var path: String
  public var why: Why

  public init(path: String, why: Why) {
    self.path = path
    self.why = why
  }
}

/// Which Markdown files a pane is about, best guess first, worked out from the pane's text and its Claude Code
/// session's transcript. No model is asked: `termdown pane-files` and the Review Markdown action in Rex use it.
public enum PaneFiles {
  /// A file the session's transcript shows a tool call for.
  public struct Touched: Equatable, Sendable {
    public var path: String
    public var wrote: Bool

    public init(path: String, wrote: Bool) {
      self.path = path
      self.wrote = wrote
    }
  }

  /// How much of the end of a transcript is read.
  public static let transcriptTail = 12_000_000
  /// How long a partial path is looked for under the session's folders.
  public static let searchTime: TimeInterval = 1
  public static let limit = 200

  static func isMarkdown(_ path: String) -> Bool {
    let lower = path.lowercased()
    return lower.hasSuffix(".md") || lower.hasSuffix(".markdown")
  }

  /// The path-like words in `text` that name a Markdown file, with where each starts.
  static func tokens(in text: String) -> [(token: String, at: Int)] {
    let pattern = try! NSRegularExpression(pattern: "[A-Za-z0-9_.~/@+\\-]+")
    let source = text as NSString
    return pattern.matches(in: text, range: NSRange(location: 0, length: source.length)).compactMap { match in
      var token = source.substring(with: match.range)
      while token.hasSuffix(".") { token.removeLast() }
      return isMarkdown(token) ? (token, match.range.location) : nil
    }
  }

  /// The files, in order: those named in `text` (the one named last first), then those the session wrote or edited
  /// (newest first), then those it read. A relative path is tried in each of `directories`. A partial path, such as
  /// `day-1/thread.md`, is matched to a touched file that ends with it, else looked for with `search`; a bare name
  /// that resolves nowhere is dropped, because a search for `README.md` would find the wrong one.
  public static func rank(
    text: String, directories: [String], touched: [Touched], home: String = NSHomeDirectory(),
    exists: (String) -> Bool = { path in
      var isDirectory: ObjCBool = false
      return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
    },
    resolve: (String) -> String = { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path },
    search: ([String], Set<String>) -> [String: String] = PaneFiles.search
  ) -> [PaneFile] {
    var seen: [String: Int] = [:]
    var loose: [String: Int] = [:]
    for (word, at) in tokens(in: text) {
      var token = word
      if token.hasPrefix("~/") { token = home + token.dropFirst() }
      let candidates =
        token.hasPrefix("/")
        ? [token] : directories.map { URL(fileURLWithPath: $0).appendingPathComponent(token).standardizedFileURL.path }
      var path = candidates.first(where: exists)
      if path == nil, !token.hasPrefix("/") {
        var suffix = (token as NSString).standardizingPath
        while suffix.hasPrefix("./") || suffix.hasPrefix("../") || suffix.hasPrefix("/") {
          suffix = String(suffix.drop { $0 == "." }.drop { $0 == "/" })
        }
        path = touched.reversed().first { $0.path.hasSuffix("/" + suffix) && exists($0.path) }?.path
        if path == nil, suffix.contains("/") {
          loose[suffix] = at
          continue
        }
      }
      if let path { seen[resolve(path)] = at }
    }
    if !loose.isEmpty {
      for (suffix, path) in search(directories, Set(loose.keys)) where seen[resolve(path)] == nil {
        seen[resolve(path)] = loose[suffix]
      }
    }

    var files: [PaneFile] = []
    var listed = Set<String>()
    func add(_ path: String, _ why: PaneFile.Why) {
      guard !listed.contains(path), exists(path) else { return }
      listed.insert(path)
      files.append(PaneFile(path: path, why: why))
    }
    for (path, _) in seen.sorted(by: { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }) {
      add(path, .onScreen)
    }
    for wrote in [true, false] {
      for file in touched.reversed() where file.wrote == wrote { add(resolve(file.path), wrote ? .edited : .read) }
    }
    return Array(files.prefix(limit))
  }

  /// Files under `roots` whose path ends with one of `suffixes`, found within `searchTime`.
  public static func search(_ roots: [String], _ suffixes: Set<String>) -> [String: String] {
    var hits: [String: String] = [:]
    let names = Set(suffixes.map { ($0 as NSString).lastPathComponent })
    let skipped: Set<String> = [".git", "node_modules", ".build", ".venv"]
    let deadline = Date().addingTimeInterval(searchTime)
    for root in roots {
      guard
        let walker = FileManager.default.enumerator(
          at: URL(fileURLWithPath: root), includingPropertiesForKeys: nil, options: [], errorHandler: { _, _ in true })
      else { continue }
      for case let url as URL in walker {
        let name = url.lastPathComponent
        if skipped.contains(name) {
          walker.skipDescendants()
        } else if names.contains(name) {
          for suffix in suffixes where hits[suffix] == nil && url.path.hasSuffix("/" + suffix) { hits[suffix] = url.path }
        }
        if hits.count == suffixes.count || Date() > deadline { return hits }
      }
    }
    return hits
  }

  /// The Claude Code session one of `pids` runs, from its record in `claudeDirectory`/sessions: its id and the folder
  /// it started in.
  public static func session(pids: [Int32], claudeDirectory: URL) -> (id: String, directory: String?)? {
    for pid in pids {
      let file = claudeDirectory.appendingPathComponent("sessions/\(pid).json")
      guard let data = try? Data(contentsOf: file),
        let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let id = record["sessionId"] as? String, !id.isEmpty
      else { continue }
      return (id, record["cwd"] as? String)
    }
    return nil
  }

  /// The Markdown files the session's transcript shows a Read, Write or Edit of, oldest first, and the folder the
  /// session works in now (Claude Code prints paths relative to that, which is not always where it started).
  public static func transcript(sessionID: String, claudeDirectory: URL) -> (touched: [Touched], directory: String?) {
    let projects = claudeDirectory.appendingPathComponent("projects")
    let folders = (try? FileManager.default.contentsOfDirectory(atPath: projects.path)) ?? []
    var touched: [Touched] = []
    var directory: String?
    for folder in folders.sorted() {
      let file = projects.appendingPathComponent(folder).appendingPathComponent("\(sessionID).jsonl")
      guard let handle = try? FileHandle(forReadingFrom: file) else { continue }
      defer { try? handle.close() }
      let size = (try? handle.seekToEnd()) ?? 0
      let start = size > UInt64(transcriptTail) ? size - UInt64(transcriptTail) : 0
      try? handle.seek(toOffset: start)
      guard let data = try? handle.readToEnd() else { continue }
      var lines = data.split(separator: UInt8(ascii: "\n"))
      if start > 0, !lines.isEmpty { lines.removeFirst() }
      let cwdKey = Data(#""cwd""#.utf8)
      for line in lines.suffix(400).reversed() where line.range(of: cwdKey) != nil {
        if let entry = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
          let cwd = entry["cwd"] as? String, !cwd.isEmpty
        {
          directory = cwd
          break
        }
      }
      let toolUse = Data(#""tool_use""#.utf8)
      let markdown = Data(".m".utf8)
      for line in lines where line.range(of: toolUse) != nil && line.range(of: markdown) != nil {
        guard let entry = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
          let content = (entry["message"] as? [String: Any])?["content"] as? [[String: Any]]
        else { continue }
        for block in content where block["type"] as? String == "tool_use" {
          guard let name = block["name"] as? String, let path = (block["input"] as? [String: Any])?["file_path"] as? String,
            isMarkdown(path)
          else { continue }
          if ["Write", "Edit", "MultiEdit"].contains(name) {
            touched.append(Touched(path: path, wrote: true))
          } else if name == "Read" {
            touched.append(Touched(path: path, wrote: false))
          }
        }
      }
    }
    return (touched, directory)
  }
}
