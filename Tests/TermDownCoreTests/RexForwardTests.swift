import XCTest

@testable import TermDownCore

final class RexForwardTests: XCTestCase {
  private final class FakeRex: ProcessRunning, @unchecked Sendable {
    /// Answers keyed by the leading arguments after any `-S label`; the first matching prefix wins.
    var answers: [(prefix: [String], status: Int32, stdout: String)] = []
    var calls: [[String]] = []
    /// How many times a call starting with these arguments fails before it is answered.
    var failures: [[String]: Int] = [:]

    func run(_ executable: String, _ arguments: [String], timeout: TimeInterval?) throws -> (
      status: Int32, stdout: Data, stderr: Data
    ) {
      calls.append(arguments)
      let bare = arguments.starts(with: ["-S"]) ? Array(arguments.dropFirst(2)) : arguments
      for (prefix, remaining) in failures where remaining > 0 && bare.starts(with: prefix) {
        failures[prefix] = remaining - 1
        return (1, Data(), Data("transient".utf8))
      }
      for answer in answers where bare.starts(with: answer.prefix) {
        return (answer.status, Data(answer.stdout.utf8), Data())
      }
      return (1, Data(), Data("no answer".utf8))
    }

    var bareCalls: [[String]] { calls.map { $0.starts(with: ["-S"]) ? Array($0.dropFirst(2)) : $0 } }
  }

  private let remote = RexServer(
    label: "build-host", endpoint: "https://build-host.example.net", instanceID: "instance:sample", hostID: nil,
    apiRevision: 23, isLocal: false)

  private func fixture(_ name: String) throws -> URL {
    try XCTUnwrap(Bundle.module.resourceURL).appendingPathComponent("Fixtures/remote/\(name)")
  }

  private func json(_ data: Data) throws -> [String: Any] {
    try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
  }

  func testParsesThePortShareReports() throws {
    XCTAssertEqual(RexForward.parsePort("localhost:41234"), 41234)
    XCTAssertEqual(RexForward.parsePort("127.0.0.1:41234"), 41234)
    let line = try String(contentsOf: fixture("forward-share.stdout")).components(separatedBy: "\n")[0]
    XCTAssertEqual(RexForward.parsePort(line), 40001)
    XCTAssertNil(RexForward.parsePort("Error: the server is too old"))
  }

  func testFindsTheForwardByItsListenPort() throws {
    let data = try Data(contentsOf: fixture("forward-ls.json"))
    XCTAssertEqual(RexForward.forwardID(listJSON: data, remotePort: 40001), "block:sample-2")
    XCTAssertNil(RexForward.forwardID(listJSON: data, remotePort: 1))
    XCTAssertNil(RexForward.forwardID(listJSON: Data("not json".utf8), remotePort: 40001))
  }

  /// `forward ls -s <session>` for a session that is gone exits non-zero with "not found": the host answered, and
  /// the forward, which lived in that session, is gone with it. Any other failure is no answer.
  func testReadsWhetherTheForwardIsStillListed() throws {
    let data = try Data(contentsOf: fixture("forward-ls.json"))
    func listing(remote: Int?, local: Int? = nil, status: Int32 = 0, stdout: Data? = nil, stderr: String = "")
      -> RexForward.Listing
    {
      RexForward.listing(
        status: status, stdout: stdout ?? data, stderr: Data(stderr.utf8), remotePort: remote, localPort: local)
    }
    XCTAssertEqual(listing(remote: 40001), .listed(id: "block:sample-2"))
    XCTAssertEqual(listing(remote: 1), .gone)
    XCTAssertEqual(
      listing(remote: 40001, status: 3, stdout: Data(), stderr: "Error: session target \"session:x\" not found"), .gone)
    XCTAssertEqual(listing(remote: 40001, status: 1, stdout: Data(), stderr: "Error: connection refused"), .noAnswer)
    XCTAssertEqual(listing(remote: 40001, stdout: Data("not json".utf8)), .noAnswer)
  }

