import Foundation
import XCTest

@testable import TermDownCore

final class RemoteHelperRelayTests: XCTestCase {
  private let token = String(repeating: "ab", count: 32)
  private var home: URL!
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

  /// Starts `relay` on a file named `a b.md`, accepts its connection and returns its HELLO.
  private func startRelay(id: String = "p1") throws -> RelayHello {
    let file = home.appendingPathComponent("a b.md")
    try Data("# A\n".utf8).write(to: file)
    try writeToken(home: home, id: id, token: token)
    child = try spawnUnderPTY(
      arguments: ["relay", "--id", id, "--port", String(listener.port), "--file", file.path], home: home)
    connection = try XCTUnwrap(acceptConnection(listener.fd))
    let frames = try readFrames(fd: connection) { !$0.isEmpty }
    let hello = try XCTUnwrap(frames.first)
    XCTAssertEqual(hello.type, .hello)
    XCTAssertEqual(frames.count, 1, "the helper sent something before WELCOME")
    return try JSONDecoder().decode(RelayHello.self, from: hello.payload)
  }

  private func welcome() {
    sendFrame(connection, RelayFrame(.welcome, Data(#"{"protocol":1}"#.utf8)))
  }

  private func nextFrames(until condition: ([RelayFrame]) -> Bool) throws -> [RelayFrame] {
    try readFrames(fd: connection, reader: &reader, until: condition)
  }

  private func controls(_ frames: [RelayFrame]) -> [RelayControl] {
    frames.filter { $0.type == .control }.compactMap { try? RelayControl(json: $0.payload) }
  }

  private func exitStatus() throws -> Int32 {
    let process = try XCTUnwrap(child?.process)
    XCTAssertTrue(waitFor { !process.isRunning }, "the helper is still running")
    return process.terminationStatus
  }

  func testCheckPrintsVersion() throws {
    let out = try runHelper(["check"], home: home)
    XCTAssertTrue(out.stdout.hasPrefix("python 3."), out.stdout)
    XCTAssertEqual(out.status, 0)
  }

  func testRelayHandshakeCarriesTokenSizeAndBlockAndUnlinksToken() throws {
    let tokenPath = home.appendingPathComponent(".cache/termdown/run/p1.token").path
    let hello = try startRelay()
    XCTAssertEqual(hello.protocolVersion, 1)
    XCTAssertEqual(hello.role, "relay")
    XCTAssertEqual(hello.id, "p1")
    XCTAssertEqual(hello.token, token)
    XCTAssertEqual(hello.helper, RemoteHelper.hash)
    XCTAssertEqual(hello.rows, 24)
    XCTAssertEqual(hello.cols, 80)
    XCTAssertEqual(hello.term, "xterm-rex")
    XCTAssertEqual(hello.rexBlock, "block:sample-1")
    XCTAssertEqual(hello.home, home.path)
    XCTAssertEqual(hello.file?.path.hasSuffix("a b.md"), true)
    XCTAssertEqual(hello.file?.exists, true)
    XCTAssertEqual(hello.file?.size, 4)
    XCTAssertNotNil(hello.file?.mtimeNs)
    XCTAssertFalse(FileManager.default.fileExists(atPath: tokenPath))
  }

  func testTokenWithWrongModeIsRejectedAndUnlinked() throws {
    let path = try writeToken(home: home, id: "p1", token: token, mode: 0o644)
    let out = try runHelper(["relay", "--id", "p1", "--port", String(listener.port), "--file", "/a.md"], home: home)
    XCTAssertEqual(out.status, 2)
    XCTAssertTrue(out.stderr.contains("termdown: no valid token for this preview"), out.stderr)
    XCTAssertNil(acceptConnection(listener.fd, deadline: 0), "the helper connected without a valid token")
    XCTAssertFalse(FileManager.default.fileExists(atPath: path), "an exposed token was left behind")
  }

  func testSweepKeepsTheFileTheHelperRunsAs() throws {
    // A helper whose installed bytes differ from its hash name must not delete itself.
    let directory = home.appendingPathComponent(".cache/termdown")
    let renamed = directory.appendingPathComponent("termdown-helper-11111111.py")
    try Data(RemoteHelper.script.utf8).write(to: renamed)
    try FileManager.default.removeItem(at: directory.appendingPathComponent(RemoteHelper.fileName))
    let other = directory.appendingPathComponent("termdown-helper-00000000.py")
    try Data("old".utf8).write(to: other)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: helperPython)
    process.arguments = [renamed.path, "relay", "--id", "none", "--port", String(listener.port), "--file", "/a.md"]
    process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    XCTAssertEqual(process.terminationStatus, 2)
    XCTAssertTrue(FileManager.default.fileExists(atPath: renamed.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: other.path))
  }

  func testSweepRemovesStaleTokensAndOtherHelpers() throws {
    let stale = try writeToken(home: home, id: "old", token: token)
    try FileManager.default.setAttributes(
      [.modificationDate: Date().addingTimeInterval(-120)], ofItemAtPath: stale)
    let fresh = try writeToken(home: home, id: "other", token: token)
    let oldHelper = home.appendingPathComponent(".cache/termdown/termdown-helper-00000000.py")
    try Data("old".utf8).write(to: oldHelper)
    _ = try startRelay()
    XCTAssertFalse(FileManager.default.fileExists(atPath: stale))
    XCTAssertTrue(FileManager.default.fileExists(atPath: fresh))
    XCTAssertFalse(FileManager.default.fileExists(atPath: oldHelper.path))
    let current = home.appendingPathComponent(".cache/termdown/\(RemoteHelper.fileName)")
    XCTAssertTrue(FileManager.default.fileExists(atPath: current.path))
  }

  func testBytesFlowBothWaysAfterWelcome() throws {
    _ = try startRelay()
    welcome()
    let master = try XCTUnwrap(child?.master)
    writeAll(master, Data("x".utf8))
    let input = try nextFrames { $0.contains { $0.type == .input } }
    XCTAssertEqual(input.first { $0.type == .input }?.payload, Data("x".utf8))
    sendFrame(connection, RelayFrame(.output, Data("hello".utf8)))
    XCTAssertTrue(readPTY(master, until: "hello").contains("hello"))
  }

  func testResizeIsReported() throws {
    _ = try startRelay()
    welcome()
    let child = try XCTUnwrap(child)
    var size = winsize(ws_row: 30, ws_col: 100, ws_xpixel: 0, ws_ypixel: 0)
    XCTAssertEqual(ioctl(child.master, TIOCSWINSZ, &size), 0)
    // The pty is not the helper's controlling terminal, so setting its size sends no signal by itself.
    kill(child.process.processIdentifier, SIGWINCH)
    let frames = try nextFrames { self.controls($0).contains { if case .resize = $0 { true } else { false } } }
    XCTAssertTrue(controls(frames).contains(.resize(rows: 30, cols: 100, xpx: 0, ypx: 0)), "\(controls(frames))")
  }

  func testRefuseEndsWithMessage() throws {
    _ = try startRelay()
    sendFrame(connection, RelayFrame(.refuse, Data(#"{"code":"token"}"#.utf8)))
    close(connection)
    connection = -1
    let master = try XCTUnwrap(child?.master)
    XCTAssertTrue(readPTY(master, until: "refused").contains("termdown: this Mac refused the connection"))
    XCTAssertEqual(try exitStatus(), 4)
    closeChild(try XCTUnwrap(child))
    child = nil

    let message =
      "the helper on build-host speaks protocol 2; this termdown speaks 1. Run termdown setup and try again."
    _ = try startRelay(id: "p2")
    let payload = try JSONSerialization.data(withJSONObject: ["code": "protocol", "message": message])
    sendFrame(connection, RelayFrame(.refuse, payload))
    let second = try XCTUnwrap(child?.master)
    XCTAssertTrue(readPTY(second, until: "try again.").contains("termdown: " + message))
    XCTAssertEqual(try exitStatus(), 4)
  }

  func testByeEndsCleanly() throws {
    _ = try startRelay()
    welcome()
    sendControl(connection, .bye(reason: "quit", message: nil))
    XCTAssertEqual(try exitStatus(), 0)
  }

  func testByeWithMessageWaitsForAKey() throws {
    _ = try startRelay()
    welcome()
    sendControl(connection, .bye(reason: "error", message: "termdown: the file was removed"))
    let child = try XCTUnwrap(child)
    XCTAssertTrue(readPTY(child.master, until: "removed").contains("termdown: the file was removed"))
    XCTAssertTrue(child.process.isRunning)
    writeAll(child.master, Data("q".utf8))
    XCTAssertEqual(try exitStatus(), 0)
  }

  func testLostConnectionSaysSoAndWaitsForAKey() throws {
    _ = try startRelay()
    welcome()
    close(connection)
    connection = -1
    let child = try XCTUnwrap(child)
    let text = readPTY(child.master, until: "Press any key.")
    let line = "termdown: lost the connection to this Mac. Press any key."
    XCTAssertLessThanOrEqual(line.count, 60, "fits a relay pane, which is usually narrower than 80 columns")
    // The viewer's alternate screen and colours are left first, so the line starts at column 0 on the shell's screen.
    XCTAssertTrue(text.contains("\u{1B}[0m\u{1B}[?1049l\u{1B}[?25h\r\n" + line), text)
    XCTAssertTrue(child.process.isRunning)
    writeAll(child.master, Data("q".utf8))
    XCTAssertEqual(try exitStatus(), 1)
  }

  func testFrameTheMacMustNotSendAfterWelcomeEndsAsLost() throws {
    for type in [RelayFrameType.hello, .welcome, .refuse, .input] {
      _ = try startRelay(id: "t\(type.rawValue)")
      welcome()
      sendFrame(connection, RelayFrame(type, Data("{}".utf8)))
      let child = try XCTUnwrap(child)
      XCTAssertTrue(readPTY(child.master, until: "Press any key.").contains("lost the connection"), "\(type)")
      writeAll(child.master, Data("q".utf8))
      XCTAssertEqual(try exitStatus(), 1, "\(type)")
      closeChild(child)
      self.child = nil
      close(connection)
      connection = -1
    }
  }

  func testPingIsAnswered() throws {
    _ = try startRelay()
    welcome()
    sendControl(connection, .ping(seq: 7))
    let frames = try nextFrames { self.controls($0).contains(.pong(seq: 7)) }
    XCTAssertTrue(controls(frames).contains(.pong(seq: 7)))
  }

  func testFramesSplitAcrossWritesAreRead() throws {
    _ = try startRelay()
    for byte in RelayFrame(.welcome, Data(#"{"protocol":1}"#.utf8)).encoded {
      writeAll(connection, Data([byte]))
      usleep(20_000)
    }
    let output = RelayFrame(.output, Data("split-payload".utf8)).encoded
    writeAll(connection, output.prefix(3))
    usleep(20_000)
    writeAll(connection, output.dropFirst(3))
    let child = try XCTUnwrap(child)
    var text = readPTY(child.master, until: "split-payload")
    // A ping round trip shows the helper has handled everything sent before it.
    sendControl(connection, .ping(seq: 1))
    _ = try nextFrames { self.controls($0).contains(.pong(seq: 1)) }
    text += readPTY(child.master, until: "", deadline: 0)
    XCTAssertEqual(text.components(separatedBy: "split-payload").count - 1, 1, text)
    XCTAssertTrue(child.process.isRunning)
  }

  func testProbeAnswersWithAnEmptyResultThenBye() throws {
    try writeToken(home: home, id: "q1", token: token)
    child = try spawnUnderPTY(arguments: ["probe", "--id", "q1", "--port", String(listener.port)], home: home)
    connection = try XCTUnwrap(acceptConnection(listener.fd))
    let hello = try XCTUnwrap(try readFrames(fd: connection) { !$0.isEmpty }.first)
    XCTAssertEqual(try JSONDecoder().decode(RelayHello.self, from: hello.payload).role, "probe")
    welcome()
    let request = RemoteProbeRequest(
      pids: [], directories: [], home: home.path, tokens: [], claudeDir: nil, searchTime: 1, transcriptTail: 0)
    sendControl(connection, .probe(request))
    let frames = try nextFrames { self.controls($0).count >= 2 }
    let empty = RemoteProbeResult(
      sessionID: nil, sessionDirectory: nil, transcriptDirectory: nil, touched: [], directories: [], files: [:],
      search: [:])
    XCTAssertEqual(controls(frames), [.probeResult(empty), .bye(reason: "done", message: nil)])
    XCTAssertEqual(frames.first?.payload, RelayControl.probeResult(empty).json, "not as the Mac writes it")
    close(connection)
    connection = -1
    XCTAssertEqual(try exitStatus(), 0)
  }

  func testHashNamesTheFile() {
    XCTAssertEqual(RemoteHelper.hash.count, 8)
    XCTAssertTrue(RemoteHelper.hash.allSatisfy { "0123456789abcdef".contains($0) })
    XCTAssertEqual(RemoteHelper.fileName, "termdown-helper-\(RemoteHelper.hash).py")
  }

  func testScriptCompiles() throws {
    let helper = try writeHelper(home: home)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: helperPython)
    process.arguments = ["-m", "py_compile", helper.path]
    process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin", "PYTHONPYCACHEPREFIX": home.path + "/pyc"]
    try process.run()
    process.waitUntilExit()
    XCTAssertEqual(process.terminationStatus, 0)
  }

  func testScriptAvoidsSyntaxNewerThanPython36() throws {
    XCTAssertFalse(RemoteHelper.script.contains(":="))
    let positionalOnly = try Regex(#"^\s*def .*[(,]\s*/\s*[,)]"#)
    for line in RemoteHelper.script.split(separator: "\n") {
      XCTAssertNil(try positionalOnly.firstMatch(in: String(line)), String(line))
    }
  }
}
