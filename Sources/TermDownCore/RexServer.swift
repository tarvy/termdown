import Foundation

/// One Rex server as TermDown addresses it: by the label `rex -S` takes, or none for this Mac's own server.
public struct RexServer: Codable, Equatable, Sendable {
  /// The oldest Rex API revision TermDown's remote features support.
  public static let minimumAPIRevision = 23

  public var label: String
  public var endpoint: String
  public var instanceID: String
  public var hostID: String?
  public var apiRevision: Int
  public var isLocal: Bool

  public init(label: String, endpoint: String, instanceID: String, hostID: String?, apiRevision: Int, isLocal: Bool) {
    self.label = label
    self.endpoint = endpoint
    self.instanceID = instanceID
    self.hostID = hostID
    self.apiRevision = apiRevision
    self.isLocal = isLocal
  }

  /// Reads the identity out of `rex whoami --json` output; nil when a required field is missing.
  public static func fromWhoami(_ data: Data, label: String, isLocal: Bool) -> RexServer? {
    guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
      let endpoint = object["endpoint"] as? String,
      let instanceID = object["instance_id"] as? String,
      let revision = object["api_revision"] as? Int
    else { return nil }
    return RexServer(
      label: label, endpoint: endpoint, instanceID: instanceID, hostID: object["host_id"] as? String,
      apiRevision: revision, isLocal: isLocal)
  }

  /// The arguments for a `rex` call aimed at this server.
  public func rexArguments(_ rest: [String]) -> [String] {
    isLocal ? rest : ["-S", label] + rest
  }
}

/// What TermDown remembers between runs: which server each session lives on, what is known about each server,
/// and which helper build is installed there.
public struct RexServerCache: Codable, Equatable, Sendable {
  public struct SessionEntry: Codable, Equatable, Sendable {
    public var instance: String
    public var checked: Double

    public init(instance: String, checked: Double) {
      self.instance = instance
      self.checked = checked
    }
  }

  public struct HelperEntry: Codable, Equatable, Sendable {
    public var hash: String
    public var python: String

    public init(hash: String, python: String) {
      self.hash = hash
      self.python = python
    }
  }

  public struct ServerEntry: Codable, Equatable, Sendable {
    public var label: String
    public var endpoint: String
    public var hostID: String?
    public var apiRevision: Int
    public var helper: HelperEntry?

    public init(label: String, endpoint: String, hostID: String?, apiRevision: Int, helper: HelperEntry? = nil) {
      self.label = label
      self.endpoint = endpoint
      self.hostID = hostID
      self.apiRevision = apiRevision
      self.helper = helper
    }
  }

  /// Entries older than this are dropped when a session is remembered.
  static let maximumAge: TimeInterval = 30 * 86_400

  /// Keyed by session id.
  public var sessions: [String: SessionEntry] = [:]
  /// Keyed by the server's `instance_id`.
  public var servers: [String: ServerEntry] = [:]

  public init() {}

  /// An empty cache when the file is missing or unreadable.
  public static func load(_ url: URL) -> RexServerCache {
    guard let data = try? Data(contentsOf: url),
      let cache = try? JSONDecoder().decode(RexServerCache.self, from: data)
    else { return RexServerCache() }
    return cache
  }

  /// Writes atomically with mode 0600, creating the directory 0700.
  public func save(_ url: URL) throws {
    let manager = FileManager.default
    try manager.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let data = try encoder.encode(self)
    let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
    guard manager.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
      throw CocoaError(.fileWriteUnknown)
    }
    do {
      if rename(temporary.path, url.path) != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    } catch {
      try? manager.removeItem(at: temporary)
      throw error
    }
  }

  /// The server a session was last seen on. A server with no label is this Mac's own.
  public func server(session: String) -> RexServer? {
    guard let entry = sessions[session], let known = servers[entry.instance] else { return nil }
    return RexServer(
      label: known.label, endpoint: known.endpoint, instanceID: entry.instance, hostID: known.hostID,
      apiRevision: known.apiRevision, isLocal: known.label.isEmpty)
  }

  public mutating func remember(session: String, server: RexServer, now: Date) {
    let stamp = now.timeIntervalSince1970
    sessions = sessions.filter { stamp - $0.value.checked <= Self.maximumAge }
    sessions[session] = SessionEntry(instance: server.instanceID, checked: stamp)
    servers[server.instanceID] = ServerEntry(
      label: server.label, endpoint: server.endpoint, hostID: server.hostID, apiRevision: server.apiRevision,
      helper: servers[server.instanceID]?.helper)
  }

  public mutating func forget(session: String) {
    sessions[session] = nil
  }

  /// Records the helper installed on a server already remembered with `remember`; an unknown instance is ignored.
  public mutating func recordHelper(instance: String, hash: String, python: String) {
    guard var entry = servers[instance] else { return }
    entry.helper = HelperEntry(hash: hash, python: python)
    servers[instance] = entry
  }

  public func helper(instance: String) -> HelperEntry? {
    servers[instance]?.helper
  }
}
