import Foundation
import XCTest

@testable import TermDownCore

final class RemoteProbeTests: XCTestCase {
  /// Plays the helper: on runHelper it connects to the listener's port and answers like the real one.
  final class FakeHost: RemoteProbeHost, @unchecked Sendable {
    let label = "build-host"
    var calls: [String] = []
    var python = "3.12.3"
    var result = RemoteProbeResult(
      sessionID: "s1", sessionDirectory: "/home/sample/proj", transcriptDirectory: "/home/sample/proj",
      touched: [.init(path: "/home/sample/proj/docs/plan.md", wrote: true)], directories: ["/home/sample/proj"],
      files: ["/home/sample/proj/docs/plan.md": "/home/sample/proj/docs/plan.md"], search: [:])
    /// What the fake helper does once connected.
    enum Behaviour {
      case answer, neverConnect, wrongToken
      case byeFirst(String)
      case silent
    }
    var behaviour = Behaviour.answer
    var checkError: Error?
    /// How long checkHelper takes, to spend the budget.
    var checkStall: TimeInterval = 0
    /// The probe request the fake helper received.
    var received: RemoteProbeRequest?
    private var localPort = 0
    private var token: String?
    let finished = DispatchSemaphore(value: 0)

    func startForward(localPort: Int) throws -> Int {
      calls.append("startForward")
      self.localPort = localPort
      return 50_000
    }

    func installHelper(token: String?, id: String) throws {
      calls.append("installHelper")
      self.token = token
    }

    func checkHelper() throws -> String {
      calls.append("checkHelper")
      if checkStall > 0 { Thread.sleep(forTimeInterval: checkStall) }
      if let checkError { throw checkError }
      return python
    }

    func runHelper(mode: String, arguments: [String]) throws -> String {
      calls.append("runHelper \(mode)")
      guard let index = arguments.firstIndex(of: "--id"), index + 1 < arguments.count else {
        throw POSIXError(.EINVAL)
      }
      let id = arguments[index + 1]
      let port = localPort
      let token = token ?? ""
      let behaviour = behaviour
      let result = result
      if case .neverConnect = behaviour {
        finished.signal()
        return "block:sample-1"
      }
      Thread {
        defer { self.finished.signal() }
        self.playHelper(port: port, id: id, token: token, behaviour: behaviour, result: result)
      }.start()
      return "block:sample-1"
    }

    func release() {
      calls.append("release")
    }

