import Foundation

/// Carries terminal bytes between the viewer's pty and the helper's connection once the handshake is done: INPUT
/// frames are written to the pty, pty output goes back as OUTPUT frames, and CONTROL frames carry everything else.
///
/// `run` blocks the calling thread in a `poll` loop over the socket, the pty master and a wake pipe. Both descriptors
/// are switched to non-blocking mode and stay owned by the caller, who closes them after `run` returns.
public final class RelayPump: @unchecked Sendable {
  public enum End: Equatable, Sendable {
    case ptyClosed
    case connectionClosed
    case bye(reason: String)
    case silence
    case protocolError(String)
    case stopped
  }

  /// Called on `run`'s thread for every control message except `ping`, which the pump answers with `pong` itself.
  /// Set it, `pingInterval` and `silenceLimit` before calling `run`; they are read from `run`'s thread without a lock.
  public var onControl: (@Sendable (RelayControl) -> Void)?
  public var pingInterval: TimeInterval = RelayProtocol.pingInterval
  public var silenceLimit: TimeInterval = RelayProtocol.silenceLimit

  /// How long the pump keeps trying to deliver frames still queued for the helper when it ends.
  static let flushLimit: TimeInterval = 1
  /// Pty output is not read while this much is still waiting to go to the helper.
  static let outgoingLimit = 4 * RelayProtocol.chunkSize

  private let socket: Int32
  private let pty: Int32
  private let now: @Sendable () -> TimeInterval
  private let wake: (read: Int32, write: Int32)

  private let lock = NSLock()
  private var queued: [RelayControl] = []
  private var running = false
  private var stopRequested = false

  /// Held by whichever thread writes the socket outside `run`'s loop: `run`'s final flush, or `stop` once `run` is not
  /// running. Without it a `stop` during the final flush would interleave its `bye` with the last OUTPUT frames.
  private let writeLock = NSLock()
  /// Set, under `writeLock`, when a flush gave up with bytes unsent: the stream may end mid-frame, so nothing more is
  /// written to it.
  private var socketUnusable = false