  /// With the remote port not yet known, the forward is found by the local port it connects to; with neither, an
  /// empty session is "gone" and one with other forwards is "unmatched", an answer and not silence.
  func testListingWithoutARemotePort() throws {
    let data = try Data(contentsOf: fixture("forward-ls.json"))
    XCTAssertEqual(
      RexForward.listing(status: 0, stdout: data, stderr: Data(), remotePort: nil, localPort: 40002),
      .listed(id: "block:sample-2"))
    XCTAssertEqual(RexForward.listing(status: 0, stdout: data, stderr: Data(), remotePort: nil, localPort: 5), .gone)
    XCTAssertEqual(
      RexForward.listing(status: 0, stdout: data, stderr: Data(), remotePort: nil, localPort: nil), .unmatched)
    XCTAssertEqual(
      RexForward.listing(
        status: 0, stdout: Data(#"{"forwards":[]}"#.utf8), stderr: Data(), remotePort: nil, localPort: nil), .gone)
    XCTAssertEqual(
      RexForward.listing(
        status: 3, stdout: Data(), stderr: Data("Error: session target \"session:x\" not found".utf8),
        remotePort: nil, localPort: nil), .gone)
  }

  func testHelperSessionCreatesOnceAndReuses() throws {
    let rex = FakeRex()
    let helper = HelperSession(rex: "rex", server: remote, runner: rex)
    rex.answers = [
      (["ls", "--json"], 0, #"{"sessions":[{"session_id":"session:other","label":"work"}]}"#),
      (["api", "call", "session.create"], 0, #"{"session_id":"session:made","label":"termdown"}"#),
    ]
    XCTAssertEqual(try helper.ensure(), "session:made")
    let create = try XCTUnwrap(rex.calls.first { $0.contains("session.create") })
    XCTAssertEqual(Array(create.prefix(2)), ["-S", "build-host"])
    XCTAssertEqual(try json(Data(try XCTUnwrap(create.last).utf8))["label"] as? String, "termdown")

    rex.calls = []
    rex.answers = [
      (
        ["ls", "--json"], 0,
        #"{"sessions":[{"session_id":"session:other","label":"work"},{"session_id":"session:kept","label":"termdown"}]}"#
      )
    ]
    XCTAssertEqual(try helper.ensure(), "session:kept")
    XCTAssertFalse(rex.calls.contains { $0.contains("session.create") })
  }

  func testRunHelperMakesADetachedKeepOpenBlock() throws {
    let rex = FakeRex()
    rex.answers = [(["api", "call", "session.new_block"], 0, #"{"block_id":"block:new"}"#)]
    let helper = HelperSession(rex: "rex", server: remote, runner: rex)

    XCTAssertEqual(
      try helper.runHelper(["python3", "-c", "print(1)"], session: "session:s", keepOpen: true), "block:new")
    let kept = try json(Data(try XCTUnwrap(rex.calls.last?.last).utf8))
    XCTAssertEqual(
      Array(try XCTUnwrap(rex.calls.last).prefix(5)), ["-S", "build-host", "api", "call", "session.new_block"])
    XCTAssertEqual(kept["session_id"] as? String, "session:s")
    XCTAssertEqual(kept["flavor"] as? String, "com.superlogical.terminal.shell")
    XCTAssertEqual(kept["label"] as? String, "termdown-helper")
    let keptOptions = try XCTUnwrap(kept["options"] as? [String: Any])
    XCTAssertEqual(keptOptions["command"] as? [String], ["python3", "-c", "print(1)"])
    XCTAssertEqual((keptOptions["exit"] as? [String: Any])?["on_completion"] as? Bool, false)

    _ = try helper.runHelper(["python3"], session: "session:s", keepOpen: false)
    let plain = try json(Data(try XCTUnwrap(rex.calls.last?.last).utf8))
    XCTAssertNil((plain["options"] as? [String: Any])?["exit"])
  }

  func testResultWaitsCapturesAndCloses() throws {
    let rex = FakeRex()
    let message = "termdown: this host has Python 3.6.9; termdown needs Python 3.8 or later"
    rex.answers = [
      (["wait"], 3, #"{"exit_code":3,"error":"exit status 3"}"#),
      (["capture"], 0, message + "\n"),
      (["block", "close"], 0, ""),
    ]
    let helper = HelperSession(rex: "rex", server: remote, runner: rex)
    let result = try helper.result(block: "block:new", session: "session:s")
    XCTAssertEqual(result.status, 3)
    XCTAssertEqual(result.output.trimmingCharacters(in: .whitespacesAndNewlines), message)
    XCTAssertEqual(
      rex.bareCalls,
      [
        ["wait", "block:new", "-s", "session:s", "--json"],
        ["capture", "-b", "block:new", "--trim", "--unwrap"],
        ["block", "close", "block:new", "-s", "session:s"],
      ])
  }

  func testResultClosesTheBlockEvenWhenWaitFails() throws {
    let rex = FakeRex()
    rex.answers = [(["block", "close"], 0, "")]
    let helper = HelperSession(rex: "rex", server: remote, runner: rex)
    XCTAssertThrowsError(try helper.result(block: "block:new", session: "session:s"))
    XCTAssertEqual(rex.bareCalls.last, ["block", "close", "block:new", "-s", "session:s"])
  }

  func testReleaseIgnoresTheCallersOwnBlock() throws {
    func blocks(_ ids: [String]) -> String {
      let entries = ids.map { #"{"block_id":"\#($0)","label":"termdown-helper"}"# }.joined(separator: ",")
      return #"{"blocks":[\#(entries)]}"#
    }
    let noForwards = #"{"forwards":[]}"#
    func killed(blocks ids: [String], forwards: String) -> Bool {
      let rex = FakeRex()
      rex.answers = [
        (["block", "ls"], 0, blocks(ids)), (["forward", "ls"], 0, forwards), (["kill"], 0, ""),
      ]
      HelperSession(rex: "rex", server: remote, runner: rex).releaseIfIdle("session:s", ignoring: "block:mine")
      return rex.bareCalls.contains(["kill", "session:s"])
    }
    XCTAssertTrue(killed(blocks: ["block:mine"], forwards: noForwards))
    XCTAssertFalse(killed(blocks: ["block:mine", "block:other"], forwards: noForwards))
    XCTAssertFalse(
      killed(blocks: ["block:mine"], forwards: try String(contentsOf: fixture("forward-ls.json"))))
  }

  func testStartReportsRexsError() throws {
    let script = FileManager.default.temporaryDirectory.appendingPathComponent("fake-rex-\(UUID().uuidString)")
    try "#!/bin/sh\necho 'Error: refused' >&2\nexit 1\n".write(to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
    defer { try? FileManager.default.removeItem(at: script) }

    do {
      _ = try RexForward.start(rex: script.path, server: remote, session: "session:s", localPort: 5000, timeout: 5)
      XCTFail("expected a failure")
    } catch let error as RexForwardError {
      XCTAssertEqual(error, .failed(host: "build-host", message: "Error: refused"))
      XCTAssertEqual(error.description, "termdown: could not open a tunnel to build-host: Error: refused")
    }
  }

  func testStartReadsThePortAndStopInterruptsTheChild() throws {
    let script = FileManager.default.temporaryDirectory.appendingPathComponent("fake-rex-\(UUID().uuidString)")
    let body = "#!/bin/sh\ntrap 'exit 0' INT\necho localhost:40001\nwhile :; do sleep 0.1; done\n"
    try body.write(to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
    defer { try? FileManager.default.removeItem(at: script) }

    let forward = try RexForward.start(
      rex: script.path, server: remote, session: "session:s", localPort: 5000, timeout: 5)
    XCTAssertEqual(forward.remotePort, 40001)
    XCTAssertGreaterThan(forward.pid, 0)

    let rex = FakeRex()
    rex.answers = [(["forward", "ls"], 0, try String(contentsOf: fixture("forward-ls.json")))]
    forward.identify(runner: rex)
    XCTAssertEqual(forward.id, "block:sample-2")

    rex.calls = []
    forward.stop(runner: rex)
    XCTAssertEqual(kill(forward.pid, 0), -1, "the child is gone")
    XCTAssertFalse(rex.bareCalls.contains { $0.starts(with: ["forward", "close"]) }, "a clean exit needs no close")
  }

  /// The child's pid is reported as soon as it is spawned, before the port wait, so a preview killed while waiting
  /// leaves a record that names the child.
  func testStartReportsTheChildBeforeThePortArrives() throws {
    let marker = FileManager.default.temporaryDirectory.appendingPathComponent("fake-rex-go-\(UUID().uuidString)")
    let script = try script(
      "trap 'exit 0' INT\nwhile [ ! -e '\(marker.path)' ]; do sleep 0.05; done\necho localhost:40001\nwhile :; do sleep 0.1; done"
    )
    defer {
      try? FileManager.default.removeItem(at: script)
      try? FileManager.default.removeItem(at: marker)
    }
    final class Seen: @unchecked Sendable {
      var pid: Int32?
      var markerExisted = true
    }
    let seen = Seen()
    let forward = try RexForward.start(
      rex: script.path, server: remote, session: "session:s", localPort: 5000, timeout: 5,
      spawned: { pid in
        seen.pid = pid
        seen.markerExisted = FileManager.default.fileExists(atPath: marker.path)
        FileManager.default.createFile(atPath: marker.path, contents: nil)
      })
    XCTAssertEqual(seen.pid, forward.pid)
    XCTAssertFalse(seen.markerExisted, "told before the port line could be printed")
    let rex = FakeRex()
    rex.answers = [(["forward", "ls"], 0, #"{"forwards":[]}"#)]
    forward.stop(runner: rex, interruptWait: 0.5, killWait: 0.5)
  }

  func testStopCanCapItsWaitsForAChildThatIgnoresSIGINT() throws {
    let script = try script("trap '' INT\necho localhost:40001\nwhile :; do sleep 0.1; done")
    defer { try? FileManager.default.removeItem(at: script) }
    let forward = try RexForward.start(
      rex: script.path, server: remote, session: "session:s", localPort: 5000, timeout: 5)
    let rex = FakeRex()
    rex.answers = [(["forward", "ls"], 0, #"{"forwards":[]}"#)]
    let start = Date()
    forward.stop(runner: rex, interruptWait: 0.2, killWait: 0.5)
    XCTAssertLessThan(Date().timeIntervalSince(start), 1)
    XCTAssertEqual(kill(forward.pid, 0), -1, "the child is gone")
    XCTAssertTrue(rex.bareCalls.contains { $0.starts(with: ["forward", "ls"]) })
  }

  private func script(_ body: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("fake-rex-\(UUID().uuidString)")
    try "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    return url
  }

  private let strayForward =
    #"{"forwards":[{"block_id":"block:stray","listen":"127.0.0.1:40000","connect":"127.0.0.1:5000"}]}"#

  func testStartReportsABadFirstLine() throws {
    let rex = try script("echo 'Error: too old'\nsleep 5")
    defer { try? FileManager.default.removeItem(at: rex) }
    XCTAssertThrowsError(
      try RexForward.start(
        rex: rex.path, server: remote, session: "session:s", localPort: 5000, timeout: 5, runner: FakeRex())
    ) {
      XCTAssertEqual($0 as? RexForwardError, .failed(host: "build-host", message: "Error: too old"))
    }
  }

  func testStartTimesOutAndEndsTheChild() throws {
    let rex = try script("sleep 5")
    defer { try? FileManager.default.removeItem(at: rex) }
    XCTAssertThrowsError(
      try RexForward.start(
        rex: rex.path, server: remote, session: "session:s", localPort: 5000, timeout: 0.5, runner: FakeRex())
    ) {
      XCTAssertEqual($0 as? RexForwardError, .failed(host: "build-host", message: "no answer within 0.5s"))
    }
  }

  /// The wait is long enough that the shell has set its trap before the signal comes.
  func testStartClosesTheForwardWhenTheChildNeedsSIGKILL() throws {
    let rex = try script("trap '' INT TERM\nwhile :; do sleep 0.1; done")
    defer { try? FileManager.default.removeItem(at: rex) }
    let fake = FakeRex()
    fake.answers = [(["forward", "ls"], 0, strayForward), (["forward", "close"], 0, "")]
    XCTAssertThrowsError(
      try RexForward.start(
        rex: rex.path, server: remote, session: "session:s", localPort: 5000, timeout: 2, runner: fake))
    XCTAssertTrue(fake.bareCalls.contains(["forward", "close", "block:stray", "-s", "session:s"]))
  }

  /// A failed start stops the child with SIGINT, as `stop` does, so `forward share` can close its own tunnel.
  func testAFailedStartInterruptsTheChild() throws {
    let marker = FileManager.default.temporaryDirectory.appendingPathComponent("forward-int-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: marker) }
    let rex = try script("trap 'touch \(marker.path); exit 0' INT\ntrap '' TERM\nwhile :; do sleep 0.1; done")
    defer { try? FileManager.default.removeItem(at: rex) }
    XCTAssertThrowsError(
      try RexForward.start(
        rex: rex.path, server: remote, session: "session:s", localPort: 5000, timeout: 2, runner: FakeRex()))
    XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
  }

  /// Once the setup budget is spent the capped runner refuses every call, so the cleanup after a SIGKILL runs on its
  /// own runner and still closes the tunnel.
  func testAFailedStartCleansUpEvenWhenTheBudgetIsSpent() throws {
    let rex = try script("trap '' INT TERM\nwhile :; do sleep 0.1; done")
    defer { try? FileManager.default.removeItem(at: rex) }
    let spent = RemoteBudget(total: 0, reserve: 0).capping(FakeRex())
    let cleanup = FakeRex()
    cleanup.answers = [(["forward", "ls"], 0, strayForward), (["forward", "close"], 0, "")]
    XCTAssertThrowsError(
      try RexForward.start(
        rex: rex.path, server: remote, session: "session:s", localPort: 5000, timeout: 2, runner: spent,
        cleanup: cleanup))
    XCTAssertTrue(cleanup.bareCalls.contains(["forward", "close", "block:stray", "-s", "session:s"]))
  }

  /// Answers nothing, and takes the whole of each call's timeout to do so, like a host that has stopped answering.
  private final class SilentRex: ProcessRunning, @unchecked Sendable {
    func run(_ executable: String, _ arguments: [String], timeout: TimeInterval?) throws -> (
      status: Int32, stdout: Data, stderr: Data
    ) {
      Thread.sleep(forTimeInterval: min(timeout ?? 5, 5))
      return (1, Data(), Data())
    }
  }

  /// The probe's worst case: the port wait ends as the work budget does (11 s less the 3 s reserve), the child ignores
  /// SIGINT and the host answers nothing. The stop and its cleanup take the forward's share of the reserve, and the
  /// `check` block and session get the rest, so the whole run still ends inside the 11 s budget, before the Lua's 12 s.
  func testAFailedProbeForwardStopsWithinItsShareOfTheReserve() throws {
    let limits = RexRemoteProbeHost.startFailureStop
    XCTAssertLessThanOrEqual(
      RexRemoteProbeHost.forwardRelease + RexRemoteProbeHost.sessionRelease, RemoteBudget.releaseReserve)
    XCTAssertEqual(limits.total, RexRemoteProbeHost.forwardRelease)
    let workEnds = RemoteBudget.total - RemoteBudget.releaseReserve
    XCTAssertLessThanOrEqual(workEnds + limits.total + RexRemoteProbeHost.sessionRelease, RemoteBudget.total)

    let rex = try script("trap '' INT TERM\nwhile :; do sleep 0.1; done")
    defer { try? FileManager.default.removeItem(at: rex) }
    let timeout: TimeInterval = 0.5
    let started = ProcessInfo.processInfo.systemUptime
    XCTAssertThrowsError(
      try RexForward.start(
        rex: rex.path, server: remote, session: "session:s", localPort: 5000, timeout: timeout,
        runner: RemoteBudget(total: 0, reserve: 0).capping(FakeRex()), cleanup: SilentRex(), stopLimits: limits))
    let stopping = ProcessInfo.processInfo.systemUptime - started - timeout
    XCTAssertLessThanOrEqual(stopping, limits.total + 0.25, "the stop took \(stopping)s")
  }

  /// With the probe's shorter waits, a child that honours SIGINT is still stopped by it, so it closes its own tunnel.
  func testAFailedProbeForwardIsStillInterrupted() throws {
    let marker = FileManager.default.temporaryDirectory.appendingPathComponent("forward-int-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: marker) }
    let rex = try script("trap 'touch \(marker.path); exit 0' INT\ntrap '' TERM\nwhile :; do sleep 0.1; done")
    defer { try? FileManager.default.removeItem(at: rex) }
    let cleanup = FakeRex()
    XCTAssertThrowsError(
      try RexForward.start(
        rex: rex.path, server: remote, session: "session:s", localPort: 5000, timeout: 1, runner: FakeRex(),
        cleanup: cleanup, stopLimits: RexRemoteProbeHost.startFailureStop))
    XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
    XCTAssertTrue(cleanup.calls.isEmpty, "an interrupted child closes its own forward")
  }

  func testStopClosesAStaleForwardWhenTheChildAlreadyDied() throws {
    let rex = try script("echo localhost:40001\nwhile :; do sleep 0.1; done")
    defer { try? FileManager.default.removeItem(at: rex) }
    let forward = try RexForward.start(rex: rex.path, server: remote, session: "session:s", localPort: 5000, timeout: 5)
    kill(forward.pid, SIGKILL)
    while kill(forward.pid, 0) == 0 { usleep(10_000) }
    let fake = FakeRex()
    fake.answers = [
      (["forward", "ls"], 0, try String(contentsOf: fixture("forward-ls.json"))), (["forward", "close"], 0, ""),
    ]
    forward.stop(runner: fake)
    XCTAssertTrue(fake.bareCalls.contains(["forward", "close", "block:sample-2", "-s", "session:s"]))
  }

  func testEnsureKillsASessionItCreatedButCouldNotRead() throws {
    // First listing shows none, so ensure creates; the create reply is unparseable; the re-list finds the session.
    final class Sequenced: ProcessRunning, @unchecked Sendable {
      var calls: [[String]] = []
      var lists = 0
      func run(_ executable: String, _ arguments: [String], timeout: TimeInterval?) throws -> (
        status: Int32, stdout: Data, stderr: Data
      ) {
        calls.append(arguments)
        let bare = arguments.dropFirst(2).map { $0 }
        if bare == ["ls", "--json"] {
          lists += 1
          let body =
            lists == 1 ? #"{"sessions":[]}"# : #"{"sessions":[{"session_id":"session:made","label":"termdown"}]}"#
          return (0, Data(body.utf8), Data())
        }
        if bare.starts(with: ["api", "call", "session.create"]) { return (0, Data("garbage".utf8), Data()) }
        return (0, Data(), Data())
      }
    }
    let sequenced = Sequenced()
    XCTAssertThrowsError(try HelperSession(rex: "rex", server: remote, runner: sequenced).ensure())
    XCTAssertTrue(sequenced.calls.contains(["-S", "build-host", "kill", "session:made"]))
  }

  func testReleaseRetriesAListingOnceThenReportsFalse() throws {
    let rex = FakeRex()
    rex.answers = [
      (["block", "ls"], 0, #"{"blocks":[]}"#), (["forward", "ls"], 0, #"{"forwards":[]}"#), (["kill"], 0, ""),
    ]
    rex.failures[["block", "ls"]] = 1
    let helper = HelperSession(rex: "rex", server: remote, runner: rex)
    XCTAssertTrue(helper.releaseIfIdle("session:s", ignoring: nil))
    XCTAssertTrue(rex.bareCalls.contains(["kill", "session:s"]))

    let stuck = FakeRex()
    stuck.answers = [
      (["block", "ls"], 0, #"{"blocks":[]}"#), (["forward", "ls"], 0, #"{"forwards":[]}"#), (["kill"], 0, ""),
    ]
    stuck.failures[["forward", "ls"]] = 2
    XCTAssertFalse(HelperSession(rex: "rex", server: remote, runner: stuck).releaseIfIdle("session:s", ignoring: nil))
    XCTAssertFalse(stuck.bareCalls.contains { $0.first == "kill" })
  }
}
