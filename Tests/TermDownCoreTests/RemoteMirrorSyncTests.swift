import Foundation
import Testing

@testable import TermDownCore

private let server = RexServer(
  label: "build-host", endpoint: "https://build-host.example.net", instanceID: "i-1", hostID: nil, apiRevision: 23,
  isLocal: false)

/// A `rex` that answers `cp` from a table of remote files: every source must exist or nothing is copied, as the real
/// `rex cp` behaves.
private final class FakeCopier: ProcessRunning, @unchecked Sendable {
  var files: [String: String] = [:]
  var copies: [[String]] = []
  /// When set, every copy fails with this text.
  var failure: String?

  func run(_ executable: String, _ arguments: [String], timeout: TimeInterval?) throws -> (
    status: Int32, stdout: Data, stderr: Data
  ) {
    let rest = arguments.first == "-S" ? Array(arguments.dropFirst(2)) : arguments
    guard rest.first == "cp", let destination = rest.last else { return (1, Data(), Data("unexpected".utf8)) }
    let sources = rest.dropFirst().dropLast().map { String($0.dropFirst()) }
    copies.append(sources)
    if let failure { return (1, Data(), Data(failure.utf8)) }
    if let missing = sources.first(where: { files[$0] == nil }) {
      return (1, Data(), Data("Error: not found: stat \(missing): no such file or directory".utf8))
    }
    for source in sources {
      let target = URL(fileURLWithPath: destination).appendingPathComponent((source as NSString).lastPathComponent)
      try Data(files[source]!.utf8).write(to: target)
    }
    return (0, Data(), Data())
  }
}

@Suite struct RemoteMirrorSyncTests {
  private let document = "/home/sample/proj/docs/plan.md"

  private func makeSync(_ markdown: String) -> (RemoteMirrorSync, FakeCopier, RemoteMirror) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("termdown-sync-\(UUID().uuidString)")
    let mirror = RemoteMirror(root: root, id: "t1")
    let rex = FakeCopier()
    rex.files[document] = markdown
    let sync = RemoteMirrorSync(rex: "/usr/bin/rex", server: server, mirror: mirror, document: document, runner: rex)
    return (sync, rex, mirror)
  }

  private func begin(_ sync: RemoteMirrorSync, size: Int64 = 10, mtime: Int64 = 1) {
    #expect(sync.pullDocument() == nil)
    sync.begin(stamp: RemoteFileState(path: document, exists: true, size: size, mtimeNs: mtime))
  }

  @Test func aDuplicateImageIsWatchedAndPulledOnce() throws {
    let (sync, rex, mirror) = makeSync("![a](img/a.png)\n\n![again](img/a.png)\n")
    defer { mirror.remove() }
    begin(sync)
    let image = "/home/sample/proj/docs/img/a.png"
    rex.files[image] = "png"
    #expect(sync.watchPaths == [document, image])
    #expect(sync.handle(.changed(path: image, size: 3, mtimeNs: 5)) == [.schedulePull])
    #expect(sync.handle(.changed(path: image, size: 3, mtimeNs: 5)) == [])
    sync.pullPending()
    #expect(sync.handle(.changed(path: image, size: 3, mtimeNs: 5)) == [])
    sync.pullPending()
    #expect(rex.copies == [[document], [image]])
    #expect(FileManager.default.fileExists(atPath: mirror.localPath(forRemote: image).path))
  }

  @Test func aMissingImageFallsBackToOneCopyEachAndIsSkipped() {
    let (sync, rex, mirror) = makeSync("![a](img/a.png) ![b](img/b.png) ![up](../shared/c.png)\n")
    defer { mirror.remove() }
    begin(sync)
    let a = "/home/sample/proj/docs/img/a.png"
    let b = "/home/sample/proj/docs/img/b.png"
    let c = "/home/sample/proj/shared/c.png"
    rex.files[a] = "a"
    rex.files[c] = "c"
    for path in [a, b, c] { _ = sync.handle(.changed(path: path, size: 1, mtimeNs: 1)) }
    sync.pullPending()
    #expect(rex.copies == [[document], [a, b], [a], [b], [c]])
    #expect(FileManager.default.fileExists(atPath: mirror.localPath(forRemote: a).path))
    #expect(!FileManager.default.fileExists(atPath: mirror.localPath(forRemote: b).path))
    #expect(FileManager.default.fileExists(atPath: mirror.localPath(forRemote: c).path))
  }

  @Test func anImageOverTheSizeLimitIsNotPulled() {
    let (sync, rex, mirror) = makeSync("![a](a.png)\n")
    defer { mirror.remove() }
    begin(sync)
    let image = "/home/sample/proj/docs/a.png"
    rex.files[image] = "big"
    #expect(sync.handle(.changed(path: image, size: RemoteMirror.maxImageBytes + 1, mtimeNs: 1)) == [])
    #expect(sync.handle(.changed(path: image, size: RemoteMirror.maxImageBytes, mtimeNs: 1)) == [.schedulePull])
  }

  @Test func onlyTheFirstHundredImagesAreWatched() {
    let markdown = (0..<101).map { "![i](img/\($0).png)" }.joined(separator: "\n")
    let (sync, _, mirror) = makeSync(markdown)
    defer { mirror.remove() }
    begin(sync)
    #expect(sync.watchPaths.count == 101)
    #expect(sync.watchPaths.last == "/home/sample/proj/docs/img/99.png")
    let extra = "/home/sample/proj/docs/img/100.png"
    #expect(sync.handle(.changed(path: extra, size: 1, mtimeNs: 1)) == [])
  }

  @Test func anUnchangedDocumentIsNotPulledAgain() {
    let (sync, rex, mirror) = makeSync("# Plan\n")
    defer { mirror.remove() }
    begin(sync, size: 7, mtime: 9)
    #expect(sync.handle(.changed(path: document, size: 7, mtimeNs: 9)) == [])
    #expect(rex.copies.count == 1)
    rex.files[document] = "# Plan\n\n![a](a.png)\n"
    #expect(
      sync.handle(.changed(path: document, size: 20, mtimeNs: 10))
        == [.watch([document, "/home/sample/proj/docs/a.png"])])
    #expect(rex.copies.count == 2)
  }

  @Test func aDeletedDocumentShowsANoticeUntilItComesBack() {
    let (sync, rex, mirror) = makeSync("# Plan\n")
    defer { mirror.remove() }
    begin(sync, size: 7, mtime: 9)
    #expect(
      sync.handle(.gone(path: document)) == [.notice("plan.md was deleted on build-host; showing the last copy")])
    #expect(sync.handle(.changed(path: document, size: 7, mtimeNs: 9)) == [.clearNotice, .watch([document])])
    #expect(rex.copies.count == 2)
  }

  @Test func aFailedPullOfTheDocumentKeepsTheLastCopy() {
    let (sync, rex, mirror) = makeSync("# Plan\n")
    defer { mirror.remove() }
    begin(sync)
    rex.files[document] = nil
    #expect(
      sync.handle(.changed(path: document, size: 1, mtimeNs: 2)) == [
        .notice(
          "Could not update from build-host: Error: not found: stat \(document): no such file or directory;"
            + " showing the last copy")
      ])
  }

  /// Rex's message can run to several lines or be long: the notice is still one line the viewer accepts, and still
  /// ends by saying the last copy is shown.
  @Test func aLongOrMultilineFailureStillMakesANotice() throws {
    let (sync, rex, mirror) = makeSync("# Plan\n")
    defer { mirror.remove() }
    begin(sync)
    rex.failure = "Error: copy failed\n  caused by:\tconnection reset\n" + String(repeating: "é", count: 700)
    let effects = sync.handle(.changed(path: document, size: 1, mtimeNs: 2))
    guard case .notice(let text) = try #require(effects.first) else {
      Issue.record("no notice: \(effects)")
      return
    }
    #expect(text.hasPrefix("Could not update from build-host: Error: copy failed caused by: connection reset éé"))
    #expect(text.hasSuffix("…; showing the last copy"))
    #expect(parseViewerMessage("notice " + text, fileExists: { _ in false }) == .notice(text))
    #expect(("notice " + text).utf8.count < maxOpenMessageBytes)
  }

  @Test func noticeTextIsOneShortLine() {
    #expect(ViewerMessage.noticeText("a\n\n b\t\u{0}c  ") == "a b c")
    #expect(ViewerMessage.noticeText(String(repeating: "x", count: 600)).count == ViewerMessage.maxNoticeCharacters)
    #expect(ViewerMessage.noticeText("abcdef", limit: 4) == "abc…")
  }
}

