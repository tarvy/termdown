import XCTest

@testable import TermDownCore

final class RexServerLocatorTests: XCTestCase {
  private final class FakeRex: ProcessRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [String: (delay: TimeInterval, status: Int32, json: Data)] = [:]
    private var started: [String] = []
    private var done: [String] = []

    var calls: [String] { lock.withLock { started } }
    var finished: [String] { lock.withLock { done } }

    private func set(_ key: String, delay: TimeInterval = 0, status: Int32 = 0, json: Data = Data()) {
      lock.withLock { answers[key] = (delay, status, json) }
    }

    static func resolveArguments(_ block: String) -> String {
      "--timeout 3s api call target.resolve {\"kinds\":[\"block\"],\"queries\":[\"\(block)\"]}"
    }

    func answer(local json: Data, block: String = "block:sample-1") {
      set(Self.resolveArguments(block), json: json)
    }

    func answer(
      label: String, delay: TimeInterval = 0, status: Int32 = 0, json: Data = Data(), block: String = "block:sample-1"
    ) {
      set("-S \(label) " + Self.resolveArguments(block), delay: delay, status: status, json: json)
    }

    func answer(hosts json: Data) { set("hosts --json", json: json) }
    func answer(localWhoami json: Data) { set("whoami --json", json: json) }

    func answer(whoami label: String, status: Int32 = 0, json: Data = Data()) {
      set("-S \(label) --timeout 3s whoami --json", status: status, json: json)
    }