  public init(
    socket: Int32, pty: Int32, now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
  ) {
    self.socket = socket
    self.pty = pty
    self.now = now
    var fds: [Int32] = [-1, -1]
    if pipe(&fds) == 0 {
      for fd in fds { _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) }
    }
    wake = (fds[0], fds[1])
    var on: Int32 = 1
    setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
  }

  deinit {
    if wake.read >= 0 { close(wake.read) }
    if wake.write >= 0 { close(wake.write) }
  }

  /// Queues `control` for the helper. Safe from any thread; delivered by `run`, or dropped if `run` has ended.
  public func send(_ control: RelayControl) {
    lock.withLock { queued.append(control) }
    poke()
  }

  /// Sends `bye` and makes `run` return `.stopped`. Only the first call has any effect. When `run` is not running,
  /// the `bye` is written here, best effort.
  public func stop(bye reason: String, message: String?) {
    let bye = RelayControl.bye(reason: reason, message: message)
    let writeNow: Bool = lock.withLock {
      if stopRequested { return false }
      stopRequested = true
      if running { queued.append(bye) }
      return !running
    }
    if writeNow {
      var outgoing = RelayFrame(.control, bye.json).encoded
      flushSerialized(&outgoing)
    } else {
      poke()
    }
  }

  /// Runs the relay until an end condition. Only one `run` at a time: a second concurrent call returns
  /// `.protocolError` at once.
  public func run() -> End {
    let (alreadyRunning, alreadyStopped): (Bool, Bool) = lock.withLock {
      if running { return (true, false) }
      running = true
      return (false, stopRequested)
    }
    if alreadyRunning { return .protocolError("the relay is already running") }
    if alreadyStopped {
      lock.withLock { running = false }
      return .stopped
    }
    for fd in [socket, pty] { _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) }

    var state = State(start: now(), pingInterval: pingInterval)
    let end = loop(&state)

    // Whatever was queued before `running` drops is still sent; later `send` calls find nothing to deliver them.
    // `writeLock` is taken before `running` drops, so a `stop` that sees `running` false waits for this flush.
    writeLock.lock()
    let leftover: [RelayControl] = lock.withLock {
      running = false
      defer { queued.removeAll() }
      return queued
    }
    if end == .connectionClosed {
      socketUnusable = true
    } else {
      for control in leftover { state.outgoing.append(RelayFrame(.control, control.json).encoded) }
      flushHoldingWriteLock(&state.outgoing)
    }
    writeLock.unlock()
    return end
  }

  private struct State {
    var reader = RelayFrameReader(expectsHelloFirst: false)
    var outgoing = Data()
    var toPty = Data()
    var lastFrame: TimeInterval
    var nextPing: TimeInterval
    var pingSeq = 0

    init(start: TimeInterval, pingInterval: TimeInterval) {
      lastFrame = start
      nextPing = start + pingInterval
    }
  }

  private func loop(_ state: inout State) -> End {
    var buffer = [UInt8](repeating: 0, count: RelayProtocol.chunkSize)
    while true {
      let (controls, stopping) = lock.withLock { () -> ([RelayControl], Bool) in
        defer { queued.removeAll() }
        return (queued, stopRequested)
      }
      for control in controls { state.outgoing.append(RelayFrame(.control, control.json).encoded) }
      if stopping { return .stopped }

      let current = now()
      if current - state.lastFrame >= silenceLimit { return .silence }
      if current >= state.nextPing {
        state.pingSeq += 1
        state.outgoing.append(RelayFrame(.control, RelayControl.ping(seq: state.pingSeq).json).encoded)
        state.nextPing = current + pingInterval
      }

      var socketEvents = Int16(POLLIN)
      if !state.outgoing.isEmpty { socketEvents |= Int16(POLLOUT) }
      var ptyEvents: Int16 = 0
      if state.outgoing.count < Self.outgoingLimit { ptyEvents |= Int16(POLLIN) }
      if !state.toPty.isEmpty { ptyEvents |= Int16(POLLOUT) }
      var descriptors = [
        pollfd(fd: wake.read, events: Int16(POLLIN), revents: 0),
        pollfd(fd: socket, events: socketEvents, revents: 0),
        pollfd(fd: pty, events: ptyEvents, revents: 0),
      ]
      let wait = max(0, min(state.nextPing, state.lastFrame + silenceLimit) - current)
      let ready = poll(&descriptors, nfds_t(descriptors.count), Int32(min(wait * 1000, Double(Int32.max)).rounded(.up)))
      if ready < 0 {
        if errno == EINTR || errno == EAGAIN { continue }
        return .protocolError("poll failed: \(String(cString: strerror(errno)))")
      }
      if ready == 0 { continue }

      if descriptors[0].revents != 0 { drainWake() }
      if descriptors[1].revents & Int16(POLLNVAL) != 0 { return .connectionClosed }
      if descriptors[2].revents & Int16(POLLNVAL) != 0 { return .ptyClosed }

      let socketReady = descriptors[1].revents
      if socketReady & Int16(POLLOUT) != 0, !writeSome(socket, &state.outgoing) { return .connectionClosed }
      if socketReady & Int16(POLLIN | POLLHUP | POLLERR) != 0 {
        let count = read(socket, &buffer, buffer.count)
        if count == 0 { return .connectionClosed }
        if count < 0 {
          if errno != EAGAIN && errno != EINTR { return .connectionClosed }
        } else if let end = receive(Data(buffer[0..<count]), &state) {
          return end
        }
      }

      let ptyReady = descriptors[2].revents
      if ptyReady & Int16(POLLOUT) != 0, !writeSome(pty, &state.toPty) { return .ptyClosed }
      if ptyReady & Int16(POLLIN | POLLHUP | POLLERR) != 0 {
        let count = read(pty, &buffer, buffer.count)
        // macOS reports a closed slave as EIO on the master rather than EOF.
        if count == 0 { return .ptyClosed }
        if count < 0 {
          if errno != EAGAIN && errno != EINTR { return .ptyClosed }
        } else {
          for frame in RelayProtocol.dataFrames(.output, Data(buffer[0..<count])) {
            state.outgoing.append(frame.encoded)
          }
        }
      }
    }
  }

  /// Handles bytes read from the helper; returns an end condition when they end the relay.
  private func receive(_ bytes: Data, _ state: inout State) -> End? {
    let frames: [RelayFrame]
    do {
      frames = try state.reader.feed(bytes)
    } catch {
      return .protocolError("bad frame: \(error)")
    }
    if !frames.isEmpty { state.lastFrame = now() }
    for frame in frames {
      switch frame.type {
      case .input:
        state.toPty.append(frame.payload)
      case .control:
        let control: RelayControl
        do {
          control = try RelayControl(json: frame.payload)
        } catch {
          return .protocolError("bad control message: \(error)")
        }
        if case .ping(let seq) = control {
          state.outgoing.append(RelayFrame(.control, RelayControl.pong(seq: seq).json).encoded)
          continue
        }
        onControl?(control)
        if case .bye(let reason, _) = control { return .bye(reason: reason) }
      default:
        return .protocolError("unexpected frame type 0x\(String(frame.type.rawValue, radix: 16))")
      }
    }
    // Write INPUT to the pty right away rather than waiting for the next POLLOUT round.
    if !state.toPty.isEmpty, !writeSome(pty, &state.toPty) { return .ptyClosed }
    return nil
  }

  /// Writes as much of `pending` to `fd` as it takes now, removing what was written. False when `fd` is closed.
  private func writeSome(_ fd: Int32, _ pending: inout Data) -> Bool {
    while !pending.isEmpty {
      let written = pending.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
      if written > 0 {
        pending.removeFirst(written)
      } else if written < 0 && errno == EINTR {
        continue
      } else if written < 0 && errno == EAGAIN {
        return true
      } else {
        return false
      }
    }
    return true
  }

  private func flushSerialized(_ pending: inout Data) {
    writeLock.withLock { flushHoldingWriteLock(&pending) }
  }

  private func flushHoldingWriteLock(_ pending: inout Data) {
    guard !socketUnusable else { return }
    if !flush(&pending) || !pending.isEmpty { socketUnusable = true }
  }

  /// Writes all of `pending` to the socket, waiting at most `flushLimit` for it to drain. False when it could not.
  private func flush(_ pending: inout Data) -> Bool {
    let deadline = now() + Self.flushLimit
    while !pending.isEmpty {
      guard writeSome(socket, &pending) else { return false }
      if pending.isEmpty { break }
      let left = deadline - now()
      guard left > 0 else { return false }
      var entry = pollfd(fd: socket, events: Int16(POLLOUT), revents: 0)
      _ = poll(&entry, 1, Int32((left * 1000).rounded(.up)))
    }
    return true
  }

  private func poke() {
    var byte: UInt8 = 1
    _ = write(wake.write, &byte, 1)
  }

  private func drainWake() {
    var bytes = [UInt8](repeating: 0, count: 64)
    while read(wake.read, &bytes, bytes.count) > 0 {}
  }
}
