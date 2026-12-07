import Foundation
import TermDownCore

/// One review mark: a source byte range tagged with a hotkey's type and label, in press order.
public struct ReviewMark: Equatable, Sendable {
  public var range: Range<Int>
  public var type: String
  public var label: String
  public var note: String?
  public var seq: Int

  public init(range: Range<Int>, type: String, label: String, note: String? = nil, seq: Int) {
    self.range = range
    self.type = type
    self.label = label
    self.note = note
    self.seq = seq
  }

  /// Whether `other` asks the agent for the same thing: the same type, label and note. The range is left out, since a
  /// mark moves with the text typed around it.
  public func asksTheSame(as other: ReviewMark) -> Bool {
    type == other.type && label == other.label && note == other.note
  }
}

/// The span one source change replaced, found by common prefix and suffix: `old[prefix..<oldEnd]` became
/// `new[prefix..<newEnd]`.
struct ByteChange: Equatable {
  var prefix: Int
  var oldEnd: Int
  var newEnd: Int

  init?(old: [UInt8], new: [UInt8]) {
    guard old != new else { return nil }
    var prefix = 0
    while prefix < old.count, prefix < new.count, old[prefix] == new[prefix] { prefix += 1 }
    var suffix = 0
    while suffix < old.count - prefix, suffix < new.count - prefix, old[old.count - 1 - suffix] == new[new.count - 1 - suffix] {
      suffix += 1
    }
    self.prefix = prefix
    oldEnd = old.count - suffix
    newEnd = new.count - suffix
  }
}

/// The marks of one review pass, kept in press order.
public struct ReviewMarks: Equatable, Sendable {
  public private(set) var marks: [ReviewMark] = []
  var nextSeq = 1

  public init() {}

  /// Marks read back from disk, moved from the text they were made on (`snapshot`) onto `current`, in press order. A
  /// saved quote that no longer matches the snapshot at its range is looked for in the snapshot first; marks saved
  /// before quotes were kept go by their range alone, which must fit in the snapshot. `orphaned` counts the marks whose
  /// text could not be found again, which are left out.
  public static func restore(_ saved: [SavedMark], snapshot: [UInt8], onto current: [UInt8]) -> (
    marks: ReviewMarks, orphaned: Int
  ) {
    var orphaned = 0
    var restored = ReviewMarks()
    restored.marks = saved.compactMap { mark in
      var range: Range<Int>? =
        0 <= mark.start && mark.start < mark.end && mark.end <= snapshot.count ? mark.start..<mark.end : nil
      let quote = mark.quote.map {
        TextQuote(
          exact: Array($0.utf8), prefix: Array((mark.prefix ?? "").utf8), suffix: Array((mark.suffix ?? "").utf8))
      }
      if let quote, range.map({ !snapshot[$0].elementsEqual(quote.exact) }) ?? true {
        range = quote.locate(in: snapshot, near: mark.start)
        if range == nil { orphaned += 1 }
      }
      guard let range else { return nil }
      return ReviewMark(range: range, type: mark.type, label: mark.label, note: mark.note, seq: mark.seq)
    }
    restored.nextSeq = (restored.marks.map(\.seq).max() ?? 0) + 1
    orphaned += restored.remap(from: snapshot, to: current, followEdits: false)
    return (restored, orphaned)
  }

  /// The marks as they are written between viewer runs, with each one's quote from `source`, the text their ranges
  /// refer to.
  public func saved(in source: [UInt8]) -> [SavedMark] {
    marks.map { mark in
      var saved = SavedMark(
        start: mark.range.lowerBound, end: mark.range.upperBound, type: mark.type, label: mark.label, note: mark.note,
        seq: mark.seq)
      if mark.range.upperBound <= source.count {
        let quote = TextQuote(range: mark.range, in: source)
        saved.quote = String(bytes: quote.exact, encoding: .utf8)
        saved.prefix = String(bytes: quote.prefix, encoding: .utf8)
        saved.suffix = String(bytes: quote.suffix, encoding: .utf8)
        if saved.quote == nil || saved.prefix == nil || saved.suffix == nil {
          (saved.quote, saved.prefix, saved.suffix) = (nil, nil, nil)
        }
      }
      return saved
    }
  }

  public var isEmpty: Bool { marks.isEmpty }
  public var count: Int { marks.count }

