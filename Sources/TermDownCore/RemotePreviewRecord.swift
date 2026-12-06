import Foundation

/// What a running `termdown remote-preview` has set up, kept on disk so `doctor` and later previews can find what a
/// process that died without cleaning up left behind.
public struct RemotePreviewRecord: Codable, Equatable, Sendable {
  public struct Forward: Codable, Equatable, Sendable {
    /// The forward's id (its tunnel block), once `forward ls` has named it.
    public var id: String?
    /// The port the forward listens on, on the host; nil while the forward is still starting.
    public var port: Int?
    /// The `rex forward share` child on this Mac.
    public var pid: Int32
    /// The session the forward lives in: the host's `termdown` session, not the person's.
    public var session: String?
    /// The port on this Mac the forward connects to, so `doctor` can find a forward whose own port was never read.
    public var localPort: Int?

    enum CodingKeys: String, CodingKey {
      case id, port, pid, session
      case localPort = "local_port"
    }

    public init(id: String?, port: Int?, pid: Int32, session: String? = nil, localPort: Int? = nil) {
      self.id = id
      self.port = port
      self.pid = pid
      self.session = session
      self.localPort = localPort
    }
  }

  public var id: String
  public var pid: Int32
  /// Seconds since 1970.
  public var started: Int
  public var server: String
  public var endpoint: String
  public var session: String
  public var anchor: String
  /// The relay pane's block, once it is split.
  public var relay: String?
  public var file: String
  public var forward: Forward?
  public var viewerPID: Int32?
  public var mirror: String

  enum CodingKeys: String, CodingKey {
    case id, pid, started, server, endpoint, session, anchor, relay, file, forward, mirror
    case viewerPID = "viewer_pid"
  }

  public init(
    id: String, pid: Int32, started: Int, server: String, endpoint: String, session: String, anchor: String,
    relay: String?, file: String, forward: Forward?, viewerPID: Int32?, mirror: String
  ) {
    self.id = id
    self.pid = pid
    self.started = started
    self.server = server
    self.endpoint = endpoint
    self.session = session
    self.anchor = anchor
    self.relay = relay
    self.file = file
    self.forward = forward
    self.viewerPID = viewerPID
    self.mirror = mirror
  }

  private static func url(id: String, in directory: URL) -> URL {
    directory.appendingPathComponent("\(id).json")
  }

  /// Writes `<id>.json` (0600) in `directory`, creating the directory (0700) when needed.
  public func save(in directory: URL) throws {
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    try PrivateFile.write(try encoder.encode(self), to: Self.url(id: id, in: directory))
  }

  /// Every readable record in `directory`; unreadable files are skipped.
  public static func loadAll(in directory: URL) -> [RemotePreviewRecord] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    return names.filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }.sorted().compactMap { name in
      guard let data = FileManager.default.contents(atPath: directory.appendingPathComponent(name).path) else {
        return nil
      }
      return try? JSONDecoder().decode(RemotePreviewRecord.self, from: data)
    }
  }

  public func remove(in directory: URL) {
    try? FileManager.default.removeItem(at: Self.url(id: id, in: directory))
  }

  /// Whether the process that wrote the record is still running.
  /// Whether the record's own process still runs: its pid is alive and still names a termdown process, so a pid
  /// reused by another program does not keep a dead record from being reported.
  public var isAlive: Bool {
    Self.isTermdown(pid: pid, name: Self.processName)
  }

  /// Whether `pid` runs and `name` calls it termdown. A process whose name cannot be read counts by its pid alone.
  static func isTermdown(pid: Int32, name: (Int32) -> String?) -> Bool {
    guard kill(pid, 0) == 0 || errno == EPERM else { return false }
    guard let name = name(pid) else { return true }
    return name == "termdown"
  }

  static func processName(_ pid: Int32) -> String? {
    var buffer = [CChar](repeating: 0, count: 256)
    guard proc_name(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
    return String(cString: buffer)
  }

  /// Removes the mirror of each record whose process is gone. The records stay for `doctor` to report. A mirror path
  /// that is not inside `mirrorRoot` is never removed.
  public static func sweepDeadMirrors(
    records directory: URL, mirrorRoot: URL, isAlive: (RemotePreviewRecord) -> Bool = { $0.isAlive }
  ) {
    let root = mirrorRoot.standardizedFileURL.resolvingSymlinksInPath().path + "/"
    for record in loadAll(in: directory) where !isAlive(record) {
      let mirror = URL(fileURLWithPath: record.mirror).standardizedFileURL.resolvingSymlinksInPath()
      guard mirror.path.hasPrefix(root) else { continue }
      try? FileManager.default.removeItem(at: mirror)
    }
  }

  /// Removes the record and its mirror, once nothing of the preview is left. A mirror path that is not inside
  /// `mirrorRoot` is never removed.
  public func discard(in directory: URL, mirrorRoot: URL) {
    let root = mirrorRoot.standardizedFileURL.resolvingSymlinksInPath().path + "/"
    let mirror = URL(fileURLWithPath: self.mirror).standardizedFileURL.resolvingSymlinksInPath()
    if mirror.path.hasPrefix(root) { try? FileManager.default.removeItem(at: mirror) }
    remove(in: directory)
  }

  /// Whether `pid` names a running process.
  public static func isRunning(_ pid: Int32) -> Bool {
    pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)
  }

  /// The message for an accept that ended without a connection passing. A protocol refusal is named first, since
  /// it is the one the person can act on.
  public static func acceptFailureMessage(
    _ failure: RelayListener.AcceptFailure, host: String, lastLine: String?, protocolSeen: Int?
  ) -> String {
    if let version = protocolSeen {
      return RemoteProbeError.protocolMismatch(host: host, version: version).description
    }
    if case .cancelled = failure {
      return "termdown: the helper on \(host) did not connect" + (lastLine.map { " (\($0))" } ?? "")
    }
    return RemoteProbeError.notConnected(host: host, reason: RemoteProbe.reason(failure)).description
  }

  /// The last line of `screen` with anything but whitespace on it, trimmed.
  public static func lastLine(of screen: String) -> String? {
    screen.split(whereSeparator: \.isNewline).reversed().lazy
      .map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
  }
}

