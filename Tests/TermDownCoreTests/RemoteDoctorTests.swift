import Foundation
import Testing

@testable import TermDownCore

@Suite struct RemoteDoctorTests {
  func record(
    forward: RemotePreviewRecord.Forward? = .init(id: "block:sample-2", port: 40001, pid: 4242, session: "termdown")
  ) -> RemotePreviewRecord {
    RemotePreviewRecord(
      id: "r1", pid: 1, started: 0, server: "build-host", endpoint: "https://build-host.example.net",
      session: "session:sample-1", anchor: "block:sample-1", relay: nil, file: "/h/a.md", forward: forward,
      viewerPID: nil, mirror: "/Users/sample/mirror/r1")
  }

  func cache(hash: String?) -> RexServerCache {
    var cache = RexServerCache()
    let server = RexServer(
      label: "build-host", endpoint: "https://build-host.example.net", instanceID: "i1", hostID: nil, apiRevision: 23,
      isLocal: false)
    cache.remember(session: "session:sample-1", server: server, now: Date())
    if let hash { cache.recordHelper(instance: "i1", hash: hash, python: "3.12.3") }
    return cache
  }

  @Test func noRecordsIsOK() {
    #expect(
      RemoteDoctor.report(
        records: [], cache: RexServerCache(), forward: { _ in .gone }, isRunning: { _ in false }
      ).lines
        == [DiagnosticLine(level: .ok, text: "no leftover remote previews")])
  }

  @Test func deadRecordWithListedForward() {
    let lines = RemoteDoctor.report(
      records: [record()], cache: RexServerCache(), forward: { _ in .listed(id: "block:sample-2") },
      isRunning: { _ in false }
    ).lines
    #expect(
      lines == [
        DiagnosticLine(level: .fail, text: "remote preview of build-host:/h/a.md ended without cleaning up"),
        DiagnosticLine(level: .info, text: "close its forward with: rex -S build-host forward close block:sample-2"),
      ])
  }

  @Test func deadRecordWithUnreachableHost() {
    let lines = RemoteDoctor.report(
      records: [record()], cache: RexServerCache(), forward: { _ in .noAnswer }, isRunning: { _ in false }
    ).lines
    #expect(
      lines == [
        DiagnosticLine(level: .fail, text: "remote preview of build-host:/h/a.md ended without cleaning up"),
        DiagnosticLine(level: .info, text: "build-host did not answer; its forward may still be open"),
      ])
  }

  @Test func deadRecordWhoseForwardIsGoneButWhoseChildRuns() {
    let lines = RemoteDoctor.report(
      records: [record()], cache: RexServerCache(), forward: { _ in .gone }, isRunning: { _ in true }
    ).lines
    #expect(
      lines == [
        DiagnosticLine(level: .fail, text: "remote preview of build-host:/h/a.md ended without cleaning up"),
        DiagnosticLine(level: .info, text: "its processes are still running: forward 4242"),
      ])
  }

  @Test func leftoverChildPidsAreListed() {
    var withViewer = record()
    withViewer.viewerPID = 4343
    let report = RemoteDoctor.report(
      records: [withViewer], cache: RexServerCache(), forward: { _ in .listed(id: "block:sample-2") },
      isRunning: { $0 == 4242 || $0 == 4343 })
    #expect(
      report.lines == [
        DiagnosticLine(level: .fail, text: "remote preview of build-host:/h/a.md ended without cleaning up"),
        DiagnosticLine(level: .info, text: "close its forward with: rex -S build-host forward close block:sample-2"),
        DiagnosticLine(level: .info, text: "its processes are still running: forward 4242, viewer 4343"),
      ])
    #expect(report.finished.isEmpty)

    let viewerOnly = RemoteDoctor.report(
      records: [withViewer], cache: RexServerCache(), forward: { _ in .gone }, isRunning: { $0 == 4343 })
    #expect(viewerOnly.lines.last == DiagnosticLine(level: .info, text: "its processes are still running: viewer 4343"))
    #expect(viewerOnly.finished.isEmpty)
  }

  /// A dead preview with nothing left open (forward not listed, no child running) is reported once and its record
  /// is handed back for removal, so doctor does not fail for it again.
  @Test func deadRecordWithNothingLeftIsFinished() {
    let gone = record()
    let report = RemoteDoctor.report(
      records: [gone], cache: RexServerCache(), forward: { _ in .gone }, isRunning: { _ in false })
    #expect(
      report.lines == [
        DiagnosticLine(
          level: .info,
          text:
            "remote preview of build-host:/h/a.md ended without cleaning up; nothing of it is left, so its record was removed"
        ),
        DiagnosticLine(level: .ok, text: "no leftover remote previews"),
      ])
    #expect(report.finished == [gone])

    let unknown = RemoteDoctor.report(
      records: [gone], cache: RexServerCache(), forward: { _ in .noAnswer }, isRunning: { _ in false })
    #expect(unknown.finished.isEmpty)
    #expect(unknown.lines.first?.level == .fail)
  }

  /// Killed while its forward was starting: the record names the child and its session but no port or id yet. A
  /// running child, or a host that cannot say, keeps the record and its FAIL.
  @Test func aForwardStillStartingIsNotTakenForGone() {
    let starting = record(forward: .init(id: nil, port: nil, pid: 4242, session: "session:sample-3"))
    let running = RemoteDoctor.report(
      records: [starting], cache: RexServerCache(), forward: { _ in .gone }, isRunning: { $0 == 4242 })
    #expect(running.finished.isEmpty)
    #expect(running.lines.first?.level == .fail)
    #expect(running.lines.contains(DiagnosticLine(level: .info, text: "its processes are still running: forward 4242")))
    let unknown = RemoteDoctor.report(
      records: [starting], cache: RexServerCache(), forward: { _ in .noAnswer }, isRunning: { _ in false })
    #expect(unknown.finished.isEmpty)
  }

  /// Killed as its forward started: no port or id was recorded, and the host lists forwards this record cannot be
  /// matched to. The host did answer, so doctor says what it found and how to look, not that the host was silent.
  @Test func aForwardThatCannotBeMatchedIsNotCalledSilence() {
    let starting = record(forward: .init(id: nil, port: nil, pid: 4242, session: "session:sample-3"))
    let report = RemoteDoctor.report(
      records: [starting], cache: RexServerCache(), forward: { _ in .unmatched }, isRunning: { _ in false })
    #expect(
      report.lines == [
        DiagnosticLine(level: .fail, text: "remote preview of build-host:/h/a.md ended without cleaning up"),
        DiagnosticLine(
          level: .info,
          text:
            "build-host lists forwards in session:sample-3 that this record cannot be matched to; see them with: "
            + "rex -S build-host forward ls -s session:sample-3"),
      ])
    #expect(report.finished.isEmpty)
  }

  /// A forward found by its local port names its own id in the close command, even though the record has none.
  @Test func aForwardFoundByItsLocalPortIsNamed() {
    let starting = record(forward: .init(id: nil, port: nil, pid: 4242, session: "termdown", localPort: 40002))
    let lines = RemoteDoctor.report(
      records: [starting], cache: RexServerCache(), forward: { _ in .listed(id: "block:sample-2") },
      isRunning: { _ in false }
    ).lines
    #expect(
      lines.contains(
        DiagnosticLine(level: .info, text: "close its forward with: rex -S build-host forward close block:sample-2")))
    #expect(!lines.contains { $0.text.contains("<forward id>") })
  }

  @Test func cachedHelperIsMentioned() {
    let lines = RemoteDoctor.report(
      records: [], cache: cache(hash: RemoteHelper.hash), forward: { _ in .gone }, isRunning: { _ in false }
    ).lines
    #expect(
      lines == [
        DiagnosticLine(level: .ok, text: "no leftover remote previews"),
        DiagnosticLine(level: .info, text: "remote host build-host: Rex API 23, python3 3.12.3, helper current"),
        DiagnosticLine(
          level: .info,
          text:
            "build-host keeps termdown's helper at ~/.cache/termdown/termdown-helper-\(RemoteHelper.hash).py (remove it by hand if you no longer preview files there)"
        ),
      ])
  }

  @Test func outdatedAndMissingHelper() {
    let outdated = RemoteDoctor.report(
      records: [], cache: cache(hash: "old"), forward: { _ in .gone }, isRunning: { _ in false }
    ).lines
    #expect(outdated[1].text == "remote host build-host: Rex API 23, python3 3.12.3, helper outdated")
    #expect(outdated[2].text.contains("termdown-helper-old.py"))
    let missing = RemoteDoctor.report(
      records: [], cache: cache(hash: nil), forward: { _ in .gone }, isRunning: { _ in false }
    ).lines
    #expect(
      missing.map(\.text) == [
        "no leftover remote previews", "remote host build-host: Rex API 23, helper not installed",
      ])
  }

  @Test func thisMacsOwnServerIsNotListed() {
    var cache = RexServerCache()
    let own = RexServer(
      label: "", endpoint: "http://127.0.0.1:1", instanceID: "i0", hostID: nil, apiRevision: 23, isLocal: true)
    cache.remember(session: "session:sample-1", server: own, now: Date())
    #expect(
      RemoteDoctor.report(records: [], cache: cache, forward: { _ in .gone }, isRunning: { _ in false })
        .lines.count == 1)
  }
}
