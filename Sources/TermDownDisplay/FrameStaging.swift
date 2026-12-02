import Darwin
import Foundation
import TermDownCore
import TermDownSystem
import zlib

public enum StagingError: Error, Equatable, LocalizedError {
  case directory(String)
  case create(String, Int32)
  case write(String, Int32)

  public var errorDescription: String? {
    switch self {
    case .directory(let path): "could not create frame directory \(path)"
    case .create(let name, let code): "could not create frame \(name): \(String(cString: strerror(code)))"
    case .write(let name, let code): "could not write frame \(name): \(String(cString: strerror(code)))"
    }
  }
}

public struct StagedFrame: Equatable, Sendable {
  public var medium: Kitty.Medium
  public var sequence: UInt64

  public init(medium: Kitty.Medium, sequence: UInt64) {
    self.medium = medium
    self.sequence = sequence
  }
}

public protocol FrameStager: AnyObject {
  var name: String { get }
  var outstanding: Int { get }
  func stage(_ bytes: UnsafeRawBufferPointer, at now: UInt64) throws -> StagedFrame
  func acknowledge(through sequence: UInt64)
  func reclaim(olderThan cutoff: UInt64)
  func removeAll()
}

final class StagedItems {
  struct Item {
    var sequence: UInt64
    var name: String
    var created: UInt64
  }

  private(set) var items: [Item] = []
  private var nextSequence: UInt64 = 1

  func add(_ name: String, at now: UInt64) -> UInt64 {
    let sequence = nextSequence
    nextSequence += 1
    items.append(Item(sequence: sequence, name: name, created: now))
    return sequence
  }

  func take(where predicate: (Item) -> Bool) -> [String] {
    let taken = items.filter(predicate).map(\.name)
    items.removeAll(where: predicate)
    return taken
  }
}

public final class TemporaryFileStager: FrameStager {
  public static let directoryPrefix = "tty-graphics-protocol-termdown-frames-"

  public let directory: URL
  public var name: String { "file" }
  public var outstanding: Int { items.items.count }
  private let items = StagedItems()
  private var fileNumber = 0

  public init(parent: URL = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)) throws {
    Self.sweepAbandoned(in: parent)
    directory = parent.appendingPathComponent("\(Self.directoryPrefix)\(getpid())", isDirectory: true)
    try? FileManager.default.removeItem(at: directory)
    guard mkdir(directory.path, 0o700) == 0 else { throw StagingError.directory(directory.path) }
    ExitCleanup.shared.add(directory: directory.path)
  }

  deinit {
    removeAll()
  }

  public func stage(_ bytes: UnsafeRawBufferPointer, at now: UInt64) throws -> StagedFrame {
    fileNumber += 1
    let path = directory.appendingPathComponent("\(fileNumber).rgba").path
    let descriptor = open(path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { throw StagingError.create(path, errno) }
    defer { close(descriptor) }
    var offset = 0
    while offset < bytes.count {
      let written = Darwin.write(descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
      if written < 0 {
        if errno == EINTR { continue }
        let code = errno
        unlink(path)
        throw StagingError.write(path, code)
      }
      offset += written
    }
    return StagedFrame(medium: .temporaryFile(path), sequence: items.add(path, at: now))
  }

  public func acknowledge(through sequence: UInt64) {
    for path in items.take(where: { $0.sequence <= sequence }) { unlink(path) }
  }

  public func reclaim(olderThan cutoff: UInt64) {
    for path in items.take(where: { $0.created < cutoff }) { unlink(path) }
  }

  public func removeAll() {
    _ = items.take { _ in true }
    try? FileManager.default.removeItem(at: directory)
    ExitCleanup.shared.remove(directory: directory.path)
  }

  static func sweepAbandoned(in parent: URL) {
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: parent.path) else { return }
    for name in names where name.hasPrefix(directoryPrefix) {
      guard let pid = Int32(name.dropFirst(directoryPrefix.count)), pid != getpid() else { continue }
      if kill(pid, 0) != 0, errno == ESRCH {
        try? FileManager.default.removeItem(at: parent.appendingPathComponent(name))
      }
    }
  }
}