/// What `termdown doctor` says about remote previews: records whose process died without cleaning up, and what is
/// remembered about each remote host. Nothing is installed, forwarded, created or closed on a host; the only change
/// is the caller removing the local records of previews with nothing left.
public enum RemoteDoctor {
  public struct Report: Equatable, Sendable {
    public var lines: [DiagnosticLine]
    /// Dead records with nothing left open: their forward is not listed and none of their processes runs. The
    /// caller removes them, so `doctor` reports each one once.
    public var finished: [RemotePreviewRecord]
  }

  /// `records` are the ones whose process is gone. `forward` says what the record's host lists for its forward.
  /// `isRunning` says whether a child pid is still alive.
  public static func report(
    records: [RemotePreviewRecord], cache: RexServerCache, forward: (RemotePreviewRecord) -> RexForward.Listing,
    isRunning: (Int32) -> Bool
  ) -> Report {
    var leftovers: [DiagnosticLine] = []
    var notes: [DiagnosticLine] = []
    var finished: [RemotePreviewRecord] = []
    for record in records {
      let place = "remote preview of \(record.server):\(record.file) ended without cleaning up"
      let listed = forward(record)
      let children = [("forward", record.forward?.pid), ("viewer", record.viewerPID)].compactMap { role, pid in
        pid.flatMap { isRunning($0) ? "\(role) \($0)" : nil }
      }
      if listed == .gone && children.isEmpty {
        finished.append(record)
        notes.append(
          DiagnosticLine(level: .info, text: place + "; nothing of it is left, so its record was removed"))
        continue
      }
      leftovers.append(DiagnosticLine(level: .fail, text: place))
      switch listed {
      case .listed(let id):
        leftovers.append(
          DiagnosticLine(level: .info, text: "close its forward with: rex -S \(record.server) forward close \(id)"))
      case .unmatched:
        let session = record.forward?.session ?? "termdown"
        leftovers.append(
          DiagnosticLine(
            level: .info,
            text:
              "\(record.server) lists forwards in \(session) that this record cannot be matched to; see them with: "
              + "rex -S \(record.server) forward ls -s \(session)"))
      case .noAnswer:
        leftovers.append(
          DiagnosticLine(level: .info, text: "\(record.server) did not answer; its forward may still be open"))
      case .gone:
        break
      }
      if !children.isEmpty {
        leftovers.append(
          DiagnosticLine(level: .info, text: "its processes are still running: " + children.joined(separator: ", ")))
      }
    }
    // A removed record's note comes before the verdict it led to.
    var lines = notes + leftovers
    if leftovers.isEmpty {
      lines.append(DiagnosticLine(level: .ok, text: "no leftover remote previews"))
    }
    for entry in cache.servers.values.filter({ !$0.label.isEmpty }).sorted(by: { $0.label < $1.label }) {
      var facts = ["Rex API \(entry.apiRevision)"]
      if let helper = entry.helper {
        facts.append("python3 \(helper.python)")
        facts.append(helper.hash == RemoteHelper.hash ? "helper current" : "helper outdated")
      } else {
        facts.append("helper not installed")
      }
      lines.append(DiagnosticLine(level: .info, text: "remote host \(entry.label): " + facts.joined(separator: ", ")))
      if let helper = entry.helper {
        lines.append(
          DiagnosticLine(
            level: .info,
            text:
              "\(entry.label) keeps termdown's helper at ~/.cache/termdown/termdown-helper-\(helper.hash).py "
              + "(remove it by hand if you no longer preview files there)"))
      }
    }
    return Report(lines: lines, finished: finished)
  }
}
