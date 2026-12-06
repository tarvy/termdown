import Foundation

/// A TCP listener on this Mac's loopback that waits for one remote helper to connect and pass the handshake. Every
/// connection is read on its own, so a silent, wrong or eager one never delays the right one; nothing is sent to a
/// connection until its HELLO has been read and checked.
public final class RelayListener: @unchecked Sendable {
  public struct Accepted {
    public let socket: Int32
    public let hello: RelayHello
  }

  public enum AcceptFailure: Error, Equatable {
    case deadline(refused: [RelayRefusal])
    case tooMany(refused: [RelayRefusal])
    case cancelled
  }

  public let port: Int
  /// The `protocol` of the last HELLO refused with `.protocolVersion`. Set only by `accept`'s own thread; read it
  /// after `accept` returns or throws.
  public private(set) var refusedProtocol: Int?

  private let host: String
  private(set) var listeningSocket: Int32
  private let cancelPipe: (read: Int32, write: Int32)

  /// Binds `127.0.0.1` on a port the system picks. `host` names the remote in the protocol mismatch message.
  public init(host: String) throws {
    self.host = host
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw POSIXError.current }
    Self.prepare(fd)
    var reuse: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    address.sin_port = 0
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let bound = withUnsafeMutablePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
        Darwin.bind(fd, pointer, length) == 0 && Darwin.listen(fd, Int32(RelayProtocol.maxConnections)) == 0
          && getsockname(fd, pointer, &length) == 0
      }
    }
    guard bound else {
      let error = POSIXError.current
      close(fd)
      throw error
    }
    guard let pipe = Self.makePipe() else {
      let error = POSIXError.current
      close(fd)
      throw error
    }
    listeningSocket = fd
    port = Int(UInt16(bigEndian: address.sin_port))
    cancelPipe = pipe
  }

  deinit {
    if listeningSocket >= 0 { close(listeningSocket) }
    close(cancelPipe.read)
    close(cancelPipe.write)
  }

  /// Makes a blocked or later `accept` throw `.cancelled`.
  public func cancel() {
    var byte: UInt8 = 1
    _ = write(cancelPipe.write, &byte, 1)
  }

  /// Waits until a connection passes `expecting`'s check, sends it WELCOME and returns it. Connections that send no
  /// HELLO within `helloTimeout`, send anything else first, or send anything after HELLO are closed and counted as
  /// `.late`; a HELLO that fails the check gets REFUSE and is closed. The listening socket is closed when this returns
  /// or throws, so it is called once.
  public func accept(
    expecting: RelayExpectation, deadline: TimeInterval, helloTimeout: TimeInterval = RelayProtocol.helloTimeout,
    maxConnections: Int = RelayProtocol.maxConnections, log: (String) -> Void = { _ in }
  ) throws -> Accepted {
    guard listeningSocket >= 0 else { throw AcceptFailure.cancelled }
    guard let attempt = Attempt() else { throw POSIXError.current }
    defer {
      for fd in attempt.finish() { close(fd) }
      close(listeningSocket)
      listeningSocket = -1
    }
    let end = ProcessInfo.processInfo.systemUptime + deadline
    var refused: [RelayRefusal] = []
    var taken = 0
    func drop(_ code: RelayRefusal) {
      refused.append(code)
      log("refused a connection (\(code.rawValue))")
    }
    while true {
      // One at a time, so a passed connection still queued when this returns is closed by `finish`.
      while let outcome = attempt.takeOutcome() {
        switch outcome {
        case .refused(let code, let protocolVersion):
          if code == .protocolVersion { refusedProtocol = protocolVersion }
          drop(code)
        case .passed(let fd, let hello):
          // Anything the peer sent after its HELLO, or a close, breaks the handshake (spec, Handshake step 4).
          if Self.isReadable(fd) || !Self.send(fd, RelayFrame(.welcome, Data(#"{"protocol":1}"#.utf8))) {
            close(fd)
            drop(.late)
            continue
          }
          return Accepted(socket: fd, hello: hello)
        }
      }
      let left = end - ProcessInfo.processInfo.systemUptime
      if left <= 0 { throw AcceptFailure.deadline(refused: refused) }
      var descriptors = [
        pollfd(fd: cancelPipe.read, events: Int16(POLLIN), revents: 0),
        pollfd(fd: attempt.wake.read, events: Int16(POLLIN), revents: 0),
        pollfd(fd: listeningSocket, events: Int16(POLLIN), revents: 0),
      ]
      let ready = poll(&descriptors, nfds_t(descriptors.count), Int32(min(left * 1000, Double(Int32.max)).rounded(.up)))
      if ready < 0 && errno != EINTR { throw AcceptFailure.deadline(refused: refused) }
      if ready <= 0 { continue }
      if descriptors[0].revents != 0 { throw AcceptFailure.cancelled }
      if descriptors[1].revents != 0 {
        // Outcomes first, so a refusal that reached its peer is counted before the next connection is taken.
        attempt.drainWake()
        continue
      }
      guard descriptors[2].revents != 0 else { continue }
      let fd = Darwin.accept(listeningSocket, nil, nil)
      guard fd >= 0 else { continue }
      taken += 1
      if taken > maxConnections {
        close(fd)
        throw AcceptFailure.tooMany(refused: refused)
      }
      Self.prepare(fd)
      let connection = Connection(
        fd: fd, attempt: attempt, expectation: expecting, host: host,
        end: ProcessInfo.processInfo.systemUptime + helloTimeout)
      Self.queue.async { connection.run() }
    }
  }

  private static let queue = DispatchQueue(label: "termdown.relay-listener", attributes: .concurrent)

  fileprivate static func prepare(_ fd: Int32) {
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
  }

  fileprivate static func makePipe() -> (read: Int32, write: Int32)? {
    var fds: [Int32] = [-1, -1]
    guard pipe(&fds) == 0 else { return nil }
    for fd in fds {
      _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
      _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
    }
    return (fds[0], fds[1])
  }

  /// True when `fd` has bytes to read or the peer has closed it, without waiting.
  fileprivate static func isReadable(_ fd: Int32) -> Bool {
    var entry = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
    return poll(&entry, 1, 0) != 0
  }

  @discardableResult
  fileprivate static func send(_ fd: Int32, _ frame: RelayFrame) -> Bool {
    frame.encoded.withUnsafeBytes { raw in
      var offset = 0
      while offset < raw.count {
        let written = write(fd, raw.baseAddress! + offset, raw.count - offset)
        if written < 0 && errno == EINTR { continue }
        if written <= 0 { return false }
        offset += written
      }
      return true
    }
  }
}

/// What a connection's reader reports to the accepting thread.
private enum Outcome {
  case refused(RelayRefusal, protocolVersion: Int?)
  case passed(Int32, RelayHello)
}

/// The state one `accept` call shares with its connection readers. Readers report through `report`; once the attempt
/// is finished they close their own sockets instead, so none is left open.
private final class Attempt: @unchecked Sendable {
  let wake: (read: Int32, write: Int32)
  let stop: (read: Int32, write: Int32)
  private let lock = NSLock()
  private var outcomes: [Outcome] = []
  private var finished = false

  init?() {
    guard let wake = RelayListener.makePipe() else { return nil }
    guard let stop = RelayListener.makePipe() else {
      close(wake.read)
      close(wake.write)
      return nil
    }
    self.wake = wake
    self.stop = stop
  }

  deinit {
    for fd in [wake.read, wake.write, stop.read, stop.write] { close(fd) }
  }

  /// Queues `outcome` for the accepting thread, or returns false once the attempt has finished.
  func report(_ outcome: Outcome) -> Bool {
    let queued = lock.withLock {
      if finished { return false }
      outcomes.append(outcome)
      return true
    }
    if queued {
      var byte: UInt8 = 1
      _ = write(wake.write, &byte, 1)
    }
    return queued
  }

  func takeOutcome() -> Outcome? {
    lock.withLock { outcomes.isEmpty ? nil : outcomes.removeFirst() }
  }

  func drainWake() {
    var buffer = [UInt8](repeating: 0, count: 64)
    while read(wake.read, &buffer, buffer.count) > 0 {}
  }

  /// Ends the attempt: readers still running stop, and the sockets of passed connections not taken are returned.
  func finish() -> [Int32] {
    let left = lock.withLock {
      finished = true
      defer { outcomes = [] }
      return outcomes
    }
    var byte: UInt8 = 1
    _ = write(stop.write, &byte, 1)
    return left.compactMap {
      if case .passed(let fd, _) = $0 { return fd }
      return nil
    }
  }
}

/// Reads one connection's HELLO with its own deadline and checks it.
private struct Connection: Sendable {
  let fd: Int32
  let attempt: Attempt
  let expectation: RelayExpectation
  let host: String
  let end: TimeInterval

  func run() {
    guard let hello = readHello() else {
      close(fd)
      _ = attempt.report(.refused(.late, protocolVersion: nil))
      return
    }
    guard let code = expectation.check(hello) else {
      if !attempt.report(.passed(fd, hello)) { close(fd) }
      return
    }
    // Reported before REFUSE is sent, so the refusal is counted before its peer can see it.
    let reported = attempt.report(.refused(code, protocolVersion: hello.protocolVersion))
    if reported {
      let message =
        code == .protocolVersion
        ? "the helper on \(host) speaks protocol \(hello.protocolVersion); this termdown speaks \(RelayProtocol.version)."
          + " Run termdown setup and try again."
        : "this Mac refused the connection"
      let body = (try? JSONSerialization.data(withJSONObject: ["code": code.rawValue, "message": message])) ?? Data()
      RelayListener.send(fd, RelayFrame(.refuse, body))
    }
    close(fd)
  }

  /// The connection's HELLO, or nil when it sent none in time, sent something else first, sent anything after it in
  /// the same read, or the attempt ended.
  private func readHello() -> RelayHello? {
    var reader = RelayFrameReader(expectsHelloFirst: true)
    var buffer = [UInt8](repeating: 0, count: RelayProtocol.helloLimit + 5)
    var received = 0
    while true {
      let left = end - ProcessInfo.processInfo.systemUptime
      guard left > 0 else { return nil }
      var descriptors = [
        pollfd(fd: fd, events: Int16(POLLIN), revents: 0),
        pollfd(fd: attempt.stop.read, events: Int16(POLLIN), revents: 0),
      ]
      let ready = poll(&descriptors, 2, Int32(min(left * 1000, Double(Int32.max)).rounded(.up)))
      if ready < 0 && errno != EINTR { return nil }
      if ready <= 0 { continue }
      if descriptors[1].revents != 0 { return nil }
      let count = read(fd, &buffer, buffer.count)
      if count < 0 && errno == EINTR { continue }
      guard count > 0 else { return nil }
      received += count
      guard let frames = try? reader.feed(Data(buffer[0..<count])) else { return nil }
      guard let first = frames.first else { continue }
      guard received == 5 + first.payload.count else { return nil }
      return try? JSONDecoder().decode(RelayHello.self, from: first.payload)
    }
  }
}

extension POSIXError {
  fileprivate static var current: POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
