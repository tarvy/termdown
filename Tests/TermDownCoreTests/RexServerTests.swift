import Foundation
import Testing

@testable import TermDownCore

@Suite struct RexServerTests {
  func fixture(_ name: String) throws -> Data {
    try Data(contentsOf: #require(Bundle.module.url(forResource: "Fixtures/remote/\(name)", withExtension: nil)))
  }

  @Test func readsIdentityFromWhoami() throws {
    let data = try fixture("whoami-remote.json")
    let server = try #require(RexServer.fromWhoami(data, label: "build-host", isLocal: false))
    #expect(server.endpoint == "https://build-host.example.net")
    #expect(server.apiRevision == 23)
    #expect(server.rexArguments(["ls"]) == ["-S", "build-host", "ls"])
  }

  @Test func localServerAddsNoFlag() throws {
    let server = try #require(RexServer.fromWhoami(try fixture("whoami-local.json"), label: "", isLocal: true))
    #expect(server.rexArguments(["ls"]) == ["ls"])
  }

  @Test func cacheRoundTripsAndPrunes() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "/servers.json")
    let server = RexServer(
      label: "build-host", endpoint: "https://build-host.example.net", instanceID: "i1", hostID: "h1", apiRevision: 23,
      isLocal: false)
    var cache = RexServerCache.load(url)
    cache.remember(session: "session:old", server: server, now: Date(timeIntervalSince1970: 0))
    cache.remember(session: "session:sample-1", server: server, now: Date(timeIntervalSince1970: 40 * 86_400))
    cache.recordHelper(instance: "i1", hash: "1a2b3c4d", python: "3.12.3")
    try cache.save(url)
    let loaded = RexServerCache.load(url)
    #expect(loaded.server(session: "session:sample-1") == server)
    #expect(loaded.server(session: "session:old") == nil)
    #expect(loaded.helper(instance: "i1")?.python == "3.12.3")
    #expect(RexServerCache().sessions.isEmpty)
    let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    #expect(mode == 0o600)
  }

  @Test func whoamiMissingAFieldGivesNothing() {
    #expect(RexServer.fromWhoami(Data("{}".utf8), label: "build-host", isLocal: false) == nil)
    #expect(RexServer.fromWhoami(Data("not json".utf8), label: "build-host", isLocal: false) == nil)
  }

  @Test func aCorruptCacheLoadsEmpty() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "-servers.json")
    defer { try? FileManager.default.removeItem(at: url) }
    try Data("{\"sessions\": 7".utf8).write(to: url)
    #expect(RexServerCache.load(url) == RexServerCache())
  }

  @Test func saveCreatesAPrivateDirectory() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    try RexServerCache().save(folder.appendingPathComponent("servers.json"))
    let mode = try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int
    #expect(mode == 0o700)
  }

  @Test func forgetDropsOnlyThatSession() {
    let server = RexServer(
      label: "build-host", endpoint: "https://build-host.example.net", instanceID: "i1", hostID: nil, apiRevision: 23,
      isLocal: false)
    var cache = RexServerCache()
    cache.remember(session: "session:a", server: server, now: Date())
    cache.remember(session: "session:b", server: server, now: Date())
    cache.forget(session: "session:a")
    #expect(cache.server(session: "session:a") == nil)
    #expect(cache.server(session: "session:b") == server)
  }

  /// `recordHelper` only annotates a server already remembered; for an unknown instance it records nothing.
  @Test func aHelperIsRecordedOnlyForARememberedServer() {
    var cache = RexServerCache()
    cache.recordHelper(instance: "i1", hash: "1a2b3c4d", python: "3.12.3")
    #expect(cache.helper(instance: "i1") == nil)
    cache.remember(
      session: "session:a",
      server: RexServer(
        label: "build-host", endpoint: "https://build-host.example.net", instanceID: "i1", hostID: nil,
        apiRevision: 23, isLocal: false),
      now: Date())
    cache.recordHelper(instance: "i1", hash: "1a2b3c4d", python: "3.12.3")
    #expect(cache.helper(instance: "i1")?.hash == "1a2b3c4d")
  }
}
