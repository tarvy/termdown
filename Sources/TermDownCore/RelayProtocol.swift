import Foundation

/// The byte stream between this Mac and a remote helper is a sequence of frames: one type byte, a four-byte
/// big-endian payload length, then the payload.
public enum RelayFrameType: UInt8, Sendable {
  case hello = 0x01
  case welcome = 0x02
  case refuse = 0x03
  case input = 0x10
  case output = 0x11
  case control = 0x20
}

public struct RelayFrame: Equatable, Sendable {
  public var type: RelayFrameType
  public var payload: Data

  public init(_ type: RelayFrameType, _ payload: Data) {
    self.type = type
    self.payload = payload
  }

  public var encoded: Data {
    var out = Data(capacity: 5 + payload.count)
    out.append(type.rawValue)
    let length = UInt32(truncatingIfNeeded: payload.count)
    out.append(contentsOf: [
      UInt8(length >> 24), UInt8((length >> 16) & 0xff), UInt8((length >> 8) & 0xff), UInt8(length & 0xff),
    ])
    out.append(payload)
    return out
  }
}

public enum RelayProtocol {
  public static let version = 1
  public static let maxPayload = 1_048_576
  public static let chunkSize = 65_536
  public static let helloLimit = 4096
  public static let helloTimeout: TimeInterval = 5
  public static let probeAcceptDeadline: TimeInterval = 6
  public static let previewAcceptDeadline: TimeInterval = 7
  public static let forwardDeadline: TimeInterval = 4
  public static let maxConnections = 16
  public static let pingInterval: TimeInterval = 10
  public static let silenceLimit: TimeInterval = 30

  /// Splits `bytes` into frames of at most `chunkSize` bytes each.
  public static func dataFrames(_ type: RelayFrameType, _ bytes: Data) -> [RelayFrame] {
    var frames: [RelayFrame] = []
    var offset = bytes.startIndex
    while offset < bytes.endIndex {
      let end = bytes.index(offset, offsetBy: chunkSize, limitedBy: bytes.endIndex) ?? bytes.endIndex
      frames.append(RelayFrame(type, Data(bytes[offset..<end])))
      offset = end
    }
    return frames
  }
}

public enum RelayFrameError: Error, Equatable {
  case unknownType(UInt8)
  case tooLarge(Int)
  case helloTooLarge(Int)
  case notHelloFirst
}

public struct RelayFrameReader {
  private var buffer: [UInt8] = []
  private var expectsHello: Bool

  public init(expectsHelloFirst: Bool) {
    expectsHello = expectsHelloFirst
  }

  /// Adds bytes and returns every frame now complete, in order. Throws as soon as a type byte or length is bad.
  public mutating func feed(_ bytes: Data) throws -> [RelayFrame] {
    buffer.append(contentsOf: bytes)
    var frames: [RelayFrame] = []
    while let first = buffer.first {
      guard let type = RelayFrameType(rawValue: first) else { throw RelayFrameError.unknownType(first) }
      if expectsHello && type != .hello { throw RelayFrameError.notHelloFirst }
      guard buffer.count >= 5 else { break }
      let length = buffer[1..<5].reduce(0) { ($0 << 8) | Int($1) }
      if expectsHello {
        if length > RelayProtocol.helloLimit { throw RelayFrameError.helloTooLarge(length) }
      } else if length > RelayProtocol.maxPayload {
        throw RelayFrameError.tooLarge(length)
      }
      guard buffer.count >= 5 + length else { break }
      frames.append(RelayFrame(type, Data(buffer[5..<(5 + length)])))
      buffer.removeFirst(5 + length)
      expectsHello = false
    }
    return frames
  }
}

public struct RemoteFileState: Codable, Equatable, Sendable {
  public var path: String
  public var exists: Bool
  public var size: Int64?
  public var mtimeNs: Int64?

  public init(path: String, exists: Bool, size: Int64? = nil, mtimeNs: Int64? = nil) {
    self.path = path
    self.exists = exists
    self.size = size
    self.mtimeNs = mtimeNs
  }

  enum CodingKeys: String, CodingKey {
    case path, exists, size
    case mtimeNs = "mtime_ns"
  }
}

public struct RelayHello: Codable, Equatable, Sendable {
  public var protocolVersion: Int
  public var role: String
  public var id: String
  public var token: String
  public var helper: String
  public var python: String
  public var rows: Int?
  public var cols: Int?
  public var xpx: Int?
  public var ypx: Int?
  public var term: String?
  public var rexBlock: String?
  public var home: String?
  public var file: RemoteFileState?