  /// Adds a mark, or updates the one already on this exact range and type (which keeps its press order).
  @discardableResult
  public mutating func add(_ range: Range<Int>, type: String, label: String, note: String? = nil) -> ReviewMark? {
    guard !range.isEmpty else { return nil }
    if let index = marks.firstIndex(where: { $0.range == range && $0.type == type }) {
      marks[index].label = label
      marks[index].note = note
      return marks[index]
    }
    let mark = ReviewMark(range: range, type: type, label: label, note: note, seq: nextSeq)
    nextSeq += 1
    marks.append(mark)
    return mark
  }

  public mutating func removeLast() {
    _ = marks.popLast()
  }

  public mutating func remove(overlapping range: Range<Int>) {
    marks.removeAll { $0.range.overlaps(range) }
  }

  public mutating func removeAll() {
    marks = []
  }

  /// Drops the mark with this press order, if it is still there.
  public mutating func remove(seq: Int) {
    marks.removeAll { $0.seq == seq }
  }

  /// Gives a mark another hotkey's type and label, keeping its range and press order. The note goes with the old type
  /// unless the new type takes one (`keepNote`). A mark already on this range with the new type is replaced by it, so
  /// two marks never share a range and type.
  @discardableResult
  public mutating func retype(seq: Int, type: String, label: String, keepNote: Bool = false) -> ReviewMark? {
    guard let index = marks.firstIndex(where: { $0.seq == seq }) else { return nil }
    let range = marks[index].range
    marks[index].type = type
    marks[index].label = label
    if !keepNote { marks[index].note = nil }
    let kept = marks[index]
    marks.removeAll { $0.seq != seq && $0.range == range && $0.type == type }
    return kept
  }

  /// Sets or clears a mark's note.
  public mutating func setNote(seq: Int, _ note: String?) {
    guard let index = marks.firstIndex(where: { $0.seq == seq }) else { return }
    marks[index].note = note
  }

  /// Moves every mark through a structural edit (an indent, an outdent or a move, or the undo of one), which knows
  /// where every byte went: each mark runs from its first surviving byte to its last. Losing indentation or a marker
  /// it covered is fine. A mark that lost any of its text, took in text from elsewhere, or had its ends carried apart
  /// (it spanned two units that swapped) is dropped. Returns how many marks that dropped.
  @discardableResult
  public mutating func follow(_ edit: OutlineEdit) -> Int {
    var dropped = 0
    marks = marks.compactMap { mark in
      guard let range = edit.carry(mark.range) else {
        dropped += 1
        return nil
      }
      var moved = mark
      moved.range = range
      return moved
    }
    return dropped
  }

  /// Moves every mark across a change from `old` to `new`, one changed run of lines at a time. A mark clear of every
  /// changed run shifts by the runs before it. A mark whose lines changed is placed by the bytes that changed inside
  /// them: an end before them stays, an end after them shifts, and an end inside them clamps to their edge.
  ///
  /// With `followEdits` (the reviewer's own typing) that placement stands, and a mark left empty is dropped. Without it
  /// (a change from disk, such as an agent's rewrite) the mark must still cover its old text: if it does not, the text
  /// is looked for by its quote and context near where it was. When the quote is nowhere but the change only took part
  /// of the mark (a typo fixed in an editor), the placement stands, as with typing. A mark whose text is wholly gone, or
  /// repeats with nothing to tell the copies apart, is dropped rather than put on the wrong text. Returns how many
  /// marks that dropped.
  @discardableResult
  public mutating func remap(from old: [UInt8], to new: [UInt8], followEdits: Bool = true) -> Int {
    let hunks = LineHunk.between(old, new)
    guard !hunks.isEmpty else { return 0 }
    var orphaned = 0
    marks = marks.compactMap { mark in
      guard mark.range.upperBound <= old.count else { return nil }
      let placed = Self.place(mark.range, across: hunks, from: old, to: new)
      var moved = mark
      if followEdits || placed.exact {
        guard let range = placed.range else { return nil }
        moved.range = range
        return moved
      }
      if let range = placed.range, new[range].elementsEqual(old[mark.range]) {
        moved.range = range
        return moved
      }
      let quote = TextQuote(range: mark.range, in: old)
      if let range = quote.locate(in: new, near: placed.expected) {
        moved.range = range
        return moved
      }
      if let range = placed.range, TextQuote.occurrences(of: quote.exact, in: new).isEmpty {
        moved.range = range
        return moved
      }
      orphaned += 1
      return nil
    }
    return orphaned
  }

