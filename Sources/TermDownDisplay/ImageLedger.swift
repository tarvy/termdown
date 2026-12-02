public struct ImageLedger: Equatable, Sendable {
  /// How long a replaced image stays beneath its successor, counted from the successor's fence. A fence only
  /// proves the terminal parsed the placement, not that it is drawing the new texture yet.
  public static let lingerNanoseconds: UInt64 = 250_000_000
  public static let defaultMaximumLayer: Int32 = 1_000_000

  public private(set) var displayed: UInt32?
  public private(set) var unsettled: [UInt32] = []
  /// Every image on the terminal, lingering ones included.
  public private(set) var live: Set<UInt32> = []
  /// Replaced images left beneath their successor, with the time each may be deleted.
  public private(set) var lingering: [UInt32: UInt64] = [:]
  public private(set) var layers: [UInt32: Int32] = [:]
  var maximumLayer = Self.defaultMaximumLayer
  var next: UInt32

  public init(firstID: UInt32) {
    next = firstID == 0 ? 1 : firstID
  }

  public static func firstID(processID: Int32) -> UInt32 {
    UInt32(truncatingIfNeeded: processID & 0x3fff) << 16 | 1
  }

  public var pending: UInt32? { unsettled.last }
  public var newest: UInt32? { unsettled.last ?? displayed }

  public mutating func allocate() -> UInt32 {
    var candidate = next
    while candidate == 0 || live.contains(candidate) || candidate >= FenceIDs.base {
      candidate = candidate == 0 || candidate >= FenceIDs.base ? 1 : candidate + 1
    }
    next = candidate + 1
    var above = (layers.values.max() ?? -1) + 1
    if above > maximumLayer {
      // Rebase: the live images keep their order in layers 0, 1, 2…, and must be placed again in them.
      relayered = layers.sorted { ($0.value, $0.key) < ($1.value, $1.key) }.map(\.key)
      for (index, id) in relayered.enumerated() { layers[id] = Int32(index) }
      above = Int32(relayered.count)
    }
    layers[candidate] = above
    live.insert(candidate)
    unsettled.append(candidate)
    return candidate
  }

  /// Live images whose layer changed when the layers were rebased, lowest first; each must be placed again.
  public private(set) var relayered: [UInt32] = []

  public mutating func takeRelayered() -> [UInt32] {
    defer { relayered = [] }
    return relayered
  }

  /// The z layer an image is placed in: one above every other live image, so it covers the images it replaces. Past
  /// `maximumLayer` the live images are rebased to the bottom layers, keeping their order.
  public func layer(of id: UInt32) -> Int32 { layers[id] ?? 0 }

  /// Marks `id` as shown and returns the images to delete now. With a `deadline`, the topmost image it replaces
  /// lingers beneath it until then instead, and comes back from `expire(at:)`. Only that one lingers: anything older
  /// sits under it, including whatever was lingering before, and goes now.
  public mutating func confirm(_ id: UInt32, lingerUntil deadline: UInt64? = nil) -> [UInt32] {
    guard live.contains(id) else { return [] }
    let newer = unsettled.firstIndex(of: id).map { Array(unsettled[($0 + 1)...]) } ?? unsettled
    displayed = id
    unsettled = newer
    let layer = layer(of: id)
    let replaced = live.subtracting([id]).subtracting(newer).subtracting(lingering.keys)
    let beneath = replaced.filter { self.layer(of: $0) < layer }
    let topmost = beneath.max { (self.layer(of: $0), $0) < (self.layer(of: $1), $1) }
    let keep = deadline == nil ? nil : topmost
    var now = Array(replaced)
    if let keep, let deadline {
      now.removeAll { $0 == keep }
      now += lingering.keys
      lingering = [keep: deadline]
    } else {
      now += lingering.keys.filter { deadline == nil || self.layer(of: $0) >= layer }
    }
    forget(now)
    return now.sorted()
  }

  /// The earliest time a lingering image may be deleted.
  public var nextExpiry: UInt64? { lingering.values.min() }

  /// Returns the lingering images whose time is up, and forgets them.
  public mutating func expire(at now: UInt64) -> [UInt32] {
    let due = lingering.filter { $0.value <= now }.map(\.key)
    forget(due)
    return due.sorted()
  }

  /// Returns every lingering image, and forgets them.
  public mutating func expireAll() -> [UInt32] {
    expire(at: .max)
  }

  public mutating func discard(_ id: UInt32) {
    forget([id])
    unsettled.removeAll { $0 == id }
    if displayed == id { displayed = nil }
  }

  public mutating func removeAll() -> [UInt32] {
    defer {
      live = []
      unsettled = []
      displayed = nil
      lingering = [:]
      layers = [:]
      relayered = []
    }
    return live.sorted()
  }

  private mutating func forget(_ ids: [UInt32]) {
    for id in ids {
      live.remove(id)
      lingering.removeValue(forKey: id)
      layers.removeValue(forKey: id)
      relayered.removeAll { $0 == id }
    }
  }
}

public struct FenceIDs: Equatable, Sendable {
  public static let base: UInt32 = 0x8000_0000

  private var next: UInt32 = base

  public init() {}

  public mutating func allocate() -> UInt32 {
    defer { next = next == UInt32.max ? Self.base : next + 1 }
    return next
  }
}
