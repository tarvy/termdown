import Foundation
import XCTest

@testable import TermDownCore

/// The test plays the helper on `helper`, the other end of the pump's connection, and the viewer on `slave`, the pty's
/// slave side.
private final class PumpFixture: @unchecked Sendable {
  let pump: RelayPump
  let helper: Int32
  let socket: Int32
  let master: Int32
  var slave: Int32
  var reader = RelayFrameReader(expectsHelloFirst: false)
  private let finished = DispatchSemaphore(value: 0)
  private let lock = NSLock()
  private var result: RelayPump.End?
  private var controls: [RelayControl] = []

  init(configure: (RelayPump) -> Void = { _ in }) throws {
    var pair: [Int32] = [-1, -1]
    guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw POSIXError(.EIO) }
    socket = pair[0]
    helper = pair[1]
    var master: Int32 = -1
    var slave: Int32 = -1
    var size = winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0)
    guard openpty(&master, &slave, nil, nil, &size) == 0 else { throw POSIXError(.EIO) }
    var attributes = termios()
    tcgetattr(slave, &attributes)
    cfmakeraw(&attributes)
    tcsetattr(slave, TCSANOW, &attributes)
    self.master = master
    self.slave = slave
    pump = RelayPump(socket: socket, pty: master)
    pump.onControl = { [weak self] control in self?.record(control) }
    configure(pump)
  }

  func start() {
    let pump = self.pump
    Thread.detachNewThread { [self] in
      let end = pump.run()
      lock.withLock { result = end }
      finished.signal()
    }
  }

  /// What `run` returned, waiting up to `deadline` seconds for it.
  func end(deadline: TimeInterval = 5) -> RelayPump.End? {
    guard finished.wait(timeout: .now() + deadline) == .success else { return nil }
    finished.signal()
    return lock.withLock { result }
  }

  var received: [RelayControl] { lock.withLock { controls } }

  private func record(_ control: RelayControl) {
    lock.withLock { controls.append(control) }
  }

  func sendFromHelper(_ bytes: Data) {
    bytes.withUnsafeBytes { _ = write(helper, $0.baseAddress, $0.count) }
  }

  func sendFromHelper(_ control: RelayControl) {
    sendFromHelper(RelayFrame(.control, control.json).encoded)
  }

  /// Reads from the slave until `count` bytes arrived or the deadline passes.
  func readViewer(count: Int, deadline: TimeInterval = 5) -> Data {
    var out = Data()
    let end = Date().addingTimeInterval(deadline)
    var buffer = [UInt8](repeating: 0, count: 4096)
    while out.count < count {
      let left = end.timeIntervalSinceNow
      guard left > 0, waitReadable(slave, deadline: left) else { break }
      let n = read(slave, &buffer, buffer.count)
      if n <= 0 { break }
      out.append(contentsOf: buffer[0..<n])
    }
    return out
  }

  func controlsFromPump(
    deadline: TimeInterval = 5, until condition: @escaping ([RelayControl]) -> Bool
  ) throws -> [RelayControl] {
    let frames = try readFrames(fd: helper, reader: &reader, deadline: deadline) { frames in
      condition(frames.filter { $0.type == .control }.compactMap { try? RelayControl(json: $0.payload) })
    }
    return frames.filter { $0.type == .control }.compactMap { try? RelayControl(json: $0.payload) }
  }

  func closeViewer() {
    close(slave)
    slave = -1
  }

  deinit {
    pump.stop(bye: "test", message: nil)
    _ = end(deadline: 2)
    close(helper)
    close(socket)
    close(master)
    if slave >= 0 { close(slave) }
  }
}

final class RelayPumpTests: XCTestCase {
  func testInputReachesThePtyAndOutputReachesTheSocket() throws {
    let fixture = try PumpFixture()
    fixture.start()
    fixture.sendFromHelper(RelayFrame(.input, Data("k".utf8)).encoded)
    XCTAssertEqual(String(decoding: fixture.readViewer(count: 1), as: UTF8.self), "k")

    _ = "out".withCString { write(fixture.slave, $0, 3) }
    let frames = try readFrames(fd: fixture.helper, reader: &fixture.reader) { frames in
      frames.filter { $0.type == .output }.reduce(0) { $0 + $1.payload.count } >= 3
    }
    let output = frames.filter { $0.type == .output }.reduce(Data()) { $0 + $1.payload }
    XCTAssertEqual(String(decoding: output, as: UTF8.self), "out")
  }