  /// Where `range` lands in the new text. `exact` when no changed line touches it, so its text is certainly the same;
  /// `expected` is where its start would be, for the search when it is not.
  static func place(_ range: Range<Int>, across hunks: [LineHunk], from old: [UInt8], to new: [UInt8]) -> (
    range: Range<Int>?, exact: Bool, expected: Int
  ) {
    let start = range.lowerBound
    let end = range.upperBound
    guard let first = hunks.firstIndex(where: { $0.touches(range) }),
      let last = hunks.lastIndex(where: { $0.touches(range) })
    else {
      let delta = hunks.lazy.filter { $0.old.upperBound <= start }.reduce(0) { $0 + $1.new.count - $1.old.count }
      return ((start + delta)..<(end + delta), true, start + delta)
    }
    let oldSpan = hunks[first].old.lowerBound..<hunks[last].old.upperBound
    let newSpan = hunks[first].new.lowerBound..<hunks[last].new.upperBound
    let before = newSpan.lowerBound - oldSpan.lowerBound
    guard let change = ByteChange(old: Array(old[oldSpan]), new: Array(new[newSpan])) else {
      return ((start + before)..<(end + before), false, start + before)
    }
    let prefix = oldSpan.lowerBound + change.prefix
    let oldEnd = oldSpan.lowerBound + change.oldEnd
    let newEnd = newSpan.lowerBound + change.newEnd
    let after = newEnd - oldEnd
    var lower = start < prefix ? start + before : (start >= oldEnd ? start + after : newEnd)
    var upper = end <= prefix ? end + before : (end >= oldEnd ? end + after : prefix + before)
    // A clamped end can fall inside a character, where the common bytes of two characters stop: pull it in to a whole
    // character so the mark's text stays valid UTF-8.
    while lower < new.count, TextQuote.isContinuation(new[lower]) { lower += 1 }
    while upper > 0, upper < new.count, TextQuote.isContinuation(new[upper]) { upper -= 1 }
    return (lower < upper ? lower..<upper : nil, false, lower)
  }

  /// The marks as contract annotations against `source`, in press order.
  public func annotations(in source: [UInt8]) -> [ReviewAnnotation] {
    marks.compactMap { annotation(for: $0, in: source) }
  }

  /// The marks with these press orders as contract annotations against `source`, in press order.
  public func annotations(in source: [UInt8], seqs: Set<Int>) -> [ReviewAnnotation] {
    marks.filter { seqs.contains($0.seq) }.compactMap { annotation(for: $0, in: source) }
  }

  func annotation(for mark: ReviewMark, in source: [UInt8]) -> ReviewAnnotation? {
    guard mark.range.upperBound <= source.count else { return nil }
    let start = mark.range.lowerBound
    let end = mark.range.upperBound
    let startLine = lineStart(before: start, in: source)
    let endLine = lineStart(before: end, in: source)
    var contextEnd = end
    while contextEnd < source.count, source[contextEnd] != UInt8(ascii: "\n") { contextEnd += 1 }
    let text = Self.text(source[start..<end])
    let before = Self.text(source[startLine..<start])
    return ReviewAnnotation(
      type: mark.type, label: mark.label, text: text, note: mark.note,
      context: Self.text(source[startLine..<contextEnd]).replacingOccurrences(of: "\r", with: ""),
      line: source[..<start].lazy.filter { $0 == UInt8(ascii: "\n") }.count + 1,
      colFrom: before.utf16.count,
      endLine: source[..<end].lazy.filter { $0 == UInt8(ascii: "\n") }.count + 1,
      colTo: Self.text(source[endLine..<end]).utf16.count,
      occurrence: text.isEmpty ? 1 : before.components(separatedBy: text).count,
      seq: mark.seq)
  }

  private func lineStart(before offset: Int, in source: [UInt8]) -> Int {
    var start = offset
    while start > 0, source[start - 1] != UInt8(ascii: "\n") { start -= 1 }
    return start
  }

  private static func text(_ bytes: ArraySlice<UInt8>) -> String {
    String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
  }
}
