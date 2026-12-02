import Foundation

/// A mark's text quote, in the manner of the W3C text-quote selector: the exact bytes it covers and up to
/// `contextLength` bytes on each side, cut on whole characters. It finds the mark again after the text around it
/// changed.
struct TextQuote: Equatable {
  static let contextLength = 32

  var exact: [UInt8]
  var prefix: [UInt8]
  var suffix: [UInt8]

  init(exact: [UInt8], prefix: [UInt8], suffix: [UInt8]) {
    self.exact = exact
    self.prefix = prefix
    self.suffix = suffix
  }

  /// The quote for `range` in `source`.
  init(range: Range<Int>, in source: [UInt8]) {
    exact = Array(source[range])
    var low = max(range.lowerBound - Self.contextLength, 0)
    while low < range.lowerBound, Self.isContinuation(source[low]) { low += 1 }
    prefix = Array(source[low..<range.lowerBound])
    var high = min(range.upperBound + Self.contextLength, source.count)
    while high > range.upperBound, high < source.count, Self.isContinuation(source[high]) { high -= 1 }
    suffix = Array(source[range.upperBound..<high])
  }

  static func isContinuation(_ byte: UInt8) -> Bool { byte & 0xC0 == 0x80 }

  /// Where the quote is in `source`. An occurrence with both its prefix and suffix around it wins, then one with either,
  /// the nearest to `expected` in each case; with no context to go on, the quote alone counts only when it occurs once.
  /// Nil when it is gone, or when it repeats and nothing tells the copies apart.
  func locate(in source: [UInt8], near expected: Int) -> Range<Int>? {
    let starts = Self.occurrences(of: exact, in: source)
    guard !starts.isEmpty else { return nil }
    let scored = starts.map { start in
      let context = (hasPrefix(before: start, in: source) ? 1 : 0) + (hasSuffix(at: start, in: source) ? 1 : 0)
      return (start: start, context: context)
    }
    let best = scored.map(\.context).max() ?? 0
    let tier = scored.filter { $0.context == best }.map(\.start)
    guard best > 0 || tier.count == 1 else { return nil }
    guard let start = tier.min(by: { abs($0 - expected) < abs($1 - expected) }) else { return nil }
    return start..<(start + exact.count)
  }

  private func hasPrefix(before start: Int, in source: [UInt8]) -> Bool {
    !prefix.isEmpty && start >= prefix.count && source[(start - prefix.count)..<start].elementsEqual(prefix)
  }

  private func hasSuffix(at start: Int, in source: [UInt8]) -> Bool {
    let end = start + exact.count
    return !suffix.isEmpty && end + suffix.count <= source.count
      && source[end..<(end + suffix.count)].elementsEqual(suffix)
  }

  /// Every start of `needle` in `haystack`, overlapping ones included.
  static func occurrences(of needle: [UInt8], in haystack: [UInt8]) -> [Int] {
    guard let first = needle.first, needle.count <= haystack.count else { return [] }
    var found: [Int] = []
    var start = 0
    while start <= haystack.count - needle.count {
      if haystack[start] == first, haystack[start..<(start + needle.count)].elementsEqual(needle) {
        found.append(start)
      }
      start += 1
    }
    return found
  }
}

/// One run of changed lines between two texts: `old[old]` became `new[new]`. Either side is empty for a pure insertion
/// or deletion.
struct LineHunk: Equatable {
  static let maxDiffProduct = 1_000_000

  var old: Range<Int>
  var new: Range<Int>

  /// The changed runs of whole lines, in order. The common head and tail are trimmed off first, so a one-line edit in a
  /// long draft only diffs that line.
  static func between(_ old: [UInt8], _ new: [UInt8]) -> [LineHunk] {
    guard let change = ByteChange(old: old, new: new) else { return [] }
    let newline = UInt8(ascii: "\n")
    var start = change.prefix
    while start > 0, old[start - 1] != newline { start -= 1 }
    var oldEnd = change.oldEnd
    var newEnd = change.newEnd
    // The tail is the same bytes on both sides, so a line start in one is a line start in the other.
    while oldEnd < old.count, oldEnd > 0, old[oldEnd - 1] != newline {
      oldEnd += 1
      newEnd += 1
    }
    let oldLines = lines(old[start..<oldEnd])
    let newLines = lines(new[start..<newEnd])
    // The line diff costs up to the product of the line counts: past this, as in a rewrite of a long draft, the trimmed
    // middle is one run and marks in it are found again by their quotes.
    guard oldLines.count * newLines.count <= maxDiffProduct else {
      return [LineHunk(old: start..<oldEnd, new: start..<newEnd)]
    }
    var removed = Set<Int>()
    var inserted = Set<Int>()
    for change in newLines.difference(from: oldLines) {
      switch change {
      case .remove(let offset, _, _): removed.insert(offset)
      case .insert(let offset, _, _): inserted.insert(offset)
      }
    }
    var hunks: [LineHunk] = []
    var i = 0
    var j = 0
    var oldAt = start
    var newAt = start
    while i < oldLines.count || j < newLines.count {
      if i < oldLines.count, j < newLines.count, !removed.contains(i), !inserted.contains(j) {
        oldAt += oldLines[i].count
        newAt += newLines[j].count
        i += 1
        j += 1
        continue
      }
      let (oldFrom, newFrom) = (oldAt, newAt)
      while i < oldLines.count, removed.contains(i) {
        oldAt += oldLines[i].count
        i += 1
      }
      while j < newLines.count, inserted.contains(j) {
        newAt += newLines[j].count
        j += 1
      }
      hunks.append(LineHunk(old: oldFrom..<oldAt, new: newFrom..<newAt))
    }
    return hunks
  }

  /// The lines of `text`, each with its newline.
  static func lines(_ text: ArraySlice<UInt8>) -> [ArraySlice<UInt8>] {
    var out: [ArraySlice<UInt8>] = []
    var from = text.startIndex
    for index in text.indices where text[index] == UInt8(ascii: "\n") {
      out.append(text[from...index])
      from = index + 1
    }
    if from < text.endIndex { out.append(text[from...]) }
    return out
  }

  /// Whether a mark on `range` has text in this hunk. An insertion counts only strictly inside the mark: one at either
  /// edge stays outside it.
  func touches(_ range: Range<Int>) -> Bool {
    old.isEmpty
      ? range.lowerBound < old.lowerBound && old.lowerBound < range.upperBound
      : old.lowerBound < range.upperBound && range.lowerBound < old.upperBound
  }
}
