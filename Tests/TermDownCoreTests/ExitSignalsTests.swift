import Foundation
import XCTest

@testable import TermDownCore

final class ExitSignalsTests: XCTestCase {
  func testExitSignalsRunTheHandlerOnceAndRestoreTheOldAction() {
    let got = DispatchSemaphore(value: 0)
    let signals = ExitSignals(signals: [SIGUSR2]) { number in
      XCTAssertEqual(number, SIGUSR2)
      got.signal()
    }
    kill(getpid(), SIGUSR2)
    XCTAssertEqual(got.wait(timeout: .now() + 5), .success)
    signals.cancel()
    var action = sigaction()
    sigaction(SIGUSR2, nil, &action)
    XCTAssertEqual(unsafeBitCast(action.__sigaction_u.__sa_handler, to: Int.self), unsafeBitCast(SIG_DFL, to: Int.self))
  }

  /// A child started while the signals are held off must still act on SIGINT: `RexForward.stop` relies on it. A shell
  /// cannot trap a signal that was ignored when it started, so an inherited ignore shows up as a child that keeps
  /// running.
  func testAForwardStartedWhileInstalledStillStopsOnSIGINT() throws {
    let script = FileManager.default.temporaryDirectory.appendingPathComponent("fake-rex-\(UUID().uuidString)")
    try "#!/bin/sh\ntrap 'exit 0' INT\necho localhost:40001\nwhile :; do sleep 0.05; done\n".write(
      to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
    defer { try? FileManager.default.removeItem(at: script) }

    let signals = ExitSignals { _ in }
    defer { signals.cancel() }
    let server = RexServer(
      label: "build-host", endpoint: "https://build-host.example.net", instanceID: "instance:sample", hostID: nil,
      apiRevision: 23, isLocal: false)
    let forward = try RexForward.start(
      rex: script.path, server: server, session: "session:s", localPort: 5000, timeout: 5)

    final class Recorder: ProcessRunning, @unchecked Sendable {
      var calls: [[String]] = []
      func run(_ executable: String, _ arguments: [String], timeout: TimeInterval?) throws -> (
        status: Int32, stdout: Data, stderr: Data
      ) {
        calls.append(arguments)
        return (0, Data(#"{"forwards":[]}"#.utf8), Data())
      }
    }
    let rex = Recorder()
    let start = Date()
    forward.stop(runner: rex)
    XCTAssertLessThan(Date().timeIntervalSince(start), 1.5, "SIGINT ended the child")
    XCTAssertTrue(rex.calls.isEmpty, "a clean exit needs no listing")
  }
}
