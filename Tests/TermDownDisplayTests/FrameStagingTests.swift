import Darwin
import Foundation
import TermDownCore
import TermDownSystem
import XCTest
import zlib

@testable import TermDownDisplay

final class FrameStagingTests: XCTestCase {
  private var parent: URL!

  override func setUpWithError() throws {
    parent = FileManager.default.temporaryDirectory.appendingPathComponent("mdv-staging-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: parent)
  }

  private func stage(_ stager: FrameStager, _ bytes: [UInt8], at now: UInt64 = 0) throws -> StagedFrame {
    try bytes.withUnsafeBytes { try stager.stage($0, at: now) }
  }

  func testTemporaryFilesAreFreshPrivateAndNamedForTheProtocol() throws {
    let stager = try TemporaryFileStager(parent: parent)
    XCTAssertTrue(stager.directory.lastPathComponent.hasPrefix("tty-graphics-protocol-"))
    let attributes = try FileManager.default.attributesOfItem(atPath: stager.directory.path)
    XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
    let first = try stage(stager, [1, 2, 3, 4])
    let second = try stage(stager, [5, 6, 7, 8])
    guard case .temporaryFile(let path1) = first.medium, case .temporaryFile(let path2) = second.medium else {
      return XCTFail("expected temporary files")
    }
    XCTAssertNotEqual(path1, path2)
    XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path1)), Data([1, 2, 3, 4]))
    XCTAssertEqual(
      (try FileManager.default.attributesOfItem(atPath: path2)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    XCTAssertEqual(second.sequence, first.sequence + 1)
    XCTAssertEqual(stager.outstanding, 2)
    stager.removeAll()
  }

  func testAcknowledgedFilesAreRemoved() throws {
    let stager = try TemporaryFileStager(parent: parent)
    let first = try stage(stager, [1])
    let second = try stage(stager, [2])
    stager.acknowledge(through: first.sequence)
    guard case .temporaryFile(let path1) = first.medium, case .temporaryFile(let path2) = second.medium else {
      return XCTFail("expected temporary files")
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: path1))
    XCTAssertTrue(FileManager.default.fileExists(atPath: path2))
    XCTAssertEqual(stager.outstanding, 1)
    stager.removeAll()
  }

  func testAlreadyConsumedFilesAcknowledgeCleanly() throws {
    let stager = try TemporaryFileStager(parent: parent)
    let frame = try stage(stager, [1])
    if case .temporaryFile(let path) = frame.medium { unlink(path) }
    stager.acknowledge(through: frame.sequence)
    XCTAssertEqual(stager.outstanding, 0)
    stager.removeAll()
  }

  func testStaleFilesAreReclaimed() throws {
    let stager = try TemporaryFileStager(parent: parent)
    _ = try stage(stager, [1], at: 1 * ms)
    _ = try stage(stager, [2], at: 50 * ms)
    stager.reclaim(olderThan: 10 * ms)
    XCTAssertEqual(stager.outstanding, 1)
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: stager.directory.path), ["2.rgba"])
    stager.removeAll()
  }

  func testLongSessionLeavesNoFiles() throws {
    let stager = try TemporaryFileStager(parent: parent)
    for round in 0..<500 {
      let frame = try stage(stager, [UInt8(round & 0xff)], at: UInt64(round) * ms)
      stager.acknowledge(through: frame.sequence)
    }
    XCTAssertEqual(stager.outstanding, 0)
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: stager.directory.path), [])
    stager.removeAll()
  }

  func testRemoveAllDeletesTheDirectoryAndUnregistersExitCleanup() throws {
    let stager = try TemporaryFileStager(parent: parent)
    _ = try stage(stager, [1])
    stager.removeAll()
    XCTAssertFalse(FileManager.default.fileExists(atPath: stager.directory.path))
  }

  func testExitCleanupRemovesRegisteredDirectories() throws {
    let stager = try TemporaryFileStager(parent: parent)
    _ = try stage(stager, [1])
    ExitCleanup.shared.run()
    XCTAssertFalse(FileManager.default.fileExists(atPath: stager.directory.path))
    XCTAssertTrue(ExitCleanup.shared.isEmpty)
  }

  func testDeinitRemovesTheDirectory() throws {
    var path = ""
    do {
      let stager = try TemporaryFileStager(parent: parent)
      path = stager.directory.path
      _ = try stage(stager, [1])
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: path))
  }

  func testAbandonedDirectoriesOfDeadProcessesAreSwept() throws {
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/usr/bin/true")
    try child.run()
    child.waitUntilExit()
    let dead = parent.appendingPathComponent("\(TemporaryFileStager.directoryPrefix)\(child.processIdentifier)")
    let alive = parent.appendingPathComponent("\(TemporaryFileStager.directoryPrefix)1")
    let unrelated = parent.appendingPathComponent("tty-graphics-protocol-other-5")
    for url in [dead, alive, unrelated] {
      try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    let stager = try TemporaryFileStager(parent: parent)
    XCTAssertFalse(FileManager.default.fileExists(atPath: dead.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: alive.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
    stager.removeAll()
  }

  func testSharedMemoryObjectsHoldTheFrameAndAreUnlinked() throws {
    let stager = SharedMemoryStager(prefix: "/mdvt\(getpid())-")
    let frame = try stage(stager, [9, 8, 7, 6])
    guard case .sharedMemory(let name) = frame.medium else { return XCTFail("expected shared memory") }
    XCTAssertLessThanOrEqual(name.utf8.count, 31)
    XCTAssertEqual(try readSharedMemory(name, count: 4), [9, 8, 7, 6])
    stager.acknowledge(through: frame.sequence)
    XCTAssertEqual(stager.outstanding, 0)
    XCTAssertNil(try? readSharedMemory(name, count: 4))
  }

  func testSharedMemoryRemoveAllAndReclaim() throws {
    let stager = SharedMemoryStager(prefix: "/mdvu\(getpid())-")
    let old = try stage(stager, [1], at: 0)
    let recent = try stage(stager, [2], at: 100 * ms)
    stager.reclaim(olderThan: 50 * ms)
    guard case .sharedMemory(let oldName) = old.medium, case .sharedMemory(let recentName) = recent.medium else {
      return XCTFail("expected shared memory")
    }
    XCTAssertNil(try? readSharedMemory(oldName, count: 1))
    XCTAssertEqual(try readSharedMemory(recentName, count: 1), [2])
    stager.removeAll()
    XCTAssertNil(try? readSharedMemory(recentName, count: 1))
    XCTAssertEqual(stager.outstanding, 0)
  }

  private func readSharedMemory(_ name: String, count: Int) throws -> [UInt8] {
    let descriptor = mdv_shm_open_readonly(name)
    guard descriptor >= 0 else { throw StagingError.create(name, errno) }
    defer { close(descriptor) }
    guard let map = mmap(nil, count, PROT_READ, MAP_SHARED, descriptor, 0), map != MAP_FAILED else {
      throw StagingError.write(name, errno)
    }
    defer { munmap(map, count) }
    return Array(UnsafeRawBufferPointer(start: map, count: count))
  }
}

final class PreferredStagingTests: XCTestCase {
  func testDefaultSharedMemoryNamesAreRandomizedAndShort() {
    let first = SharedMemoryStager.defaultPrefix()
    XCTAssertTrue(first.hasPrefix("/mdv\(getpid())-"))
    XCTAssertLessThanOrEqual((first + "\(UInt32.max)").utf8.count, 31)
    let prefixes = Set((0..<20).map { _ in SharedMemoryStager.defaultPrefix() })
    XCTAssertGreaterThan(prefixes.count, 1)
  }

  func testSharedMemoryFirstThenTemporaryFilesThenDirect() {
    let stagers = FrameStaging.preferred(environment: [:])
    XCTAssertEqual(stagers.primary.name, "shm")
    XCTAssertEqual(stagers.fallbacks.map(\.name), ["file", "direct"])
    for stager in stagers.fallbacks { stager.removeAll() }
  }

  func testTransportOverrideAndSSHChooseTheStartingStager() {
    XCTAssertNil(FrameStaging.transport(environment: [:]))
    XCTAssertNil(FrameStaging.transport(environment: ["SSH_TTY": ""]))
    XCTAssertEqual(FrameStaging.transport(environment: ["SSH_CONNECTION": "10.0.0.2 5000 10.0.0.1 22"]), .direct)
    XCTAssertEqual(FrameStaging.transport(environment: ["TERMDOWN_TRANSPORT": "DIRECT"]), .direct)
    let overridden = ["TERMDOWN_TRANSPORT": "file", "SSH_TTY": "/dev/ttys001"]
    XCTAssertEqual(FrameStaging.transport(environment: overridden), .file)
    XCTAssertNil(FrameStaging.transport(environment: ["TERMDOWN_TRANSPORT": "carrier-pigeon"]))

    let direct = FrameStaging.preferred(environment: ["TERMDOWN_TRANSPORT": "direct"])
    XCTAssertEqual(direct.primary.name, "direct")
    XCTAssertTrue(direct.fallbacks.isEmpty)
    let shm = FrameStaging.preferred(environment: ["TERMDOWN_TRANSPORT": "shm"])
    XCTAssertEqual([shm.primary.name] + shm.fallbacks.map(\.name), ["shm", "direct"])
    let file = FrameStaging.preferred(environment: ["TERMDOWN_TRANSPORT": "file"])
    XCTAssertEqual([file.primary.name] + file.fallbacks.map(\.name), ["file", "direct"])
    file.primary.removeAll()
  }

  func testDirectStagerSendsOpaqueFramesAsCompressedRGB() throws {
    let pixels: [UInt8] = [1, 2, 3, 255, 4, 5, 6, 255]
    let stager = DirectStager()
    let frame = try pixels.withUnsafeBytes { try stager.stage($0, at: 0) }
    guard case .direct(let direct) = frame.medium else { return XCTFail("expected a direct frame") }
    XCTAssertEqual(direct.format, 24)
    XCTAssertEqual(try inflate(direct.compressed, expected: 6), [1, 2, 3, 4, 5, 6])
    XCTAssertEqual(stager.outstanding, 1)
    stager.acknowledge(through: frame.sequence)
    XCTAssertEqual(stager.outstanding, 0)
  }

  func testDirectStagerKeepsAlphaWhenAnyPixelIsTranslucent() throws {
    let pixels: [UInt8] = [1, 2, 3, 255, 4, 5, 6, 128]
    let frame = try pixels.withUnsafeBytes { try DirectStager().stage($0, at: 0) }
    guard case .direct(let direct) = frame.medium else { return XCTFail("expected a direct frame") }
    XCTAssertEqual(direct.format, 32)
    XCTAssertEqual(try inflate(direct.compressed, expected: 8), pixels)
  }

  func testZlibStreamHasAHeaderAndRoundTripsThroughZlib() throws {
    let input = (0..<10_000).map { UInt8(truncatingIfNeeded: $0 * 7 / 3) }
    let compressed = try input.withUnsafeBytes { try Zlib.compress($0) }
    XCTAssertEqual(Array(compressed.prefix(2)), [0x78, 0x01])
    XCTAssertEqual((UInt16(compressed[0]) << 8 | UInt16(compressed[1])) % 31, 0)
    XCTAssertEqual(try inflate(compressed, expected: input.count), input)
  }

  func testZlibBandsJoinIntoOneValidStream() throws {
    var generator = SystemRandomNumberGenerator()
    let noise = (0..<50_001).map { _ in UInt8.random(in: 0...255, using: &generator) }
    let input = noise + [UInt8](repeating: 9, count: 70_000)
    let banded = try input.withUnsafeBytes { try Zlib.compress($0, bandBytes: 4096) }
    XCTAssertEqual(try inflate(banded, expected: input.count), input)
    let rgba = (0..<40_000).map { UInt8(truncatingIfNeeded: $0 % 4 == 3 ? 255 : $0 / 5) }
    let rgb = rgba.enumerated().filter { $0.offset % 4 != 3 }.map(\.element)
    let dropped = try rgba.withUnsafeBytes { try Zlib.compress($0, dropAlpha: true, bandBytes: 1_001) }
    XCTAssertEqual(try inflate(dropped, expected: rgb.count), rgb)
    let empty = try [UInt8]().withUnsafeBytes { try Zlib.compress($0) }
    XCTAssertEqual(try inflate(empty, expected: 0), [])
  }

  func testZlibDetectsACorruptChecksum() throws {
    let input = [UInt8](repeating: 42, count: 1_000)
    var compressed = try input.withUnsafeBytes { try Zlib.compress($0) }
    compressed[compressed.count - 1] ^= 0xff
    XCTAssertThrowsError(try inflate(compressed, expected: input.count))
  }

  func testZlibFailureIsThrownNotFatal() {
    let input = [UInt8](repeating: 1, count: 100)
    XCTAssertThrowsError(try input.withUnsafeBytes { try Zlib.compress($0, level: 42) }) { error in
      XCTAssertEqual((error as? Zlib.ZlibError)?.step, "deflateInit2")
    }
  }

  func testUnknownTransportOverrideIsReported() {
    XCTAssertNil(FrameStaging.overrideProblem(environment: [:]))
    XCTAssertNil(FrameStaging.overrideProblem(environment: ["TERMDOWN_TRANSPORT": "Direct"]))
    XCTAssertEqual(
      FrameStaging.overrideProblem(environment: ["TERMDOWN_TRANSPORT": "pigeon"]),
      "TERMDOWN_TRANSPORT=pigeon is not shm, file or direct; ignoring it")
  }

  /// Decompresses with zlib's own `uncompress`, which checks the header and the Adler-32 trailer.
  private func inflate(_ data: Data, expected: Int) throws -> [UInt8] {
    var output = [UInt8](repeating: 0, count: max(expected, 1))
    var length = uLongf(output.count)
    let status = data.withUnsafeBytes { source in
      uncompress(&output, &length, source.baseAddress!.assumingMemoryBound(to: Bytef.self), uLong(data.count))
    }
    struct InflateError: Error { var status: Int32 }
    guard status == Z_OK else { throw InflateError(status: status) }
    return Array(output.prefix(Int(length)))
  }
}
