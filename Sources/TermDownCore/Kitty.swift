import Foundation

public enum Kitty {
  private static let start = "\u{1b}_G"
  private static let end = "\u{1b}\\"

  /// The largest base64 payload one escape sequence carries; a longer direct payload goes out in chunks.
  public static let chunkSize = 4096

  public enum Medium: Equatable, Sendable {
    case temporaryFile(String)
    case sharedMemory(String)
    /// Pixels carried in the escape sequence itself, zlib-compressed (`o=z`), for a terminal that cannot read this
    /// machine's files or shared memory.
    case direct(DirectPixels)

    var transmission: String {
      switch self {
      case .temporaryFile: "t=t"
      case .sharedMemory: "t=s"
      case .direct: "t=d,o=z"
      }
    }

    var format: Int {
      switch self {
      case .temporaryFile, .sharedMemory: 32
      case .direct(let pixels): pixels.format
      }
    }

    var payload: String {
      switch self {
      case .temporaryFile(let path), .sharedMemory(let path): Data(path.utf8).base64EncodedString()
      case .direct(let pixels): pixels.compressed.base64EncodedString()
      }
    }
  }

  /// Raw pixels, zlib-compressed (RFC 1950). `format` is 24 for RGB or 32 for RGBA.
  public struct DirectPixels: Equatable, Sendable {
    public var format: Int
    public var compressed: Data

    public init(format: Int, compressed: Data) {
      self.format = format
      self.compressed = compressed
    }
  }

  public enum Quiet: Int, Sendable {
    case all = 0
    case errorsOnly = 1
    case none = 2
  }

  public static let beginSynchronizedUpdate = "\u{1b}[?2026h"
  public static let endSynchronizedUpdate = "\u{1b}[?2026l"

  public static func transmitRGBA(id: UInt32, width: Int, height: Int, medium: Medium, quiet: Quiet) -> String {
    command(
      "a=t,f=\(medium.format),s=\(width),v=\(height),\(medium.transmission),i=\(id),q=\(quiet.rawValue)",
      medium: medium, quiet: quiet)
  }

  /// Places an image over the pane. An image in a higher `layer` draws over one in a lower layer, so a replacement
  /// can go on top of the image it replaces while that one still shows beneath it.
  public static func place(
    id: UInt32, placement: UInt32, columns: Int, rows: Int, layer: Int32 = 0, quiet: Quiet
  ) -> String {
    let z = layer == 0 ? "" : "z=\(layer),"
    return "\(start)a=p,i=\(id),p=\(placement),c=\(columns),r=\(rows),\(z)C=1,q=\(quiet.rawValue)\(end)"
  }

  public static func editRootFrame(
    id: UInt32, x: Int, y: Int, width: Int, height: Int, medium: Medium, quiet: Quiet
  ) -> String {
    command(
      "a=f,r=1,i=\(id),x=\(x),y=\(y),s=\(width),v=\(height),f=\(medium.format),\(medium.transmission),X=1,"
        + "q=\(quiet.rawValue)",
      continuation: "a=f,", medium: medium, quiet: quiet)
  }

  /// One command with its payload. A direct payload longer than `chunkSize` is split: the first chunk carries every
  /// key plus `m=1`, the rest carry only `continuation` (`a=f,` for frame data, as the protocol requires), `m` and
  /// `q`, and the last one has `m=0`.
  static func command(_ keys: String, continuation: String = "", medium: Medium, quiet: Quiet) -> String {
    guard case .direct(let pixels) = medium else { return "\(start)\(keys);\(medium.payload)\(end)" }
    let payload = pixels.compressed.base64EncodedData()
    guard payload.count > chunkSize else { return "\(start)\(keys);" + String(decoding: payload, as: UTF8.self) + end }
    var result = Data()
    result.reserveCapacity(payload.count + (payload.count / chunkSize + 1) * 24 + keys.utf8.count)
    var offset = payload.startIndex
    while offset < payload.endIndex {
      let next = min(offset + chunkSize, payload.endIndex)
      let more = next < payload.endIndex ? 1 : 0
      let head = offset == payload.startIndex ? "\(keys),m=1" : "\(continuation)m=\(more),q=\(quiet.rawValue)"
      result.append(contentsOf: "\(start)\(head);".utf8)
      result.append(payload[offset..<next])
      result.append(contentsOf: end.utf8)
      offset = next
    }
    return String(decoding: result, as: UTF8.self)
  }

  public static func createScratchFrame(id: UInt32, quiet: Quiet) -> String {
    "\(start)a=f,i=\(id),c=1,z=-1,s=1,v=1,f=32,t=d,X=1,q=\(quiet.rawValue);AAAAAA==\(end)"
  }

  public static func composeFrame(
    id: UInt32, from source: Int, to destination: Int, sourceOrigin: (x: Int, y: Int),
    destinationOrigin: (x: Int, y: Int), width: Int, height: Int, quiet: Quiet
  ) -> String {
    "\(start)a=c,i=\(id),r=\(source),c=\(destination),x=\(destinationOrigin.x),y=\(destinationOrigin.y),"
      + "X=\(sourceOrigin.x),Y=\(sourceOrigin.y),w=\(width),h=\(height),C=1,q=\(quiet.rawValue)\(end)"
  }

  public static func fence(id: UInt32) -> String {
    "\(start)a=q,i=\(id),s=1,v=1,f=32,t=d;AAAAAA==\(end)"
  }

  public static func deleteImage(id: UInt32) -> String {
    "\(start)a=d,d=I,i=\(id),q=2\(end)"
  }

  public static func deleteAll() -> String {
    "\(start)a=d,d=A,q=2\(end)"
  }
}

public struct GraphicsResponse: Equatable, Sendable {
  public var id: UInt32
  public var message: String

  public init(id: UInt32, message: String) {
    self.id = id
    self.message = message
  }

  public var isOK: Bool { message == "OK" }

  init?(payload: String) {
    guard payload.hasPrefix("G"), let separator = payload.firstIndex(of: ";") else { return nil }
    let keys = payload[payload.index(after: payload.startIndex)..<separator]
    var id: UInt32?
    for pair in keys.split(separator: ",") {
      let parts = pair.split(separator: "=", maxSplits: 1)
      if parts.count == 2, parts[0] == "i" { id = UInt32(parts[1]) }
    }
    guard let id else { return nil }
    self.init(id: id, message: String(payload[payload.index(after: separator)...]))
  }
}
