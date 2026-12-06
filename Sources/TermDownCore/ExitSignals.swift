import Foundation

/// Runs a cleanup when the process is asked to stop (SIGTERM, SIGINT or SIGHUP by default), so work that left
/// something running elsewhere can undo it before the process ends. The signals' own actions are held off while it is
/// installed; the handler runs once, on a background queue, and is expected to `exit`. `cancel` puts the previous
/// actions back.
public final class ExitSignals: @unchecked Sendable {
  public static let stopSignals: [Int32] = [SIGTERM, SIGINT, SIGHUP]

  private let lock = NSLock()
  private var sources: [DispatchSourceSignal] = []
  private var previous: [(Int32, sigaction)] = []
  private var fired = false

  public init(signals: [Int32] = ExitSignals.stopSignals, handler: @escaping @Sendable (Int32) -> Void) {
    for number in signals {
      var old = sigaction()
      sigaction(number, nil, &old)
      previous.append((number, old))
      signal(number, SIG_IGN)
      let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
      source.setEventHandler { [weak self] in
        guard let self,
          self.lock.withLock({ () -> Bool in
            defer { self.fired = true }
            return !self.fired
          })
        else { return }
        handler(number)
      }
      source.resume()
      sources.append(source)
    }
  }

  /// Stops listening and restores each signal's previous action.
  public func cancel() {
    let (sources, previous) = lock.withLock { () -> ([DispatchSourceSignal], [(Int32, sigaction)]) in
      defer {
        self.sources = []
        self.previous = []
      }
      return (self.sources, self.previous)
    }
    for source in sources { source.cancel() }
    for (number, action) in previous {
      var action = action
      sigaction(number, &action, nil)
    }
  }

  deinit { cancel() }
}