/// A `rex` for the relay pane's watch, answering from the committed fixtures.
private final class FakePaneRex: ProcessRunning, @unchecked Sendable {
  var resolve: Data
  var process = Data(#"{"foreground":{"pid":7}}"#.utf8)
  var screen = ""
  var calls: [[String]] = []

  init(resolve: Data) { self.resolve = resolve }

  func run(_ executable: String, _ arguments: [String], timeout: TimeInterval?) throws -> (
    status: Int32, stdout: Data, stderr: Data
  ) {
    calls.append(arguments)
    let rest = arguments.first == "-S" ? Array(arguments.dropFirst(2)) : arguments
    switch rest.first {
    case "api": return (0, resolve, Data())
    case "block": return (0, process, Data())
    case "capture": return (0, Data(screen.utf8), Data())
    default: return (1, Data(), Data())
    }
  }
}

@Suite struct RelayPaneTests {
  private func fixture(_ name: String) throws -> Data {
    try Data(contentsOf: #require(Bundle.module.url(forResource: "Fixtures/remote/\(name)", withExtension: nil)))
  }

  private func pane(_ rex: FakePaneRex) -> RelayPane {
    RelayPane(rex: "/usr/bin/rex", server: server, session: "session:sample-1", block: "block:r", runner: rex)
  }

  @Test func aClosedPaneEndsTheWaitWithNoLine() throws {
    let rex = FakePaneRex(resolve: try fixture("target-resolve-missing.json"))
    let end = pane(rex).waitForEnd(interval: 0, isDone: { false })
    #expect(end == .ended(lastLine: nil))
    #expect(rex.calls.first?.prefix(5) == ["-S", "build-host", "api", "call", "target.resolve"])
  }

  @Test func anExitedHelperEndsTheWaitWithItsLastLine() throws {
    let rex = FakePaneRex(resolve: try fixture("target-resolve-found.json"))
    rex.process = Data(#"{"last_exit":{"exit_code":127,"error":"exit status 127"}}"#.utf8)
    rex.screen = "termdown: python3 was not found on this host\n\n"
    let end = pane(rex).waitForEnd(interval: 0, isDone: { false })
    #expect(end == .ended(lastLine: "termdown: python3 was not found on this host"))
  }

  @Test func aRunningHelperWaitsUntilDone() throws {
    let rex = FakePaneRex(resolve: try fixture("target-resolve-found.json"))
    var polls = 0
    let end = pane(rex).waitForEnd(
      interval: 0,
      isDone: {
        polls += 1
        return polls > 3
      })
    #expect(end == .done)
    #expect(rex.calls.count >= 2)
  }
}
