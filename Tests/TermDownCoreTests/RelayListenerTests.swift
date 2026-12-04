import Foundation
import XCTest

@testable import TermDownCore

final class RelayListenerTests: XCTestCase, @unchecked Sendable {
  private let token = String(repeating: "ab", count: 32)
  private var expectation: RelayExpectation { RelayExpectation(id: "p1", role: "relay", token: token) }
  private var clients: [Int32] = []
  private let clientsLock = NSLock()
  /// The connection the test opens with the right token, from another thread.
  private var right: Int32 = -1

  override func tearDown() {
    clientsLock.withLock {
      for fd in clients { close(fd) }
      clients = []
    }
  }

  /// A client socket connected to `127.0.0.1:port`, closed in `tearDown`.
  private func connect(_ port: Int) -> Int32 {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    var noSigPipe: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    address.sin_port = UInt16(port).bigEndian
    let connected = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    XCTAssertEqual(connected, 0, "could not connect to port \(port)")
    clientsLock.withLock { clients.append(fd) }
    return fd
  }

  private func hello(token: String, protocolVersion: Int = RelayProtocol.version) -> RelayFrame {
    let hello = RelayHello(
      protocolVersion: protocolVersion, role: "relay", id: "p1", token: token, helper: "1a2b3c4d", python: "3.12.3")
    return RelayFrame(.hello, (try? JSONEncoder().encode(hello)) ?? Data())
  }

  private func sendHello(_ fd: Int32, token: String, protocolVersion: Int = RelayProtocol.version) {
    sendFrame(fd, hello(token: token, protocolVersion: protocolVersion))
  }