public final class SharedMemoryStager: FrameStager {
  public var name: String { "shm" }
  public var outstanding: Int { items.items.count }
  private let prefix: String
  private let items = StagedItems()
  private var number = 0

  public static func defaultPrefix() -> String {
    "/mdv\(getpid())-\(String(arc4random() & 0xff_ffff, radix: 36))-"
  }

  public init(prefix: String = SharedMemoryStager.defaultPrefix()) {
    self.prefix = prefix
  }

  deinit {
    removeAll()
  }

  public func stage(_ bytes: UnsafeRawBufferPointer, at now: UInt64) throws -> StagedFrame {
    number += 1
    let name = "\(prefix)\(number)"
    let descriptor = mdv_shm_create(name, 0o600)
    guard descriptor >= 0 else { throw StagingError.create(name, errno) }
    defer { close(descriptor) }
    ExitCleanup.shared.add(sharedMemory: name)
    guard ftruncate(descriptor, off_t(bytes.count)) == 0,
      let map = mmap(nil, bytes.count, PROT_READ | PROT_WRITE, MAP_SHARED, descriptor, 0), map != MAP_FAILED
    else {
      let code = errno
      shm_unlink(name)
      ExitCleanup.shared.remove(sharedMemory: name)
      throw StagingError.write(name, code)
    }
    map.copyMemory(from: bytes.baseAddress!, byteCount: bytes.count)
    munmap(map, bytes.count)
    return StagedFrame(medium: .sharedMemory(name), sequence: items.add(name, at: now))
  }

  public func acknowledge(through sequence: UInt64) {
    release(items.take { $0.sequence <= sequence })
  }

  public func reclaim(olderThan cutoff: UInt64) {
    release(items.take { $0.created < cutoff })
  }

  public func removeAll() {
    release(items.take { _ in true })
  }

  private func release(_ names: [String]) {
    for name in names {
      shm_unlink(name)
      ExitCleanup.shared.remove(sharedMemory: name)
    }
  }
}

public final class ExitCleanup: @unchecked Sendable {
  public static let shared = ExitCleanup()

  private let lock = NSLock()
  private var directories: Set<String> = []
  private var sharedMemory: Set<String> = []
  private var registered = false

  public var isEmpty: Bool {
    lock.withLock { directories.isEmpty && sharedMemory.isEmpty }
  }

  func add(directory: String) {
    lock.withLock { _ = directories.insert(directory) }
    registerOnce()
  }

  func remove(directory: String) {
    lock.withLock { _ = directories.remove(directory) }
  }

  func add(sharedMemory name: String) {
    lock.withLock { _ = sharedMemory.insert(name) }
    mdv_crash_track_shm(name)
    registerOnce()
  }

  func remove(sharedMemory name: String) {
    lock.withLock { _ = sharedMemory.remove(name) }
    mdv_crash_untrack_shm(name)
  }

  public func run() {
    let (paths, names) = lock.withLock {
      defer {
        directories = []
        sharedMemory = []
      }
      return (directories, sharedMemory)
    }
    for path in paths { try? FileManager.default.removeItem(atPath: path) }
    for name in names { shm_unlink(name) }
  }

  private func registerOnce() {
    let first = lock.withLock {
      defer { registered = true }
      return !registered
    }
    if first { atexit { ExitCleanup.shared.run() } }
  }
}

/// Sends each frame inside the escape sequence itself (`t=d`), zlib-compressed, for a terminal that cannot open this
/// machine's shared memory or files: Rex shown on another device, or termdown run over SSH. Nothing is left to clean up.
public final class DirectStager: FrameStager {
  public var name: String { "direct" }
  public var outstanding: Int { sequences.count }
  private var sequences: [UInt64] = []
  private var nextSequence: UInt64 = 1

