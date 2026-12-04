import Foundation
import XCTest

@testable import TermDownCore

final class RemoteHelperProbeTests: XCTestCase {
  private let token = String(repeating: "cd", count: 32)
  private var home: URL!
  private var tmp: String { home.path }
  private var listener: (fd: Int32, port: Int) = (-1, 0)
  private var child: HelperChild?
  private var connection: Int32 = -1
  private var reader = RelayFrameReader(expectsHelloFirst: false)

  override func setUpWithError() throws {
    try requirePython()
    home = try makeHelperHome()
    try writeHelper(home: home)
    listener = try listen()
  }

  override func tearDown() {
    if let child { closeChild(child) }
    if connection >= 0 { close(connection) }
    if listener.fd >= 0 { close(listener.fd) }
    if let home { try? FileManager.default.removeItem(at: home) }
  }

  // MARK: Helpers

  private func write(_ path: String, _ text: String = "# T\n") throws {
    let url = URL(fileURLWithPath: path)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
  }

  private func realpath(_ path: String) -> String {
    guard let resolved = Darwin.realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
  }

  private func controls(_ frames: [RelayFrame]) -> [RelayControl] {
    frames.filter { $0.type == .control }.compactMap { try? RelayControl(json: $0.payload) }
  }

  /// Starts the helper in `role`, accepts its connection, reads its HELLO and sends WELCOME.
  private func connect(_ arguments: [String]) throws {
    try writeToken(home: home, id: arguments[2], token: token)
    child = try spawnUnderPTY(arguments: arguments + ["--port", String(listener.port)], home: home)
    connection = try XCTUnwrap(acceptConnection(listener.fd))
    XCTAssertEqual(try readFrames(fd: connection) { !$0.isEmpty }.first?.type, .hello)
    sendFrame(connection, RelayFrame(.welcome, Data(#"{"protocol":1}"#.utf8)))
  }

  private func exitStatus(deadline: TimeInterval = 5) throws -> Int32? {
    let process = try XCTUnwrap(child?.process)
    guard waitFor(deadline, { !process.isRunning }) else { return nil }
    return process.terminationStatus
  }

  /// Runs a probe and returns its result, checking it arrives as the Mac would write it and is followed by `bye`.
  private func runProbe(_ request: RemoteProbeRequest) throws -> RemoteProbeResult {
    try connect(["probe", "--id", "q1"])
    sendControl(connection, .probe(request))
    let frames = try readFrames(fd: connection, reader: &reader) { self.controls($0).count >= 2 }
    let messages = controls(frames)
    XCTAssertEqual(messages.count, 2, "\(messages)")
    XCTAssertEqual(messages.last, .bye(reason: "done", message: nil))
    guard case .probeResult(let result) = try XCTUnwrap(messages.first) else {
      XCTFail("no probe-result: \(messages)")
      throw POSIXError(.EPROTO)
    }
    XCTAssertEqual(frames.first?.payload, RelayControl.probeResult(result).json, "not as the Mac writes it")
    close(connection)
    connection = -1
    XCTAssertEqual(try exitStatus(), 0)
    return result
  }

  private func request(_ tokens: [String], claudeDir: String? = nil) -> RemoteProbeRequest {
    RemoteProbeRequest(
      pids: [4242], directories: [tmp + "/proj"], home: tmp, tokens: tokens, claudeDir: claudeDir ?? tmp + "/claude",
      searchTime: 1, transcriptTail: 12_000_000)
  }

  /// The fixture: a session record, a transcript that wrote plan.md and read notes.md, and the files themselves.
  private func makeFixture() throws {
    try write(tmp + "/claude/sessions/4242.json", #"{"sessionId":"abc","cwd":"\#(tmp)/proj"}"#)
    func toolUse(_ name: String, _ path: String) -> String {
      #"{"cwd":"\#(tmp)/proj","message":{"content":[{"type":"tool_use","name":"\#(name)","input":{"file_path":"\#(path)"}}]}}"#
    }
    let lines = [toolUse("Write", tmp + "/proj/docs/plan.md"), toolUse("Read", tmp + "/proj/notes.md")]
    try write(tmp + "/claude/projects/p/abc.jsonl", lines.joined(separator: "\n") + "\n")
    try write(tmp + "/proj/docs/plan.md")
    try write(tmp + "/proj/notes.md")
    try write(tmp + "/proj/deep/day-1/thread.md")
  }

  // MARK: Probe

  func testProbeMatchesPaneFilesOnTheTranscriptFixture() throws {
    try makeFixture()
    let tokens = ["docs/plan.md", "day-1/thread.md", "missing.md"]
    let result = try runProbe(request(tokens))
    XCTAssertEqual(result.sessionID, "abc")
    XCTAssertEqual(result.sessionDirectory, tmp + "/proj")
    XCTAssertEqual(result.transcriptDirectory, tmp + "/proj")
    XCTAssertEqual(
      result.touched,
      [.init(path: tmp + "/proj/docs/plan.md", wrote: true), .init(path: tmp + "/proj/notes.md", wrote: false)])
    XCTAssertEqual(result.directories, [tmp + "/proj"])
    XCTAssertEqual(result.files[tmp + "/proj/docs/plan.md"], realpath(tmp + "/proj/docs/plan.md"))
    XCTAssertEqual(result.files[tmp + "/proj/notes.md"], realpath(tmp + "/proj/notes.md"))
    XCTAssertNil(result.files[tmp + "/proj/missing.md"])
    XCTAssertEqual(result.search, ["day-1/thread.md": tmp + "/proj/deep/day-1/thread.md"])
    XCTAssertEqual(result.files[tmp + "/proj/deep/day-1/thread.md"], realpath(tmp + "/proj/deep/day-1/thread.md"))

    // The same inputs through Swift give the same facts and the same ranking.
    let claude = URL(fileURLWithPath: tmp + "/claude")
    let session = try XCTUnwrap(PaneFiles.session(pids: [4242], claudeDirectory: claude))
    XCTAssertEqual(session.id, result.sessionID)
    XCTAssertEqual(session.directory, result.sessionDirectory)
    let transcript = PaneFiles.transcript(sessionID: session.id, claudeDirectory: claude)
    XCTAssertEqual(transcript.directory, result.transcriptDirectory)
    XCTAssertEqual(transcript.touched.map { RemoteProbeResult.Touched(path: $0.path, wrote: $0.wrote) }, result.touched)
    let text = tokens.joined(separator: "\n")
    let local = PaneFiles.rank(text: text, directories: [tmp + "/proj"], touched: transcript.touched, home: tmp)
    let remote = RemotePaneFacts.rank(text: text, result: result, home: tmp)
    XCTAssertEqual(remote.map { realpath($0.path) }, local.map { realpath($0.path) })
    XCTAssertEqual(remote.map(\.why), local.map(\.why))
    XCTAssertEqual(remote.count, 3)
  }

  /// A path that cannot be written as UTF-8 (a lone surrogate from the transcript's JSON, or an undecodable file name
  /// from `os.walk`) is left out; the rest of the answer still arrives.
  func testAPathThatIsNotUTF8IsLeftOut() throws {
    try write(tmp + "/claude/sessions/4242.json", #"{"sessionId":"abc","cwd":"\#(tmp)/proj"}"#)
    let bad = #"{"message":{"content":[{"type":"tool_use","name":"Write","input":{"file_path":"/x/\udce9/a.md"}}]}}"#
    let good =
      #"{"message":{"content":[{"type":"tool_use","name":"Write","input":{"file_path":"\#(tmp)/proj/b.md"}}]}}"#
    try write(tmp + "/claude/projects/p/abc.jsonl", bad + "\n" + good + "\n")
    try write(tmp + "/proj/b.md")
    let result = try runProbe(request(["b.md"]))
    XCTAssertEqual(result.touched, [.init(path: tmp + "/proj/b.md", wrote: true)])
    XCTAssertEqual(result.files[tmp + "/proj/b.md"], realpath(tmp + "/proj/b.md"))
  }

  func testTranscriptFolderComesFirstThenSessionFolder() throws {
    try write(tmp + "/claude/sessions/4242.json", #"{"sessionId":"abc","cwd":"\#(tmp)/start"}"#)
    try write(tmp + "/claude/projects/p/abc.jsonl", #"{"cwd":"\#(tmp)/now"}"# + "\n")
    var probe = request([])
    probe.directories = [tmp + "/other", tmp + "/now"]
    let result = try runProbe(probe)
    XCTAssertEqual(result.directories, [tmp + "/now", tmp + "/start", tmp + "/other"])
  }

  func testNoClaudeSessionStillChecksFiles() throws {
    try write(tmp + "/proj/docs/plan.md")
    try write(tmp + "/notes/a.md")
    let result = try runProbe(request(["docs/plan.md", "~/notes/a.md", tmp + "/notes/a.md"]))
    XCTAssertNil(result.sessionID)
    XCTAssertNil(result.transcriptDirectory)
    XCTAssertEqual(result.touched, [])
    XCTAssertEqual(result.directories, [tmp + "/proj"])
    XCTAssertEqual(
      result.files,
      [
        tmp + "/proj/docs/plan.md": realpath(tmp + "/proj/docs/plan.md"),
        tmp + "/notes/a.md": realpath(tmp + "/notes/a.md"),
      ])
  }

  func testSearchKeysAreNormalisedSuffixes() throws {
    try write(tmp + "/proj/x/deep/day-1/thread.md")
    try write(tmp + "/proj/node_modules/pkg/day-2/hidden.md")
    let tokens = ["./../deep/day-1/thread.md", "day-2/hidden.md", "README.md"]
    let result = try runProbe(request(tokens))
    XCTAssertEqual(result.search, ["deep/day-1/thread.md": tmp + "/proj/x/deep/day-1/thread.md"])
    XCTAssertEqual(result.files.keys.sorted(), [tmp + "/proj/x/deep/day-1/thread.md"])
    let ranked = RemotePaneFacts.rank(text: tokens.joined(separator: "\n"), result: result, home: tmp)
    XCTAssertEqual(ranked.map(\.path), [realpath(tmp + "/proj/x/deep/day-1/thread.md")])
  }

  func testProbeGivesUpOnASilentMac() throws {
    // The same helper with a one-second silence limit, installed under its usual name.
    let script = RemoteHelper.script.replacingOccurrences(of: "SILENCE_LIMIT = 30.0", with: "SILENCE_LIMIT = 1.0")
    XCTAssertNotEqual(script, RemoteHelper.script)
    try Data(script.utf8).write(to: home.appendingPathComponent(".cache/termdown/\(RemoteHelper.fileName)"))
    try connect(["probe", "--id", "q1"])
    XCTAssertEqual(try exitStatus(), 1, "the probe still waits on a Mac that went quiet")
  }

  // MARK: Watcher

  func testWatcherReportsChangeGoneAndBack() throws {
    let file = tmp + "/a b.md"
    let missing = tmp + "/img/missing.png"
    try write(file, "# A\n")
    try connect(["relay", "--id", "w1", "--file", file])
    func next(_ match: @escaping (RelayControl) -> Bool) throws -> RelayControl? {
      let frames = try readFrames(fd: connection, reader: &reader) { self.controls($0).contains(where: match) }
      return controls(frames).first(where: match)
    }
    func mtime(_ path: String) throws -> Int64 {
      var info = stat()
      XCTAssertEqual(stat(path, &info), 0)
      return Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
    }
    func isChanged(_ control: RelayControl) -> Bool { if case .changed = control { true } else { false } }

    sendControl(connection, .watch(paths: [file, missing]))
    let first = try readFrames(fd: connection, reader: &reader) { self.controls($0).count >= 2 }
    XCTAssertEqual(
      controls(first), [.changed(path: file, size: 4, mtimeNs: try mtime(file)), .gone(path: missing)])

    let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: file))
    try handle.seekToEnd()
    try handle.write(contentsOf: Data("more\n".utf8))
    try handle.close()
    XCTAssertEqual(try next(isChanged), .changed(path: file, size: 9, mtimeNs: try mtime(file)))

    try FileManager.default.removeItem(atPath: file)
    XCTAssertEqual(try next { $0 == .gone(path: file) }, .gone(path: file))

    try write(file, "# Back\n")
    XCTAssertEqual(try next(isChanged), .changed(path: file, size: 7, mtimeNs: try mtime(file)))

    // When the list is replaced, a path already watched is not reported again; a new one is, at once.
    let image = tmp + "/img/a.png"
    try write(image, "png")
    sendControl(connection, .watch(paths: [file, image]))
    sendControl(connection, .ping(seq: 3))
    let after = try readFrames(fd: connection, reader: &reader) { self.controls($0).contains(.pong(seq: 3)) }
    XCTAssertEqual(controls(after), [.changed(path: image, size: 3, mtimeNs: try mtime(image)), .pong(seq: 3)])
  }
}
