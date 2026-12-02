import Foundation

/// How often the page is captured. Only the reviewer's input holds the fast rate; a page that keeps changing by itself
/// (an animation, a spinner, a page scrolling itself) is captured at a lower rate, and a page that has stopped
/// changing slows further. Nothing is captured while the terminal is not taking frames.
public struct CapturePacing: Equatable, Sendable {
  /// After input: smooth scrolling and selection.
  public static let inputInterval: TimeInterval = 1.0 / 60
  /// While the page changes by itself.
  public static let changingInterval: TimeInterval = 1.0 / 10
  /// While nothing happens, for the first few frames.
  public static let idleInterval: TimeInterval = 1.0 / 4
  /// Once several frames in a row were unchanged, and while paused.
  public static let restingInterval: TimeInterval = 1
  /// How long input holds the fast rate.
  public static let inputHold: TimeInterval = 1.2
  /// How long a changed frame holds the changing rate.
  public static let changeHold: TimeInterval = 1
  /// Unchanged frames in a row before capturing slows to the resting rate.
  public static let restAfter = 4
  /// The longest a load the reviewer asked for keeps the changing rate while it runs.
  public static let loadHold: TimeInterval = 5

  public private(set) var inputUntil = Date.distantPast
  public private(set) var loadingUntil = Date.distantPast
  public private(set) var changedAt = Date.distantPast
  public private(set) var unchanged = 0
  /// True while the terminal is not taking frames (the transport stopped): nothing is captured.
  public var paused = false

  public init() {}

  /// The reviewer did something: a key, the mouse, a load or reload they asked for, a resize.
  public mutating func input(at now: Date = Date()) {
    inputUntil = now.addingTimeInterval(Self.inputHold)
    unchanged = 0
  }

  /// The reviewer asked for the page to load (open, reload, a link): input, and the changing rate while it loads.
  public mutating func loading(at now: Date = Date()) {
    input(at: now)
    loadingUntil = now.addingTimeInterval(Self.loadHold)
  }

  /// The load finished: a few frames at the idle rate catch what it paints next.
  public mutating func loaded() {
    loadingUntil = .distantPast
    unchanged = 0
  }

  /// A frame was captured, and whether it differed from the one before.
  public mutating func frame(changed: Bool, at now: Date = Date()) {
    if changed {
      changedAt = now
      unchanged = 0
    } else {
      unchanged += 1
    }
  }

  public var shouldCapture: Bool { !paused }

  /// The wait before the next capture.
  public func interval(at now: Date = Date()) -> TimeInterval {
    if paused { return Self.restingInterval }
    if now < inputUntil { return Self.inputInterval }
    if now < loadingUntil || now.timeIntervalSince(changedAt) < Self.changeHold { return Self.changingInterval }
    return unchanged >= Self.restAfter ? Self.restingInterval : Self.idleInterval
  }
}