  func testSplitAndJoinedFramesArriveIntact() throws {
    let fixture = try PumpFixture()
    fixture.start()
    let a = RelayFrame(.input, Data("a".utf8)).encoded
    fixture.sendFromHelper(a.prefix(3))
    usleep(50_000)
    fixture.sendFromHelper(a.dropFirst(3))
    fixture.sendFromHelper(RelayFrame(.input, Data("b".utf8)).encoded + RelayFrame(.input, Data("c".utf8)).encoded)
    XCTAssertEqual(String(decoding: fixture.readViewer(count: 3), as: UTF8.self), "abc")
  }

  func testResizeAndChangedGoToOnControl() throws {
    let fixture = try PumpFixture()
    fixture.start()
    let resize = RelayControl.resize(rows: 30, cols: 100, xpx: 800, ypx: 600)
    let changed = RelayControl.changed(path: "/home/sample/notes.md", size: 12, mtimeNs: 34)
    fixture.sendFromHelper(resize)
    fixture.sendFromHelper(changed)
    XCTAssertTrue(waitFor { fixture.received.count >= 2 })
    XCTAssertEqual(fixture.received, [resize, changed])
  }

  func testPingIsAnswered() throws {
    let fixture = try PumpFixture()
    fixture.start()
    fixture.sendFromHelper(.ping(seq: 7))
    let controls = try fixture.controlsFromPump { $0.contains(.pong(seq: 7)) }
    XCTAssertTrue(controls.contains(.pong(seq: 7)), "\(controls)")
    usleep(100_000)
    XCTAssertEqual(fixture.received, [])
  }

  func testPingsOnItsInterval() throws {
    let fixture = try PumpFixture { $0.pingInterval = 0.1 }
    fixture.start()
    let controls = try fixture.controlsFromPump { $0.count >= 2 }
    XCTAssertEqual(Array(controls.prefix(2)), [.ping(seq: 1), .ping(seq: 2)])
  }

  func testEndsWhenTheViewerExits() throws {
    let fixture = try PumpFixture()
    fixture.start()
    fixture.closeViewer()
    XCTAssertEqual(fixture.end(), .ptyClosed)
  }

  func testEndsWhenTheConnectionCloses() throws {
    let fixture = try PumpFixture()
    fixture.start()
    shutdown(fixture.helper, SHUT_RDWR)
    XCTAssertEqual(fixture.end(), .connectionClosed)
  }