  public init() {}

  public func stage(_ bytes: UnsafeRawBufferPointer, at now: UInt64) throws -> StagedFrame {
    let opaque = Self.isOpaque(bytes)
    let compressed = try Zlib.compress(bytes, dropAlpha: opaque)
    let sequence = nextSequence
    nextSequence += 1
    sequences.append(sequence)
    return StagedFrame(
      medium: .direct(Kitty.DirectPixels(format: opaque ? 24 : 32, compressed: compressed)), sequence: sequence)
  }

  public func acknowledge(through sequence: UInt64) {
    sequences.removeAll { $0 <= sequence }
  }

  public func reclaim(olderThan cutoff: UInt64) {
    sequences = []
  }

  public func removeAll() {
    sequences = []
  }

  /// Whether every RGBA pixel has full alpha, so the frame can go as RGB.
  static func isOpaque(_ bytes: UnsafeRawBufferPointer) -> Bool {
    var index = 3
    while index < bytes.count {
      if bytes[index] != 255 { return false }
      index += 4
    }
    return true
  }
}

/// zlib (RFC 1950) compression. A large input is split into bands compressed side by side, each a raw deflate run
/// that ends on a byte boundary, joined under one header and one Adler-32 checksum: still a single valid stream.
public enum Zlib {
  public static let bandBytes = 1 << 20

  /// Compresses `input`; with `dropAlpha`, compresses its RGBA pixels as RGB.
  public static func compress(
    _ input: UnsafeRawBufferPointer, dropAlpha: Bool = false, level: Int32 = 1, bandBytes: Int = Self.bandBytes
  ) throws -> Data {
    let stride = dropAlpha ? 4 : 1
    let band = max(stride, bandBytes / stride * stride)
    let bands = max(1, (input.count + band - 1) / band)
    // Each band writes only its own slot, so the slots need no lock.
    nonisolated(unsafe) let results = UnsafeMutableBufferPointer<Result<Band, any Error>>.allocate(capacity: bands)
    defer {
      results.deinitialize()
      results.deallocate()
    }
    nonisolated(unsafe) let input = input
    DispatchQueue.concurrentPerform(iterations: bands) { index in
      let lower = min(index * band, input.count)
      let slice = UnsafeRawBufferPointer(rebasing: input[lower..<min(lower + band, input.count)])
      let last = index == bands - 1
      let encoded = Result<Band, any Error> {
        try dropAlpha ? Band(rgb: slice, level: level, last: last) : Band(slice, level: level, last: last)
      }
      (results.baseAddress! + index).initialize(to: encoded)
    }
    let encoded = try results.map { try $0.get() }
    var sum = encoded[0].checksum
    for band in encoded.dropFirst() { sum = adler32_combine(sum, band.checksum, Int(band.length)) }
    var result = Data([0x78, 0x01])
    for band in encoded { result.append(band.compressed) }
    result.append(contentsOf: [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: UInt32(sum) >> $0) })
    return result
  }

  public struct ZlibError: Error, Equatable, LocalizedError {
    public var step: String
    public var status: Int32

    public var errorDescription: String? { "could not compress a frame: \(step) returned \(status)" }
  }

  private struct Band {
    var compressed: Data
    var checksum: uLong
    var length: Int

    init(_ bytes: UnsafeRawBufferPointer, level: Int32, last: Bool) throws {
      compressed = try deflateRaw(bytes, level: level, finish: last)
      checksum = adler(bytes)
      length = bytes.count
    }

    init(rgb rgba: UnsafeRawBufferPointer, level: Int32, last: Bool) throws {
      let pixels = rgba.count / 4
      let rgb = [UInt8](unsafeUninitializedCapacity: pixels * 3) { rgb, count in
        let source = rgba.assumingMemoryBound(to: UInt8.self)
        for pixel in 0..<pixels {
          rgb[pixel * 3] = source[pixel * 4]
          rgb[pixel * 3 + 1] = source[pixel * 4 + 1]
          rgb[pixel * 3 + 2] = source[pixel * 4 + 2]
        }
        count = pixels * 3
      }
      self = try rgb.withUnsafeBytes { try Band($0, level: level, last: last) }
    }
  }

  private static func adler(_ bytes: UnsafeRawBufferPointer) -> uLong {
    guard let base = bytes.baseAddress else { return 1 }
    return adler32(1, base.assumingMemoryBound(to: Bytef.self), uInt(bytes.count))
  }

  /// Raw deflate of `bytes`: the final block when `finish`, otherwise flushed to a byte boundary so the next band's
  /// blocks can follow it.
  private static func deflateRaw(
    _ bytes: UnsafeRawBufferPointer, level: Int32, finish: Bool
  ) throws -> Data {
    var stream = z_stream()
    let status = deflateInit2_(
      &stream, level, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
    guard status == Z_OK else { throw ZlibError(step: "deflateInit2", status: status) }
    defer { deflateEnd(&stream) }
    var output = Data(count: Int(deflateBound(&stream, uLong(bytes.count))) + 16)
    let (result, produced) = output.withUnsafeMutableBytes { output -> (Int32, Int) in
      stream.next_in = UnsafeMutablePointer(mutating: bytes.baseAddress?.assumingMemoryBound(to: Bytef.self))
      stream.avail_in = uInt(bytes.count)
      stream.next_out = output.baseAddress!.assumingMemoryBound(to: Bytef.self)
      stream.avail_out = uInt(output.count)
      return (deflate(&stream, finish ? Z_FINISH : Z_SYNC_FLUSH), Int(stream.total_out))
    }
    let done = finish ? result == Z_STREAM_END : result == Z_OK && stream.avail_in == 0
    guard done else { throw ZlibError(step: "deflate", status: result) }
    output.count = produced
    return output
  }
}