  public init(
    protocolVersion: Int = RelayProtocol.version, role: String, id: String, token: String, helper: String,
    python: String, rows: Int? = nil, cols: Int? = nil, xpx: Int? = nil, ypx: Int? = nil, term: String? = nil,
    rexBlock: String? = nil, home: String? = nil, file: RemoteFileState? = nil
  ) {
    self.protocolVersion = protocolVersion
    self.role = role
    self.id = id
    self.token = token
    self.helper = helper
    self.python = python
    self.rows = rows
    self.cols = cols
    self.xpx = xpx
    self.ypx = ypx
    self.term = term
    self.rexBlock = rexBlock
    self.home = home
    self.file = file
  }

  enum CodingKeys: String, CodingKey {
    case protocolVersion = "protocol"
    case role, id, token, helper, python, rows, cols, xpx, ypx, term
    case rexBlock = "rex_block"
    case home, file
  }
}

public enum RelayRefusal: String, Codable, Sendable {
  case token
  case protocolVersion = "protocol"
  case role
  case id
  case late
}

public struct RelayExpectation: Sendable {
  public let id: String
  public let role: String
  public let token: String

  public init(id: String, role: String, token: String) {
    self.id = id
    self.role = role
    self.token = token
  }

  /// The first reason to refuse `hello`, or nil when it matches. The token is compared in constant time.
  public func check(_ hello: RelayHello) -> RelayRefusal? {
    if !Self.constantTimeEqual(Array(hello.token.utf8), Array(token.utf8)) { return .token }
    if hello.protocolVersion != RelayProtocol.version { return .protocolVersion }
    if hello.role != role { return .role }
    if hello.id != id { return .id }
    return nil
  }

  private static func constantTimeEqual(_ a: [UInt8], _ b: [UInt8]) -> Bool {
    var diff = a.count ^ b.count
    for i in 0..<max(a.count, b.count) {
      diff |= Int((i < a.count ? a[i] : 0) ^ (i < b.count ? b[i] : 0))
    }
    return diff == 0
  }
}

public struct RemoteProbeRequest: Codable, Equatable, Sendable {
  public var pids: [Int32]
  public var directories: [String]
  public var home: String
  public var tokens: [String]
  public var claudeDir: String?
  public var searchTime: Double
  public var transcriptTail: Int

  public init(
    pids: [Int32], directories: [String], home: String, tokens: [String], claudeDir: String?, searchTime: Double,
    transcriptTail: Int
  ) {
    self.pids = pids
    self.directories = directories
    self.home = home
    self.tokens = tokens
    self.claudeDir = claudeDir
    self.searchTime = searchTime
    self.transcriptTail = transcriptTail
  }

  enum CodingKeys: String, CodingKey {
    case pids, directories, home, tokens
    case claudeDir = "claude_dir"
    case searchTime = "search_time"
    case transcriptTail = "transcript_tail"
  }
}

public struct RemoteProbeResult: Codable, Equatable, Sendable {
  public struct Touched: Codable, Equatable, Sendable {
    public var path: String
    public var wrote: Bool

    public init(path: String, wrote: Bool) {
      self.path = path
      self.wrote = wrote
    }
  }

  public var sessionID: String?
  public var sessionDirectory: String?
  public var transcriptDirectory: String?
  public var touched: [Touched]
  public var directories: [String]
  public var files: [String: String]
  public var search: [String: String]

  public init(
    sessionID: String?, sessionDirectory: String?, transcriptDirectory: String?, touched: [Touched],
    directories: [String], files: [String: String], search: [String: String]
  ) {
    self.sessionID = sessionID
    self.sessionDirectory = sessionDirectory
    self.transcriptDirectory = transcriptDirectory
    self.touched = touched
    self.directories = directories
    self.files = files
    self.search = search
  }

  enum CodingKeys: String, CodingKey {
    case session
    case transcriptDirectory = "transcript_directory"
    case touched, directories, files, search
  }

  private struct Session: Codable {
    var id: String?
    var directory: String?
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let session = try c.decodeIfPresent(Session.self, forKey: .session)
    sessionID = session?.id
    sessionDirectory = session?.directory
    transcriptDirectory = try c.decodeIfPresent(String.self, forKey: .transcriptDirectory)
    touched = try c.decode([Touched].self, forKey: .touched)
    directories = try c.decode([String].self, forKey: .directories)
    files = try c.decode([String: String].self, forKey: .files)
    search = try c.decode([String: String].self, forKey: .search)
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    if sessionID == nil && sessionDirectory == nil {
      try c.encodeNil(forKey: .session)
    } else {
      try c.encode(Session(id: sessionID, directory: sessionDirectory), forKey: .session)
    }
    try c.encodeIfPresent(transcriptDirectory, forKey: .transcriptDirectory)
    try c.encode(touched, forKey: .touched)
    try c.encode(directories, forKey: .directories)
    try c.encode(files, forKey: .files)
    try c.encode(search, forKey: .search)
  }
}

