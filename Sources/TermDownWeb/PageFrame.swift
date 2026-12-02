import CoreGraphics
import Foundation
import TermDownDisplay
import TermDownRender

/// One captured picture of the page: RGBA pixels, top row first, with a hash of every row so two frames can be
/// compared, and a scroll between them found, without touching most of their bytes.
public final class PageFrame: @unchecked Sendable {
  public let bitmap: RasterBitmap
  public private(set) var rowHashes: [UInt64] = []

  public var width: Int { bitmap.width }
  public var height: Int { bitmap.height }

  public init?(width: Int, height: Int) {
    guard let bitmap = RasterBitmap(width: width, height: height) else { return nil }
    self.bitmap = bitmap
  }

  /// A frame drawn from an image, scaled to fill it when the sizes differ.
  public convenience init?(image: CGImage, width: Int, height: Int) {
    self.init(width: width, height: height)
    redraw(from: image)
  }

  /// Draws `image` over this frame's pixels, reusing them, and hashes the rows again.
  @discardableResult
  public func redraw(from image: CGImage) -> Bool {
    let context = bitmap.context
    context.clear(CGRect(x: 0, y: 0, width: width, height: height))
    context.interpolationQuality = image.width == width && image.height == height ? .none : .high
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    rehash()
    return true
  }

  /// Recomputes the row hashes after the pixels were written directly.
  public func rehash() {
    let rowBytes = width * 4
    let stride = bitmap.bytesPerRow
    rowHashes = [UInt64](repeating: 0, count: height)
    guard let base = bitmap.context.data else { return }
    for y in 0..<height {
      rowHashes[y] = Self.hash(UnsafeRawBufferPointer(start: base.advanced(by: y * stride), count: rowBytes))
    }
  }

  /// FNV-style mixing over eight bytes at a time, finished with a 64-bit avalanche.
  static func hash(_ bytes: UnsafeRawBufferPointer) -> UInt64 {
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    let words = bytes.count / 8
    for index in 0..<words {
      hash = (hash ^ bytes.loadUnaligned(fromByteOffset: index * 8, as: UInt64.self)) &* 0x0000_0100_0000_01b3
    }
    for index in (words * 8)..<bytes.count {
      hash = (hash ^ UInt64(bytes[index])) &* 0x0000_0100_0000_01b3
    }
    hash ^= hash >> 33
    hash = hash &* 0xff51_afd7_ed55_8ccd
    hash ^= hash >> 33
    return hash
  }

  /// The bytes of one row.
  func row(_ y: Int) -> UnsafeRawBufferPointer {
    UnsafeRawBufferPointer(start: bitmap.context.data?.advanced(by: y * bitmap.bytesPerRow), count: width * 4)
  }

  /// Copies `rect` of this frame (in its own pixels) into `target` at `origin`, row by row.
  public func copy(_ rect: PixelRect, into target: RasterBitmap, at origin: (x: Int, y: Int)) {
    guard let clipped = rect.intersection(PixelRect(x: 0, y: 0, width: width, height: height)),
      let source = bitmap.context.data, let destination = target.context.data
    else { return }
    let dx = origin.x + (clipped.x - rect.x)
    let dy = origin.y + (clipped.y - rect.y)
    let columns = min(clipped.width, target.width - dx)
    guard dx >= 0, columns > 0 else { return }
    for row in 0..<clipped.height {
      let targetRow = dy + row
      guard targetRow >= 0, targetRow < target.height else { continue }
      memcpy(
        destination.advanced(by: targetRow * target.bytesPerRow + dx * 4),
        source.advanced(by: (clipped.y + row) * bitmap.bytesPerRow + clipped.x * 4), columns * 4)
    }
  }
}

/// What changed between two frames of the same size: how far the page scrolled (`shift` pixels up, negative for
/// down), and the rects of the new frame that differ from the old one once it is moved by that much.
public struct FrameChange: Equatable, Sendable {
  public var shift: Int
  public var rects: [PixelRect]

  public init(shift: Int, rects: [PixelRect]) {
    self.shift = shift
    self.rects = rects
  }

  public var isEmpty: Bool { shift == 0 && rects.isEmpty }
}

public enum FrameDiff {
  /// Bands of changed rows closer than this are sent as one rect.
  public static let bandGap = 8
  /// Rects are widened to multiples of this many pixels, which keeps them few and aligned.
  public static let tileWidth = 16
  /// A scroll is believed only when this share of the new rows is found in the old frame at that distance.
  public static let minimumShiftVotes = 0.2