public enum FrameStaging {
  /// Set to `shm`, `file` or `direct` to choose how frames reach the terminal.
  public static let transportVariable = "TERMDOWN_TRANSPORT"

  public enum Transport: String, Sendable {
    case sharedMemory = "shm"
    case file
    case direct
  }

  /// The transport to start with: the override when set, direct over SSH (the terminal is on another machine), and
  /// otherwise nil, meaning shared memory first. A transport the terminal rejects still falls back to the next one.
  public static func transport(environment: [String: String]) -> Transport? {
    if let value = environment[transportVariable]?.lowercased(), let transport = Transport(rawValue: value) {
      return transport
    }
    let remote = ["SSH_CONNECTION", "SSH_TTY"].contains { !(environment[$0] ?? "").isEmpty }
    return remote ? .direct : nil
  }

  /// A note for the log when the override is set to something termdown does not know, which it then ignores.
  public static func overrideProblem(environment: [String: String]) -> String? {
    guard let value = environment[transportVariable], !value.isEmpty,
      Transport(rawValue: value.lowercased()) == nil
    else { return nil }
    return "\(transportVariable)=\(value) is not shm, file or direct; ignoring it"
  }

  public static func preferred(
    environment: [String: String] = ProcessInfo.processInfo.environment
  ) -> (primary: FrameStager, fallbacks: [FrameStager]) {
    switch transport(environment: environment) {
    case .direct: return (DirectStager(), [])
    case .file:
      guard let file = try? TemporaryFileStager() else { return (DirectStager(), []) }
      return (file, [DirectStager()])
    case .sharedMemory: return (SharedMemoryStager(), [DirectStager()])
    case nil:
      let file: FrameStager? = try? TemporaryFileStager()
      return (SharedMemoryStager(), [file, DirectStager()].compactMap { $0 })
    }
  }
}
