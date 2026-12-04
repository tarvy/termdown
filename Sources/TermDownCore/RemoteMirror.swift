import Foundation

/// A per-preview folder on this Mac that mirrors the remote files a document needs, so the renderer can read them
/// as ordinary local files.
public struct RemoteMirror: Sendable {
  public let directory: URL

  public init(root: URL, id: String) {
    directory = root.appendingPathComponent(id, isDirectory: true)
  }

  /// Where a remote absolute path lands: `directory/root/<path without its leading slash>`.
  public func localPath(forRemote path: String) -> URL {
    // A control character cannot be sent to `rex cp`; it is replaced so the result is still inside the mirror.
    let safe = String(String.UnicodeScalarView(path.unicodeScalars.map { RemoteMirror.isControl($0) ? "_" : $0 }))
    return URL(
      fileURLWithPath: directory.path + "/root/" + RemoteMirror.normalizedSegments(safe).joined(separator: "/"))
  }

  public func create() throws {
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
  }

  public func remove() {
    try? FileManager.default.removeItem(at: directory)
  }

  public static let maxImageBytes: Int64 = 20 * 1_048_576
  static let maxImages = 100
  static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "svg"]

  /// The remote absolute paths of the local images a document refers to, once each, in document order.
  public static func imageReferences(in markdown: String, documentPath: String) -> [String] {
    let directory = (documentPath as NSString).deletingLastPathComponent
    var seen = Set<String>()
    var result: [String] = []
    for source in sources(in: markdown) {
      guard let path = remotePath(for: source, directory: directory), seen.insert(path).inserted else { continue }
      result.append(path)
      if result.count == maxImages { break }
    }
    return result
  }

  /// One `rex cp` per remote directory, in the order the directories first appear.
  public static func copyArguments(server: RexServer, remotePaths: [String], mirror: RemoteMirror) -> [[String]] {
    var order: [String] = []
    var groups: [String: [String]] = [:]
    for path in remotePaths {
      let directory = (path as NSString).deletingLastPathComponent
      if groups[directory] == nil { order.append(directory) }
      groups[directory, default: []].append(path)
    }
    return order.map { directory in
      server.rexArguments(
        ["cp"] + groups[directory, default: []].map { ":" + $0 } + [mirror.localPath(forRemote: directory).path + "/"])
    }
  }

  /// The argv for one file. `rex cp` copies nothing when one source is missing, so callers fall back to this for a
  /// group that failed.
  public static func singleCopyArguments(server: RexServer, remotePath: String, mirror: RemoteMirror) -> [String] {
    let directory = (remotePath as NSString).deletingLastPathComponent
    return server.rexArguments(["cp", ":" + remotePath, mirror.localPath(forRemote: directory).path + "/"])
  }

  // MARK: Scanning

  // Capture group 1 (or 2 / 3) holds the source. Angle-bracketed destinations may contain spaces.
  private static let patterns: [(NSRegularExpression, srcset: Bool)] = [
    (#"!\[[^\]]*\]\(\s*(?:<([^>\n]*)>|([^\s)]+))"#, false),
    (#"(?m)^ {0,3}\[[^\]\n]+\]:\s*(?:<([^>\n]*)>|(\S+))"#, false),
    (#"(?i)<img\b[^>]*?\bsrc\s*=\s*(?:"([^"]*)"|'([^']*)')"#, false),
    (#"(?i)<source\b[^>]*?\bsrcset\s*=\s*(?:"([^"]*)"|'([^']*)')"#, true),
  ].map { (try! NSRegularExpression(pattern: $0.0), $0.1) }

  private static func sources(in markdown: String) -> [String] {
    let text = markdown as NSString
    var found: [(location: Int, source: String)] = []
    for (regex, isSrcset) in patterns {
      for match in regex.matches(in: markdown, range: NSRange(location: 0, length: text.length)) {
        guard
          let range = (1..<match.numberOfRanges).map({ match.range(at: $0) }).first(where: { $0.location != NSNotFound }
          )
        else { continue }
        var value = text.substring(with: range)
        if isSrcset {
          value =
            value.split(separator: ",").first?.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" })
            .first.map(String.init) ?? ""
        }
        found.append((match.range.location, value))
      }
    }
    return found.sorted { $0.location < $1.location }.map(\.source)
  }

  private static func remotePath(for source: String, directory: String) -> String? {
    var value = source.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty, !value.hasPrefix("#"), !value.hasPrefix("//"), !hasScheme(value) else { return nil }
    if let cut = value.firstIndex(where: { $0 == "#" || $0 == "?" }) { value = String(value[..<cut]) }
    value = value.removingPercentEncoding ?? value
    guard !value.isEmpty, !value.unicodeScalars.contains(where: isControl) else { return nil }
    let joined = value.hasPrefix("/") ? value : directory + "/" + value
    let parts = normalizedSegments(joined)
    guard let last = parts.last, let dot = last.lastIndex(of: ".") else { return nil }
    guard imageExtensions.contains(last[last.index(after: dot)...].lowercased()) else { return nil }
    return "/" + parts.joined(separator: "/")
  }

  private static func isControl(_ scalar: Unicode.Scalar) -> Bool {
    scalar.value < 0x20 || scalar.value == 0x7f
  }

  /// The path's segments with empty and `.` dropped and `..` resolved, clamped at the top.
  private static func normalizedSegments(_ path: String) -> [Substring] {
    var parts: [Substring] = []
    for part in path.split(separator: "/", omittingEmptySubsequences: true) {
      if part == "." { continue }
      if part == ".." {
        if !parts.isEmpty { parts.removeLast() }
      } else {
        parts.append(part)
      }
    }
    return parts
  }

  private static func hasScheme(_ value: String) -> Bool {
    guard let colon = value.firstIndex(of: ":"), let first = value.first, first.isASCII, first.isLetter else {
      return false
    }
    return value[..<colon].allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "+-.".contains($0)) }
  }
}