  /// The change from `old` to `new`, or nil when they cannot be compared (no old frame, or another size) and the
  /// whole frame has to be sent. `hint` is the scroll the page reported, tried alongside whatever the rows say.
  public static func change(from old: PageFrame?, to new: PageFrame, hint: Int = 0) -> FrameChange? {
    guard let old, old.width == new.width, old.height == new.height, new.height > 0 else { return nil }
    // The scroll the page reported wins a tie: rows of plain background match at any distance.
    let reported = hint != 0 && abs(hint) < new.height ? hint : 0
    var best = (shift: reported, matches: matches(old, new, shift: reported))
    var candidates = [0]
    if let voted = votedShift(old, new) { candidates.append(voted) }
    for shift in candidates where shift != reported && abs(shift) < new.height {
      let count = matches(old, new, shift: shift)
      if count > best.matches { best = (shift, count) }
    }
    return FrameChange(shift: best.shift, rects: changedRects(old, new, shift: best.shift))
  }

  /// How many rows of `new` equal the row `shift` below them in `old`.
  static func matches(_ old: PageFrame, _ new: PageFrame, shift: Int) -> Int {
    var count = 0
    for y in max(0, -shift)..<min(new.height, old.height - shift) where new.rowHashes[y] == old.rowHashes[y + shift] {
      count += 1
    }
    return count
  }

  /// The scroll most distinctive rows agree on: each row whose hash appears once in each frame votes for the distance
  /// between its two places.
  static func votedShift(_ old: PageFrame, _ new: PageFrame) -> Int? {
    var oldRows: [UInt64: Int] = [:]
    var repeated = Set<UInt64>()
    for (y, hash) in old.rowHashes.enumerated() {
      if oldRows.updateValue(y, forKey: hash) != nil { repeated.insert(hash) }
    }
    var seen: [UInt64: Int] = [:]
    for hash in new.rowHashes { seen[hash, default: 0] += 1 }
    var votes: [Int: Int] = [:]
    for (y, hash) in new.rowHashes.enumerated() where !repeated.contains(hash) && seen[hash] == 1 {
      guard let then = oldRows[hash], then != y else { continue }
      votes[then - y, default: 0] += 1
    }
    guard let top = votes.max(by: { $0.value < $1.value || ($0.value == $1.value && abs($0.key) > abs($1.key)) }),
      Double(top.value) >= Double(new.height) * minimumShiftVotes
    else { return nil }
    return top.key
  }

  /// The rects of `new` that differ from `old` moved up by `shift`: bands of changed rows, each narrowed to the
  /// columns that changed, in tiles.
  static func changedRects(_ old: PageFrame, _ new: PageFrame, shift: Int) -> [PixelRect] {
    var bands: [(start: Int, end: Int)] = []
    for y in 0..<new.height {
      let then = y + shift
      let same = then >= 0 && then < old.height && new.rowHashes[y] == old.rowHashes[then]
      guard !same else { continue }
      if let last = bands.last, y - last.end <= bandGap {
        bands[bands.count - 1].end = y + 1
      } else {
        bands.append((y, y + 1))
      }
    }
    return bands.map { band in
      var minX = new.width
      var maxX = 0
      for y in band.start..<band.end {
        let then = y + shift
        guard then >= 0, then < old.height else {
          minX = 0
          maxX = new.width
          break
        }
        guard new.rowHashes[y] != old.rowHashes[then] else { continue }
        let span = changedColumns(new.row(y), old.row(then))
        minX = min(minX, span.lowerBound)
        maxX = max(maxX, span.upperBound)
      }
      if minX >= maxX {
        minX = 0
        maxX = new.width
      }
      let left = minX / tileWidth * tileWidth
      let right = min((maxX + tileWidth - 1) / tileWidth * tileWidth, new.width)
      return PixelRect(x: left, y: band.start, width: right - left, height: band.end - band.start)
    }
  }

  /// The pixel columns where two rows differ, as a half-open range; empty when they are equal.
  static func changedColumns(_ a: UnsafeRawBufferPointer, _ b: UnsafeRawBufferPointer) -> Range<Int> {
    let pixels = min(a.count, b.count) / 4
    var first = 0
    while first < pixels,
      a.loadUnaligned(fromByteOffset: first * 4, as: UInt32.self)
        == b.loadUnaligned(fromByteOffset: first * 4, as: UInt32.self)
    {
      first += 1
    }
    guard first < pixels else { return 0..<0 }
    var last = pixels
    while last > first,
      a.loadUnaligned(fromByteOffset: (last - 1) * 4, as: UInt32.self)
        == b.loadUnaligned(fromByteOffset: (last - 1) * 4, as: UInt32.self)
    {
      last -= 1
    }
    return first..<last
  }
}
