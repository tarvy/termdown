import Foundation
import Testing

@testable import TermDownCore

@Suite struct RemotePreviewRecordTests {
  private func tempDir() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("termdown-record-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  @Test func savesLoadsAndSweeps() throws {
    let dir = tempDir()
    let mirrors = tempDir()
    defer {
      try? FileManager.default.removeItem(at: dir)
      try? FileManager.default.removeItem(at: mirrors)
    }
    let dead = RemotePreviewRecord(
      id: "dead", pid: 999_999, started: 0, server: "build-host", endpoint: "https://build-host.example.net",
      session: "session:sample-1", anchor: "block:a", relay: "block:r", file: "/h/a.md",
      forward: .init(id: "f", port: 41234, pid: 999_998), viewerPID: nil,
      mirror: mirrors.appendingPathComponent("dead").path)
    var live = dead
    live.id = "live"
    live.pid = getpid()
    live.mirror = mirrors.appendingPathComponent("live").path
    try dead.save(in: dir)
    try live.save(in: dir)
    try FileManager.default.createDirectory(atPath: dead.mirror, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: live.mirror, withIntermediateDirectories: true)
    #expect(Set(RemotePreviewRecord.loadAll(in: dir).map(\.id)) == ["dead", "live"])
    // The test process stands in for a running termdown.
    RemotePreviewRecord.sweepDeadMirrors(records: dir, mirrorRoot: mirrors) {
      RemotePreviewRecord.isTermdown(pid: $0.pid, name: { _ in "termdown" })
    }
    #expect(!FileManager.default.fileExists(atPath: dead.mirror))
    #expect(FileManager.default.fileExists(atPath: live.mirror))
  }

  /// A record's pid taken by another program after the preview died does not keep the record alive.
  @Test func aReusedPidIsNotTheRecordsProcess() {
    let pid = getpid()
    #expect(RemotePreviewRecord.isTermdown(pid: pid, name: { _ in "termdown" }))
    #expect(!RemotePreviewRecord.isTermdown(pid: pid, name: { _ in "zsh" }))
    #expect(RemotePreviewRecord.isTermdown(pid: pid, name: { _ in nil }), "a name that cannot be read counts by pid")
    #expect(!RemotePreviewRecord.isTermdown(pid: 999_999, name: { _ in "termdown" }))
    #expect(RemotePreviewRecord.processName(pid) != nil)
    #expect(RemotePreviewRecord.processName(pid) != "termdown")
  }

  @Test func theForwardsLocalPortIsKept() throws {
    let dir = tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let record = RemotePreviewRecord(
      id: "r2", pid: 12345, started: 0, server: "build-host", endpoint: "https://build-host.example.net",
      session: "session:sample-1", anchor: "block:sample-1", relay: nil, file: "/home/sample/plan.md",
      forward: .init(id: nil, port: nil, pid: 12346, session: "termdown", localPort: 40002), viewerPID: nil,
      mirror: "/tmp/m")
    try record.save(in: dir)
    let text = try String(contentsOf: dir.appendingPathComponent("r2.json"), encoding: .utf8)
    #expect(text.contains("\"local_port\":40002"))
    #expect(RemotePreviewRecord.loadAll(in: dir) == [record])
  }

  @Test func savedRecordIsPrivateAndUsesTheSpecsKeys() throws {
    let dir = tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let record = RemotePreviewRecord(
      id: "r1", pid: 12345, started: 1_796_360_000, server: "build-host", endpoint: "https://build-host.example.net",
      session: "session:sample-1", anchor: "block:sample-1", relay: nil, file: "/home/sample/a b/plan.md",
      forward: .init(id: "block:t", port: 41234, pid: 12346, session: "session:sample-2"), viewerPID: 12347,
      mirror: "/tmp/m")
    try record.save(in: dir)
    let url = dir.appendingPathComponent("r1.json")
    let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    #expect(mode == 0o600)
    let text = try String(contentsOf: url, encoding: .utf8)
    #expect(text.contains("\"viewer_pid\":12347"))
    #expect(text.contains("\"session\":\"session:sample-2\""))
    #expect(RemotePreviewRecord.loadAll(in: dir) == [record])
    record.remove(in: dir)
    #expect(RemotePreviewRecord.loadAll(in: dir).isEmpty)
  }