    func run(_ executable: String, _ arguments: [String], timeout: TimeInterval?) throws -> (
      status: Int32, stdout: Data, stderr: Data
    ) {
      let key = arguments.joined(separator: " ")
      let answer = lock.withLock { () -> (delay: TimeInterval, status: Int32, json: Data)? in
        started.append(key)
        return answers[key]
      }
      if let answer, answer.delay > 0 { Thread.sleep(forTimeInterval: answer.delay) }
      lock.withLock { done.append(key) }
      guard let answer else { return (1, Data(), Data()) }
      return (answer.status, answer.json, Data())
    }
  }

  private var directory: URL!

  override func setUpWithError() throws {
    directory = FileManager.default.temporaryDirectory.appendingPathComponent("locator-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  }

  override func tearDown() {
    try? FileManager.default.removeItem(at: directory)
  }

  private func fixture(_ name: String) throws -> Data {
    try Data(contentsOf: XCTUnwrap(Bundle.module.url(forResource: "Fixtures/remote/\(name)", withExtension: nil)))
  }

  private var cacheURL: URL { directory.appendingPathComponent("servers.json") }

  private func locator(_ rex: FakeRex) -> RexServerLocator {
    RexServerLocator(
      rex: "/opt/rex", runner: rex, cache: cacheURL, lock: directory.appendingPathComponent("servers.lock"))
  }

  /// A fake that knows this Mac's own server and the hosts list.
  private func baseRex() throws -> FakeRex {
    let rex = FakeRex()
    rex.answer(localWhoami: try fixture("whoami-local.json"))
    rex.answer(hosts: try fixture("rex-hosts.json"))
    return rex
  }

  private func whoami(revision: Int? = nil, instance: String? = nil) throws -> Data {
    var object = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture("whoami-remote.json")) as? [String: Any])
    if let revision { object["api_revision"] = revision }
    if let instance { object["instance_id"] = instance }
    return try JSONSerialization.data(withJSONObject: object)
  }

  private func seedCache(session: String, label: String, endpoint: String, instance: String) throws {
    var cache = RexServerCache()
    cache.remember(
      session: session,
      server: RexServer(
        label: label, endpoint: endpoint, instanceID: instance, hostID: nil, apiRevision: 23, isLocal: false),
      now: Date())
    try cache.save(cacheURL)
  }

  func testLocalPaneNeverAsksHosts() throws {
    let rex = try baseRex()
    rex.answer(local: try fixture("target-resolve-found.json"))
    let server = try locator(rex).locate(block: "block:sample-1", session: "session:sample-1")
    XCTAssertTrue(server.isLocal)
    XCTAssertEqual(server.label, "")
    XCTAssertFalse(rex.calls.contains { $0.contains("hosts") })
  }

  func testDuplicateEndpointsAreProbedOnce() throws {
    XCTAssertEqual(RexServerLocator.candidateLabels(hostsJSON: try fixture("rex-hosts.json")), ["build-host", "lab"])
  }

  func testResolvedReadsTheFirstResult() throws {
    XCTAssertTrue(RexServerLocator.resolved(try fixture("target-resolve-found.json")))
    XCTAssertFalse(RexServerLocator.resolved(try fixture("target-resolve-missing.json")))
    XCTAssertFalse(RexServerLocator.resolved(Data("not json".utf8)))
  }

  func testFirstResolverWinsWithoutWaitingForASlowHost() throws {
    let rex = try baseRex()
    rex.answer(local: try fixture("target-resolve-missing.json"))
    rex.answer(label: "lab", delay: 2.5, json: try fixture("target-resolve-missing.json"))
    rex.answer(label: "build-host", json: try fixture("target-resolve-found.json"))
    rex.answer(whoami: "build-host", json: try fixture("whoami-remote.json"))
    let start = Date()
    let server = try locator(rex).locate(block: "block:sample-1", session: "session:sample-1")
    XCTAssertEqual(server.label, "build-host")
    XCTAssertFalse(server.isLocal)
    XCTAssertLessThan(Date().timeIntervalSince(start), 1.5)
    XCTAssertFalse(rex.finished.contains { $0.hasPrefix("-S lab") })
  }

  func testCachedServerIsConfirmedAndUsed() throws {
    let rex = try baseRex()
    rex.answer(local: try fixture("target-resolve-missing.json"))
    rex.answer(label: "build-host", json: try fixture("target-resolve-found.json"))
    try seedCache(
      session: "session:sample-1", label: "build-host", endpoint: "https://build-host.example.net",
      instance: "00000000-0000-4000-8000-0000000000c2")
    let server = try locator(rex).locate(block: "block:sample-1", session: "session:sample-1")
    XCTAssertEqual(server.label, "build-host")
    XCTAssertEqual(server.instanceID, "00000000-0000-4000-8000-0000000000c2")
    XCTAssertFalse(rex.calls.contains("hosts --json"))
  }

  func testStaleCacheFallsThroughAndIsRewritten() throws {
    let rex = try baseRex()
    rex.answer(local: try fixture("target-resolve-missing.json"))
    rex.answer(label: "lab", json: try fixture("target-resolve-missing.json"))
    rex.answer(label: "build-host", json: try fixture("target-resolve-found.json"))
    rex.answer(whoami: "build-host", json: try fixture("whoami-remote.json"))
    try seedCache(
      session: "session:sample-1", label: "lab", endpoint: "https://lab.example.net", instance: "lab-instance")
    let server = try locator(rex).locate(block: "block:sample-1", session: "session:sample-1")
    XCTAssertEqual(server.label, "build-host")
    let cache = RexServerCache.load(cacheURL)
    XCTAssertEqual(cache.server(session: "session:sample-1")?.label, "build-host")
  }

  func testThisMacReachedByNetworkCountsAsLocal() throws {
    let rex = try baseRex()
    rex.answer(local: try fixture("target-resolve-missing.json"))
    rex.answer(label: "build-host", json: try fixture("target-resolve-found.json"))
    rex.answer(label: "lab", json: try fixture("target-resolve-missing.json"))
    rex.answer(whoami: "build-host", json: try whoami(instance: "00000000-0000-4000-8000-0000000000c1"))
    let server = try locator(rex).locate(block: "block:sample-1", session: nil)
    XCTAssertTrue(server.isLocal)
    XCTAssertEqual(server.label, "")
  }

  func testNothingFoundListsHostsThatDidNotAnswer() throws {
    let rex = try baseRex()
    rex.answer(local: try fixture("target-resolve-missing.json"))
    rex.answer(label: "lab", status: 1)
    rex.answer(label: "build-host", json: try fixture("target-resolve-missing.json"))
    XCTAssertThrowsError(try locator(rex).locate(block: "block:sample-1", session: "session:sample-1")) {
      XCTAssertEqual($0 as? RexServerLocatorError, .notFound(noAnswer: ["lab"]))
    }
  }

  func testOldServerIsRefused() throws {
    let rex = try baseRex()
    rex.answer(local: try fixture("target-resolve-missing.json"))
    rex.answer(label: "build-host", json: try fixture("target-resolve-found.json"))
    rex.answer(label: "lab", json: try fixture("target-resolve-missing.json"))
    rex.answer(whoami: "build-host", json: try whoami(revision: 21))
    XCTAssertThrowsError(try locator(rex).locate(block: "block:sample-1", session: nil)) {
      XCTAssertEqual($0 as? RexServerLocatorError, .tooOld(label: "build-host", revision: 21))
    }
  }

  func testIdentifyByLabel() throws {
    let rex = try baseRex()
    rex.answer(whoami: "build-host", json: try fixture("whoami-remote.json"))
    let server = try locator(rex).identify(label: "build-host")
    XCTAssertEqual(server.label, "build-host")
    XCTAssertEqual(server.apiRevision, 23)
    XCTAssertFalse(server.isLocal)

    rex.answer(whoami: "build-host", status: 1)
    XCTAssertThrowsError(try locator(rex).identify(label: "build-host")) {
      XCTAssertEqual($0 as? RexServerLocatorError, .noAnswer(label: "build-host"))
    }
  }

  /// A label `rex hosts` does not list is named as unknown, not as a host that did not answer. A listed label
  /// (including a second label for the same endpoint) that fails still did not answer, and so does any label when
  /// `rex hosts` itself cannot be read.
  func testAnUnknownLabelIsNotReportedAsSilent() throws {
    let rex = try baseRex()
    rex.answer(whoami: "nosuchhost", status: 1)
    XCTAssertThrowsError(try locator(rex).identify(label: "nosuchhost")) {
      XCTAssertEqual($0 as? RexServerLocatorError, .unknownHost(label: "nosuchhost"))
    }
    rex.answer(whoami: "build-host.example.net", status: 1)
    XCTAssertThrowsError(try locator(rex).identify(label: "build-host.example.net")) {
      XCTAssertEqual($0 as? RexServerLocatorError, .noAnswer(label: "build-host.example.net"))
    }

    let blind = FakeRex()
    blind.answer(localWhoami: try fixture("whoami-local.json"))
    blind.answer(whoami: "nosuchhost", status: 1)
    XCTAssertThrowsError(try locator(blind).identify(label: "nosuchhost")) {
      XCTAssertEqual($0 as? RexServerLocatorError, .noAnswer(label: "nosuchhost"))
    }
    XCTAssertEqual(
      RexServerLocatorError.unknownHost(label: "nosuchhost").description,
      "termdown: nosuchhost is not one of this Mac's Rex hosts. See rex hosts.")
  }

  /// A `rex hosts` that fails is named, not reported as a pane nobody holds.
  func testAFailedHostsListIsNamed() throws {
    let rex = FakeRex()
    rex.answer(localWhoami: try fixture("whoami-local.json"))
    rex.answer(local: try fixture("target-resolve-missing.json"))
    XCTAssertThrowsError(try locator(rex).locate(block: "block:sample-1", session: nil)) {
      XCTAssertEqual($0 as? RexServerLocatorError, .hostsUnreadable)
    }
    XCTAssertEqual(
      RexServerLocatorError.hostsUnreadable.description,
      "termdown: could not read this Mac's Rex hosts to find the server for this pane. Check them with rex hosts.")
  }

  /// The messages give the timeout the servers were actually given.
  func testMessagesNameTheTimeoutUsed() throws {
    let rex = try baseRex()
    rex.answer(local: try fixture("target-resolve-missing.json"))
    var located = locator(rex)
    located.timeout = 5
    XCTAssertThrowsError(try located.locate(block: "block:sample-1", session: nil)) {
      XCTAssertTrue(($0 as? RexServerLocatorError)?.description.contains("(after 5s)") == true, "\($0)")
    }
    XCTAssertThrowsError(try located.identify(label: "build-host")) {
      XCTAssertEqual("\($0)", "termdown: build-host did not answer (after 5s)")
    }
  }

  /// A pane on this Mac's own server is never written to the cache under its session.
  func testALocalPaneIsNotRemembered() throws {
    let rex = try baseRex()
    rex.answer(local: try fixture("target-resolve-found.json"))
    _ = try locator(rex).locate(block: "block:sample-1", session: "session:sample-1")
    XCTAssertNil(RexServerCache.load(cacheURL).server(session: "session:sample-1"))
  }

  /// A cache entry with no label (this Mac's own) is not probed as a host.
  func testAnEmptyLabelCacheEntryIsIgnored() throws {
    let rex = try baseRex()
    rex.answer(local: try fixture("target-resolve-missing.json"))
    rex.answer(label: "lab", json: try fixture("target-resolve-missing.json"))
    rex.answer(label: "build-host", json: try fixture("target-resolve-found.json"))
    rex.answer(whoami: "build-host", json: try fixture("whoami-remote.json"))
    try seedCache(session: "session:sample-1", label: "", endpoint: "unix:///sample.sock", instance: "local-instance")
    let server = try locator(rex).locate(block: "block:sample-1", session: "session:sample-1")
    XCTAssertEqual(server.label, "build-host")
    XCTAssertFalse(rex.calls.contains { $0.hasPrefix("-S  ") })
    XCTAssertTrue(rex.calls.contains("hosts --json"))
  }

  func testErrorMessages() {
    XCTAssertEqual(
      RexServerLocatorError.notFound(noAnswer: ["build-host", "lab"]).description,
      "termdown: could not find the Rex server for this pane. No answer from: build-host, lab (after 3s). Check them with rex hosts check."
    )
    XCTAssertEqual(
      RexServerLocatorError.notFound(noAnswer: []).description,
      "termdown: no Rex server this Mac knows holds this pane")
    XCTAssertEqual(
      RexServerLocatorError.tooOld(label: "build-host", revision: 21).description,
      "termdown: build-host runs Rex API revision 21; previews of its panes need revision 23 or later. Update Rex on build-host."
    )
    XCTAssertEqual(
      RexServerLocatorError.noAnswer(label: "build-host").description,
      "termdown: build-host did not answer (after 3s)")
  }
}