/// A message carried as the JSON payload of a CONTROL frame: an object with a `type` and the fields flat beside it.
public enum RelayControl: Equatable, Sendable {
  case resize(rows: Int, cols: Int, xpx: Int, ypx: Int)
  case watch(paths: [String])
  case changed(path: String, size: Int64, mtimeNs: Int64)
  case gone(path: String)
  case ping(seq: Int)
  case pong(seq: Int)
  case probe(RemoteProbeRequest)
  case probeResult(RemoteProbeResult)
  case bye(reason: String, message: String?)

  public var json: Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    // Encoding these plain value types cannot fail.
    return (try? encoder.encode(Wire(self))) ?? Data("{}".utf8)
  }

  public init(json: Data) throws {
    self = try JSONDecoder().decode(Wire.self, from: json).control
  }

  private struct Wire: Codable {
    let control: RelayControl

    init(_ control: RelayControl) { self.control = control }

    enum Key: String, CodingKey {
      case type, rows, cols, xpx, ypx, paths, path, size, seq, reason, message
      case mtimeNs = "mtime_ns"
    }

    init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: Key.self)
      let type = try c.decode(String.self, forKey: .type)
      switch type {
      case "resize":
        control = .resize(
          rows: try c.decode(Int.self, forKey: .rows), cols: try c.decode(Int.self, forKey: .cols),
          xpx: try c.decode(Int.self, forKey: .xpx), ypx: try c.decode(Int.self, forKey: .ypx))
      case "watch": control = .watch(paths: try c.decode([String].self, forKey: .paths))
      case "changed":
        control = .changed(
          path: try c.decode(String.self, forKey: .path), size: try c.decode(Int64.self, forKey: .size),
          mtimeNs: try c.decode(Int64.self, forKey: .mtimeNs))
      case "gone": control = .gone(path: try c.decode(String.self, forKey: .path))
      case "ping": control = .ping(seq: try c.decode(Int.self, forKey: .seq))
      case "pong": control = .pong(seq: try c.decode(Int.self, forKey: .seq))
      case "probe": control = .probe(try RemoteProbeRequest(from: decoder))
      case "probe-result": control = .probeResult(try RemoteProbeResult(from: decoder))
      case "bye":
        control = .bye(
          reason: try c.decode(String.self, forKey: .reason),
          message: try c.decodeIfPresent(String.self, forKey: .message))
      default:
        throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "unknown control type \(type)")
      }
    }

    func encode(to encoder: Encoder) throws {
      var c = encoder.container(keyedBy: Key.self)
      switch control {
      case .resize(let rows, let cols, let xpx, let ypx):
        try c.encode("resize", forKey: .type)
        try c.encode(rows, forKey: .rows)
        try c.encode(cols, forKey: .cols)
        try c.encode(xpx, forKey: .xpx)
        try c.encode(ypx, forKey: .ypx)
      case .watch(let paths):
        try c.encode("watch", forKey: .type)
        try c.encode(paths, forKey: .paths)
      case .changed(let path, let size, let mtimeNs):
        try c.encode("changed", forKey: .type)
        try c.encode(path, forKey: .path)
        try c.encode(size, forKey: .size)
        try c.encode(mtimeNs, forKey: .mtimeNs)
      case .gone(let path):
        try c.encode("gone", forKey: .type)
        try c.encode(path, forKey: .path)
      case .ping(let seq):
        try c.encode("ping", forKey: .type)
        try c.encode(seq, forKey: .seq)
      case .pong(let seq):
        try c.encode("pong", forKey: .type)
        try c.encode(seq, forKey: .seq)
      case .probe(let request):
        try c.encode("probe", forKey: .type)
        try request.encode(to: encoder)
      case .probeResult(let result):
        try c.encode("probe-result", forKey: .type)
        try result.encode(to: encoder)
      case .bye(let reason, let message):
        try c.encode("bye", forKey: .type)
        try c.encode(reason, forKey: .reason)
        try c.encodeIfPresent(message, forKey: .message)
      }
    }
  }
}