    private func playHelper(port: Int, id: String, token: String, behaviour: Behaviour, result: RemoteProbeResult) {
      let fd = socket(AF_INET, SOCK_STREAM, 0)
      guard fd >= 0 else { return }
      defer { close(fd) }
      var on: Int32 = 1
      setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
      var address = sockaddr_in()
      address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
      address.sin_family = sa_family_t(AF_INET)
      address.sin_addr.s_addr = inet_addr("127.0.0.1")
      address.sin_port = UInt16(port).bigEndian
      let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
        }
      }
      guard connected else { return }
      var sent = token
      if case .wrongToken = behaviour { sent = String(repeating: "cd", count: 32) }
      let hello = RelayHello(role: "probe", id: id, token: sent, helper: "1a2b3c4d", python: python)
      guard let body = try? JSONEncoder().encode(hello), write(fd, RelayFrame(.hello, body)) else { return }
      var reader = RelayFrameReader(expectsHelloFirst: false)
      var frames: [RelayFrame] = []
      func next() -> RelayFrame? {
        while frames.isEmpty {
          var buffer = [UInt8](repeating: 0, count: 65_536)
          let count = read(fd, &buffer, buffer.count)
          guard count > 0, let more = try? reader.feed(Data(buffer[0..<count])) else { return nil }
          frames += more
        }
        return frames.removeFirst()
      }
      guard let welcome = next(), welcome.type == .welcome else { return }
      switch behaviour {
      case .byeFirst(let message):
        _ = write(fd, RelayFrame(.control, RelayControl.bye(reason: "error", message: message).json))
      case .silent:
        _ = next()
      default:
        guard let frame = next(), frame.type == .control,
          case .probe(let request) = try? RelayControl(json: frame.payload)
        else { return }
        received = request
        _ = write(fd, RelayFrame(.control, RelayControl.probeResult(result).json))
        _ = write(fd, RelayFrame(.control, RelayControl.bye(reason: "done", message: nil).json))
      }
      // Linger until the Mac closes, as the real helper does.
      _ = next()
    }

    private func write(_ fd: Int32, _ frame: RelayFrame) -> Bool {
      frame.encoded.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, $0.count) == $0.count }
    }
  }

  let sampleRequest = RemoteProbeRequest(
    pids: [4242], directories: ["/home/sample/proj"], home: "/home/sample", tokens: ["docs/plan.md"], claudeDir: nil,
    searchTime: 1, transcriptTail: 12_000_000)

  func probe(_ host: FakeHost) -> RemoteProbe {
    RemoteProbe(
      host: host, listener: { try RelayListener(host: "build-host") }, token: { String(repeating: "ab", count: 32) },
      id: { "p1" })
  }

  func testProbeRunsInOrderAndReturnsTheHelpersAnswer() throws {
    let host = FakeHost()
    let result = try probe(host).run(sampleRequest)
    XCTAssertEqual(result, host.result)
    XCTAssertEqual(host.calls, ["startForward", "installHelper", "checkHelper", "runHelper probe", "release"])
    XCTAssertEqual(host.finished.wait(timeout: .now() + 5), .success)
    XCTAssertEqual(host.received, sampleRequest)
  }

  func testPythonMissingStopsBeforeRunning() {
    let host = FakeHost()
    host.checkError = RemoteHelperError.pythonMissing("build-host")
    XCTAssertThrowsError(try probe(host).run(sampleRequest)) {
      XCTAssertEqual($0 as? RemoteHelperError, .pythonMissing("build-host"))
    }
    XCTAssertEqual(host.calls.last, "release")
    XCTAssertFalse(host.calls.contains { $0.hasPrefix("runHelper") })
  }

  func testReleaseRunsWhenTheHelperNeverConnects() {
    let host = FakeHost()
    host.behaviour = .neverConnect
    var probe = probe(host)
    probe.acceptDeadline = 0.5
    XCTAssertThrowsError(try probe.run(sampleRequest)) {
      XCTAssertEqual(
        ($0 as? CustomStringConvertible)?.description,
        "termdown: the helper on build-host could not connect to this Mac (no connection arrived). Try again.")
    }
    XCTAssertEqual(host.calls.last, "release")
  }

  func testAWrongTokenIsRefusedAndNamedInTheError() {
    let host = FakeHost()
    host.behaviour = .wrongToken
    var probe = probe(host)
    probe.acceptDeadline = 1
    XCTAssertThrowsError(try probe.run(sampleRequest)) {
      XCTAssertEqual(
        ($0 as? CustomStringConvertible)?.description,
        "termdown: the helper on build-host could not connect to this Mac (refused: token). Try again.")
    }
    XCTAssertEqual(host.calls.last, "release")
  }

  func testAHelperThatEndsBeforeAnsweringReportsItsMessage() {
    let host = FakeHost()
    host.behaviour = .byeFirst("termdown: the probe failed")
    XCTAssertThrowsError(try probe(host).run(sampleRequest)) {
      XCTAssertEqual($0 as? RemoteProbeError, .ended(host: "build-host", message: "termdown: the probe failed"))
    }
    XCTAssertEqual(host.calls.last, "release")
  }

  func testAHelperThatNeverAnswersTimesOut() {
    let host = FakeHost()
    host.behaviour = .silent
    var probe = probe(host)
    probe.answerDeadline = 0.5
    XCTAssertThrowsError(try probe.run(sampleRequest)) {
      XCTAssertEqual($0 as? RemoteProbeError, .noAnswer(host: "build-host"))
    }
    XCTAssertEqual(host.calls.last, "release")
  }

  func testDefaultDeadlineFitsTheActionBudget() {
    XCTAssertEqual(RemoteProbe(host: FakeHost(), listener: { try RelayListener(host: "build-host") }).acceptDeadline, 6)
  }

  func testTokensAre64LowercaseHexDigitsAndFresh() {
    let first = RemoteProbe.newToken()
    XCTAssertEqual(first.count, 64)
    XCTAssertTrue(first.allSatisfy { "0123456789abcdef".contains($0) })
    XCTAssertNotEqual(first, RemoteProbe.newToken())
  }

  func testABudgetSpentBeforeTheHelperRunsFailsNamingTheHostAndReleases() {
    let host = FakeHost()
    host.checkStall = 0.6
    var probe = probe(host)
    probe.budget = RemoteBudget(total: 0.5, reserve: 0)
    XCTAssertThrowsError(try probe.run(sampleRequest)) {
      XCTAssertEqual($0 as? RemoteProbeError, .outOfTime(host: "build-host", after: 0.5))
      XCTAssertEqual(
        ($0 as? CustomStringConvertible)?.description, "termdown: build-host did not answer in time (after 0.5s)")
    }
    XCTAssertFalse(host.calls.contains { $0.hasPrefix("runHelper") })
    XCTAssertEqual(host.calls.last, "release")
  }

  func testTheAcceptWaitIsCappedByTheBudgetLeftBeforeTheReleaseReserve() {
    let host = FakeHost()
    host.behaviour = .neverConnect
    var probe = probe(host)
    probe.budget = RemoteBudget(total: 1, reserve: 0.5)
    let start = Date()
    XCTAssertThrowsError(try probe.run(sampleRequest)) {
      XCTAssertEqual($0 as? RemoteProbeError, .outOfTime(host: "build-host", after: 1))
    }
    XCTAssertLessThan(Date().timeIntervalSince(start), 1)
    XCTAssertEqual(host.calls.last, "release")
  }

  func testTheDefaultBudgetLeavesTheActionRoomToReport() {
    XCTAssertEqual(RemoteBudget.total, 11)
    XCTAssertEqual(RemoteBudget.releaseReserve, 3)
    XCTAssertLessThanOrEqual(
      RexRemoteProbeHost.forwardRelease + RexRemoteProbeHost.sessionRelease, RemoteBudget.releaseReserve)
  }

  /// Records each call's timeout; the calls named in `stall` block until `resume` is signalled.
  final class StallingRex: ProcessRunning, @unchecked Sendable {
    let lock = NSLock()
    var calls: [(arguments: [String], timeout: TimeInterval?)] = []
    var stall: Set<String> = []
    /// Calls that run until their timeout, as a `ProcessRunner` call to a silent host does, then fail.
    var expire: Set<String> = []
    let reached = DispatchSemaphore(value: 0)
    let resume = DispatchSemaphore(value: 0)

    func run(_ executable: String, _ arguments: [String], timeout: TimeInterval?) throws -> (
      status: Int32, stdout: Data, stderr: Data
    ) {
      lock.withLock { calls.append((arguments, timeout)) }
      let rest = arguments.first == "-S" ? Array(arguments.dropFirst(2)) : arguments
      let verb = rest.prefix(2).joined(separator: " ")
      if expire.contains(rest[0]) {
        Thread.sleep(forTimeInterval: min(timeout ?? 2, 2))
        throw ProcessRunnerError(message: "rex timed out")
      }
      if stall.contains(rest[0]) || stall.contains(verb) {
        reached.signal()
        resume.wait()
        return (1, Data(), Data("stopped".utf8))
      }
      func ok(_ text: String) -> (Int32, Data, Data) { (0, Data(text.utf8), Data()) }
      switch verb {
      case "ls --json": return ok(#"{"sessions":[{"session_id":"session:td","label":"termdown"}]}"#)
      case "api call": return ok(#"{"block_id":"block:check-1"}"#)
      case "block ls": return ok(#"{"blocks":[]}"#)
      case "forward ls": return ok(#"{"forwards":[]}"#)
      case "block call": return ok(#"{"entries":[]}"#)
      default: return ok("{}")
      }
    }

    var argumentLists: [[String]] { lock.withLock { calls.map(\.arguments) } }
  }

  let server = RexServer(
    label: "build-host", endpoint: "https://build-host.example.net", instanceID: "instance:sample", hostID: nil,
    apiRevision: 23, isLocal: false)

  func makeHost(_ rex: StallingRex, executable: String = "/usr/bin/false") -> RexRemoteProbeHost {
    let cache = FileManager.default.temporaryDirectory.appendingPathComponent("termdown-probe-\(UUID().uuidString)")
    return RexRemoteProbeHost(
      rex: executable, server: server, anchor: "block:sample-1", session: "session:sample-1", runner: rex,
      cache: cache.appendingPathComponent("servers.json"), cacheLock: cache.appendingPathComponent("servers.lock"))
  }

  func testTheBudgetCapsEveryCallAndRefusesOnceSpent() throws {
    let rex = StallingRex()
    let capped = RemoteBudget(total: 5, reserve: 1).capping(rex)
    _ = try capped.run("/usr/bin/false", ["a"], timeout: nil)
    _ = try capped.run("/usr/bin/false", ["b"], timeout: 100)
    _ = try capped.run("/usr/bin/false", ["c"], timeout: 0.5)
    let timeouts = rex.calls.map { $0.timeout ?? -1 }
    XCTAssertLessThanOrEqual(timeouts[0], 4)
    XCTAssertGreaterThan(timeouts[0], 3)
    XCTAssertLessThanOrEqual(timeouts[1], 4)
    XCTAssertEqual(timeouts[2], 0.5)
    XCTAssertThrowsError(try RemoteBudget(total: 1, reserve: 1).capping(rex).run("/usr/bin/false", ["d"], timeout: nil))
    XCTAssertEqual(rex.calls.count, 3)
  }

  func testReleaseDuringACheckClosesTheCheckBlockAndTheSession() throws {
    let rex = StallingRex()
    rex.stall = ["wait"]
    let host = makeHost(rex)
    let done = DispatchSemaphore(value: 0)
    Thread {
      _ = try? host.checkHelper()
      done.signal()
    }.start()
    XCTAssertEqual(rex.reached.wait(timeout: .now() + 5), .success)
    host.release()
    let lists = rex.argumentLists
    XCTAssertTrue(lists.contains(["-S", "build-host", "block", "close", "block:check-1", "-s", "session:td"]))
    XCTAssertTrue(lists.contains(["-S", "build-host", "kill", "session:td"]))
    rex.resume.signal()
    XCTAssertEqual(done.wait(timeout: .now() + 5), .success)
    let kills = rex.argumentLists.filter { $0.contains("kill") }
    host.release()
    XCTAssertEqual(rex.argumentLists.filter { $0.contains("kill") }, kills, "a second release does nothing")
  }

  func testReleaseDuringAnUploadRemovesTheStagingDirectory() throws {
    let rex = StallingRex()
    rex.stall = ["cp"]
    let host = makeHost(rex)
    func staged() -> Set<String> {
      let names = (try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path))
      return Set((names ?? []).filter { $0.hasPrefix("termdown-stage-") })
    }
    let before = staged()
    let done = DispatchSemaphore(value: 0)
    Thread {
      _ = try? host.installHelper(token: String(repeating: "ab", count: 32), id: "p1")
      done.signal()
    }.start()
    XCTAssertEqual(rex.reached.wait(timeout: .now() + 5), .success)
    XCTAssertFalse(staged().subtracting(before).isEmpty, "the upload is staged")
    host.release()
    XCTAssertTrue(staged().subtracting(before).isEmpty)
    rex.resume.signal()
    XCTAssertEqual(done.wait(timeout: .now() + 5), .success)
  }

  func testReleaseClosesACheckBlockWhoseWaitRanOutTheBudget() throws {
    let rex = StallingRex()
    rex.expire = ["wait"]
    let host = makeHost(rex)
    host.budget = RemoteBudget(total: 0.4, reserve: 0)
    XCTAssertThrowsError(try host.checkHelper())
    let before = rex.argumentLists.count
    host.release()
    let released = Array(rex.argumentLists.dropFirst(before))
    XCTAssertTrue(released.contains(["-S", "build-host", "block", "close", "block:check-1", "-s", "session:td"]))
    XCTAssertTrue(released.contains(["-S", "build-host", "kill", "session:td"]))
  }

  func testReleaseFinishesWithinItsReserveWhenTheForwardIgnoresSIGINT() throws {
    let script = FileManager.default.temporaryDirectory.appendingPathComponent("fake-rex-\(UUID().uuidString)")
    try "#!/bin/sh\ntrap '' INT\necho localhost:40001\nwhile :; do sleep 0.1; done\n".write(
      to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
    defer { try? FileManager.default.removeItem(at: script) }
    let rex = StallingRex()
    let host = makeHost(rex, executable: script.path)
    XCTAssertEqual(try host.startForward(localPort: 5000), 40001)
    let start = Date()
    host.release()
    XCTAssertLessThan(Date().timeIntervalSince(start), RemoteBudget.releaseReserve)
    XCTAssertTrue(rex.argumentLists.contains { $0.contains("forward") && $0.contains("ls") })
    XCTAssertTrue(rex.argumentLists.contains(["-S", "build-host", "kill", "session:td"]))
  }
}