  @Test func sweepLeavesMirrorsOutsideTheRootAlone() throws {
    let dir = tempDir()
    let mirrors = tempDir()
    let outside = tempDir()
    defer {
      for url in [dir, mirrors, outside] { try? FileManager.default.removeItem(at: url) }
    }
    let record = RemotePreviewRecord(
      id: "stray", pid: 999_999, started: 0, server: "build-host", endpoint: "https://build-host.example.net",
      session: "session:sample-1", anchor: "block:a", relay: nil, file: "/h/a.md", forward: nil, viewerPID: nil,
      mirror: outside.path)
    try record.save(in: dir)
    RemotePreviewRecord.sweepDeadMirrors(records: dir, mirrorRoot: mirrors)
    #expect(FileManager.default.fileExists(atPath: outside.path))
  }

  /// A finished record goes with its mirror, so nothing is left that only the record pointed at. A mirror outside
  /// the root stays.
  @Test func discardRemovesTheRecordAndItsMirror() throws {
    let dir = tempDir()
    let mirrors = tempDir()
    let outside = tempDir()
    defer {
      for url in [dir, mirrors, outside] { try? FileManager.default.removeItem(at: url) }
    }
    let record = RemotePreviewRecord(
      id: "gone", pid: 999_999, started: 0, server: "build-host", endpoint: "https://build-host.example.net",
      session: "session:sample-1", anchor: "block:a", relay: nil, file: "/h/a.md", forward: nil, viewerPID: nil,
      mirror: mirrors.appendingPathComponent("gone").path)
    try FileManager.default.createDirectory(atPath: record.mirror, withIntermediateDirectories: true)
    try record.save(in: dir)
    record.discard(in: dir, mirrorRoot: mirrors)
    #expect(RemotePreviewRecord.loadAll(in: dir).isEmpty)
    #expect(!FileManager.default.fileExists(atPath: record.mirror))

    var stray = record
    stray.mirror = outside.path
    try stray.save(in: dir)
    stray.discard(in: dir, mirrorRoot: mirrors)
    #expect(RemotePreviewRecord.loadAll(in: dir).isEmpty)
    #expect(FileManager.default.fileExists(atPath: outside.path))
  }

  @Test func acceptFailureMessages() {
    #expect(
      RemotePreviewRecord.acceptFailureMessage(
        .deadline(refused: []), host: "build-host", lastLine: nil, protocolSeen: nil)
        == "termdown: the helper on build-host could not connect to this Mac (no connection arrived). Try again.")
    #expect(
      RemotePreviewRecord.acceptFailureMessage(
        .deadline(refused: [.token, .late]), host: "build-host", lastLine: nil, protocolSeen: nil)
        == "termdown: the helper on build-host could not connect to this Mac (refused: token, late). Try again.")
    #expect(
      RemotePreviewRecord.acceptFailureMessage(
        .deadline(refused: [.protocolVersion]), host: "build-host", lastLine: nil, protocolSeen: 2)
        == "termdown: the helper on build-host speaks protocol 2; this termdown speaks 1. Run termdown setup and try again."
    )
    #expect(
      RemotePreviewRecord.acceptFailureMessage(
        .cancelled, host: "build-host", lastLine: "termdown: python3 was not found on this host", protocolSeen: nil)
        == "termdown: the helper on build-host did not connect (termdown: python3 was not found on this host)")
    #expect(
      RemotePreviewRecord.acceptFailureMessage(.cancelled, host: "build-host", lastLine: nil, protocolSeen: nil)
        == "termdown: the helper on build-host did not connect")
    #expect(
      RemotePreviewRecord.acceptFailureMessage(
        .tooMany(refused: [.token]), host: "build-host", lastLine: nil, protocolSeen: nil)
        == "termdown: the helper on build-host could not connect to this Mac (too many connections). Try again.")
  }

  @Test func lastLineIsTheLastNonEmptyLine() {
    #expect(
      RemotePreviewRecord.lastLine(of: "one\ntermdown: python3 was not found on this host\n\n  \n")
        == "termdown: python3 was not found on this host")
    #expect(RemotePreviewRecord.lastLine(of: "\n \n") == nil)
  }
}