  func testEndsOnByeAndOnSilence() throws {
    let bye = try PumpFixture()
    bye.start()
    bye.sendFromHelper(.bye(reason: "quit", message: nil))
    XCTAssertEqual(bye.end(), .bye(reason: "quit"))

    let silent = try PumpFixture { $0.silenceLimit = 0.3 }
    let started = Date()
    silent.start()
    XCTAssertEqual(silent.end(), .silence)
    XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.3)
  }

  func testABadFrameEndsWithAProtocolError() throws {
    let fixture = try PumpFixture()
    fixture.start()
    fixture.sendFromHelper(Data([0x7f, 0, 0, 0, 0]))
    guard case .protocolError = fixture.end() else { return XCTFail("expected a protocol error") }
  }

  func testStopSendsBye() throws {
    let fixture = try PumpFixture()
    fixture.start()
    fixture.pump.stop(bye: "error", message: "m")
    let controls = try fixture.controlsFromPump { $0.contains(.bye(reason: "error", message: "m")) }
    XCTAssertTrue(controls.contains(.bye(reason: "error", message: "m")), "\(controls)")
    XCTAssertEqual(fixture.end(), .stopped)
  }

  func testStopAfterRunEndedStillSendsByeOnce() throws {
    let fixture = try PumpFixture()
    fixture.start()
    fixture.closeViewer()
    XCTAssertEqual(fixture.end(), .ptyClosed)
    fixture.pump.stop(bye: "viewer", message: nil)
    fixture.pump.stop(bye: "again", message: nil)
    let controls = try fixture.controlsFromPump(deadline: 0.5, until: { _ in false })
    let byes = controls.filter { if case .bye = $0 { true } else { false } }
    XCTAssertEqual(byes, [.bye(reason: "viewer", message: nil)])
  }

  func testSendIsCarriedAsAControlFrame() throws {
    let fixture = try PumpFixture()
    fixture.start()
    fixture.pump.send(.watch(paths: ["/home/sample/a b.md"]))
    let controls = try fixture.controlsFromPump { $0.contains(.watch(paths: ["/home/sample/a b.md"])) }
    XCTAssertTrue(controls.contains(.watch(paths: ["/home/sample/a b.md"])))
  }

  /// `stop` from another thread while `run` is still flushing its last output must not interleave the two writes.
  func testStopDuringTheFinalFlushKeepsFramesIntact() throws {
    let fixture = try PumpFixture()
    fixture.start()
    let total = 200_000
    let slave = fixture.slave
    fixture.slave = -1
    let written = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
      let bytes = [UInt8](repeating: UInt8(ascii: "x"), count: total)
      var offset = 0
      while offset < total {
        let n = bytes[offset...].withUnsafeBytes { write(slave, $0.baseAddress, $0.count) }
        if n <= 0 { break }
        offset += n
      }
      close(slave)
      written.signal()
    }
    // The helper does not read yet, so `run` sees the viewer go and is still flushing output when `stop` comes.
    XCTAssertEqual(written.wait(timeout: .now() + 5), .success)
    usleep(200_000)
    // `stop` waits for that flush, so it runs on its own thread while the helper reads.
    let pump = fixture.pump
    Thread.detachNewThread { pump.stop(bye: "viewer", message: nil) }
    usleep(200_000)

    var output = 0
    var controls: [RelayControl] = []
    var buffer = [UInt8](repeating: 0, count: 65_536)
    let end = Date().addingTimeInterval(5)
    while controls.isEmpty, end.timeIntervalSinceNow > 0,
      waitReadable(fixture.helper, deadline: end.timeIntervalSinceNow)
    {
      let n = read(fixture.helper, &buffer, buffer.count)
      if n <= 0 { break }
      for frame in try fixture.reader.feed(Data(buffer[0..<n])) {
        switch frame.type {
        case .output: output += frame.payload.count
        case .control: controls.append(try RelayControl(json: frame.payload))
        default: XCTFail("unexpected frame \(frame.type)")
        }
      }
    }
    XCTAssertEqual(output, total)
    XCTAssertEqual(controls, [.bye(reason: "viewer", message: nil)])
    XCTAssertEqual(fixture.end(), .ptyClosed)
  }

  func testAnInvalidDescriptorEndsTheRun() throws {
    var pair: [Int32] = [-1, -1]
    XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
    defer { for fd in pair { close(fd) } }
    var fds: [Int32] = [-1, -1]
    XCTAssertEqual(pipe(&fds), 0)
    // A high descriptor number, closed before the run: no file opened meanwhile by a concurrent test can reuse it.
    let high = fcntl(fds[0], F_DUPFD, 900)
    XCTAssertGreaterThanOrEqual(high, 900)
    let pump = RelayPump(socket: pair[0], pty: high)
    for fd in fds + [high] { close(fd) }
    let done = DispatchSemaphore(value: 0)
    let result = Box()
    Thread.detachNewThread {
      result.end = pump.run()
      done.signal()
    }
    guard done.wait(timeout: .now() + 2) == .success else {
      pump.stop(bye: "test", message: nil)
      _ = done.wait(timeout: .now() + 2)
      return XCTFail("run kept going on a closed descriptor")
    }
    XCTAssertEqual(result.end, .ptyClosed)
  }

  func testASecondConcurrentRunIsRefused() throws {
    let fixture = try PumpFixture()
    fixture.start()
    // The first run is in its loop once it answers a ping.
    fixture.sendFromHelper(.ping(seq: 1))
    _ = try fixture.controlsFromPump { $0.contains(.pong(seq: 1)) }
    guard case .protocolError = fixture.pump.run() else { return XCTFail("a second run was not refused") }
  }
}

private final class Box: @unchecked Sendable {
  var end: RelayPump.End?
}