  /// Connects after 0.3 s and sends a HELLO with the right token.
  private func connectRightLater(_ port: Int) {
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
      let fd = self.connect(port)
      self.sendHello(fd, token: self.token)
      self.clientsLock.withLock { self.right = fd }
    }
  }

  private func rightConnection() -> Int32 {
    clientsLock.withLock { right }
  }

  /// The first frame the listener sent on `fd`, or nil when it closed the connection without one.
  private func readFrame(_ fd: Int32) -> RelayFrame? {
    var reader = RelayFrameReader(expectsHelloFirst: false)
    return (try? readFrames(fd: fd, reader: &reader, deadline: 3) { !$0.isEmpty })?.first
  }

  /// True when the listener closed `fd` without sending anything.
  private func closedWithoutFrames(_ fd: Int32) -> Bool {
    guard waitReadable(fd, deadline: 3) else { return false }
    var byte: UInt8 = 0
    return read(fd, &byte, 1) == 0
  }

  func testBindsLoopbackOnly() throws {
    let listener = try RelayListener(host: "build-host")
    var address = sockaddr_in()
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let named = withUnsafeMutablePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener.listeningSocket, $0, &length) }
    }
    XCTAssertEqual(named, 0)
    XCTAssertEqual(address.sin_addr.s_addr, inet_addr("127.0.0.1"))
    XCTAssertEqual(Int(UInt16(bigEndian: address.sin_port)), listener.port)
    XCTAssertGreaterThan(listener.port, 0)
  }

  func testWrongThenSilentThenRightConnectionStillSucceeds() throws {
    let listener = try RelayListener(host: "build-host")
    let wrong = connect(listener.port)
    sendHello(wrong, token: "00")
    let silent = connect(listener.port)
    connectRightLater(listener.port)
    var lines: [String] = []
    let accepted = try listener.accept(expecting: expectation, deadline: 5, helloTimeout: 1) { lines.append($0) }
    defer { close(accepted.socket) }
    XCTAssertEqual(accepted.hello.token, token)
    let refusal = try XCTUnwrap(readFrame(wrong))
    XCTAssertEqual(refusal.type, .refuse)
    let body = try XCTUnwrap(JSONSerialization.jsonObject(with: refusal.payload) as? [String: String])
    XCTAssertEqual(body, ["code": "token", "message": "this Mac refused the connection"])
    let welcome = try XCTUnwrap(readFrame(rightConnection()))
    XCTAssertEqual(welcome.type, .welcome)
    XCTAssertEqual(String(decoding: welcome.payload, as: UTF8.self), #"{"protocol":1}"#)
    XCTAssertEqual(lines, ["refused a connection (token)"])
    XCTAssertTrue(closedWithoutFrames(silent), "the silent connection was left open")
  }

  func testDeadlineReportsWhatWasRefused() throws {
    let listener = try RelayListener(host: "build-host")
    let wrong = connect(listener.port)
    sendHello(wrong, token: "00")
    XCTAssertThrowsError(try listener.accept(expecting: expectation, deadline: 0.5, helloTimeout: 0.2)) {
      XCTAssertEqual($0 as? RelayListener.AcceptFailure, .deadline(refused: [.token]))
    }
  }

  func testSilentConnectionIsCountedLate() throws {
    let listener = try RelayListener(host: "build-host")
    let silent = connect(listener.port)
    XCTAssertThrowsError(try listener.accept(expecting: expectation, deadline: 0.6, helloTimeout: 0.2)) {
      XCTAssertEqual($0 as? RelayListener.AcceptFailure, .deadline(refused: [.late]))
    }
    XCTAssertTrue(closedWithoutFrames(silent))
  }

  func testCapEndsTheAttempt() throws {
    let listener = try RelayListener(host: "build-host")
    let refusals = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
      for _ in 0..<3 {
        let fd = self.connect(listener.port)
        self.sendHello(fd, token: "00")
        if self.readFrame(fd)?.type == .refuse { refusals.signal() } else { return }
      }
    }
    XCTAssertThrowsError(try listener.accept(expecting: expectation, deadline: 5, maxConnections: 2)) {
      XCTAssertEqual($0 as? RelayListener.AcceptFailure, .tooMany(refused: [.token, .token]))
    }
    XCTAssertEqual(refusals.wait(timeout: .now() + 3), .success)
    XCTAssertEqual(refusals.wait(timeout: .now() + 3), .success)
  }

  func testFrameBeforeWelcomeDropsTheConnection() throws {
    let listener = try RelayListener(host: "build-host")
    let eager = connect(listener.port)
    writeAll(eager, hello(token: token).encoded + RelayFrame(.input, Data("x".utf8)).encoded)
    connectRightLater(listener.port)
    var lines: [String] = []
    let accepted = try listener.accept(expecting: expectation, deadline: 5, helloTimeout: 1) { lines.append($0) }
    defer { close(accepted.socket) }
    XCTAssertEqual(readFrame(rightConnection())?.type, .welcome)
    XCTAssertTrue(closedWithoutFrames(eager), "the eager connection got a frame")
    XCTAssertEqual(lines, ["refused a connection (late)"])
  }

  func testProtocolMismatchIsRefusedWithTheMismatchMessage() throws {
    let listener = try RelayListener(host: "build-host")
    let old = connect(listener.port)
    sendHello(old, token: token, protocolVersion: 2)
    XCTAssertThrowsError(try listener.accept(expecting: expectation, deadline: 0.5)) {
      XCTAssertEqual($0 as? RelayListener.AcceptFailure, .deadline(refused: [.protocolVersion]))
    }
    XCTAssertEqual(listener.refusedProtocol, 2)
    let refusal = try XCTUnwrap(readFrame(old))
    XCTAssertEqual(refusal.type, .refuse)
    let body = try XCTUnwrap(JSONSerialization.jsonObject(with: refusal.payload) as? [String: String])
    let message =
      "the helper on build-host speaks protocol 2; this termdown speaks 1." + " Run termdown setup and try again."
    XCTAssertEqual(body, ["code": "protocol", "message": message])
  }

  func testSecondPassingConnectionIsClosed() throws {
    let listener = try RelayListener(host: "build-host")
    let first = connect(listener.port)
    let second = connect(listener.port)
    sendHello(first, token: token)
    sendHello(second, token: token)
    let accepted = try listener.accept(expecting: expectation, deadline: 5)
    defer { close(accepted.socket) }
    let frames = [readFrame(first), readFrame(second)]
    XCTAssertEqual(frames.compactMap { $0?.type }, [.welcome], "exactly one connection gets WELCOME")
    let other = frames[0] == nil ? first : second
    XCTAssertTrue(closedWithoutFrames(other), "the other passing connection was left open")
  }

  func testCancelUnblocks() throws {
    let listener = try RelayListener(host: "build-host")
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { listener.cancel() }
    let start = Date()
    XCTAssertThrowsError(try listener.accept(expecting: expectation, deadline: 5)) {
      XCTAssertEqual($0 as? RelayListener.AcceptFailure, .cancelled)
    }
    XCTAssertLessThan(Date().timeIntervalSince(start), 2)
  }
}
