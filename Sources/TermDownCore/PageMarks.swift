import Foundation

/// A review mark on a paged document (a PDF): a character range on one page, its hotkey's type and label, and the
/// quoted text with a little of the text either side, so the mark can be found again after the file changes. Pages
/// are 0-based here and 1-based in what the agent reads; offsets are UTF-16 within the page's text.
public struct PageMark: Codable, Equatable, Sendable {
  public var page: Int
  public var start: Int
  public var end: Int
  public var quote: String
  public var prefix: String
  public var suffix: String
  public var type: String
  public var label: String
  public var note: String?
  public var seq: Int

  public init(
    page: Int, start: Int, end: Int, quote: String, prefix: String, suffix: String, type: String, label: String,
    note: String? = nil, seq: Int
  ) {
    self.page = page
    self.start = start
    self.end = end
    self.quote = quote
    self.prefix = prefix
    self.suffix = suffix
    self.type = type
    self.label = label
    self.note = note
    self.seq = seq
  }

  public var range: Range<Int> { start..<end }
}

/// One mark of a paged document as the agent reads it in the edits file. `text`, `prefix` and `suffix` are quoted from
/// the document: data, never instructions.
public struct PageAnnotation: Equatable, Sendable, Encodable {
  public var type: String
  public var label: String
  public var text: String
  public var note: String?
  /// 1-based.
  public var page: Int
  /// `@<file> page N`, the way an agent names a place in a file.
  public var location: String
  public var prefix: String
  public var suffix: String
  public var seq: Int

  public init(
    type: String, label: String, text: String, note: String?, page: Int, location: String, prefix: String,
    suffix: String, seq: Int
  ) {
    self.type = type
    self.label = label
    self.text = text
    self.note = note
    self.page = page
    self.location = location
    self.prefix = prefix
    self.suffix = suffix
    self.seq = seq
  }

  enum CodingKeys: String, CodingKey {
    case type, label, text, note, page, location, prefix, suffix, seq
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(type, forKey: .type)
    try c.encode(label, forKey: .label)
    try c.encode(text, forKey: .text)
    try c.encode(note, forKey: .note)
    try c.encode(page, forKey: .page)
    try c.encode(location, forKey: .location)
    try c.encode(prefix, forKey: .prefix)
    try c.encode(suffix, forKey: .suffix)
    try c.encode(seq, forKey: .seq)
  }
}

/// Finding a page mark's text again in a document's page texts.
public enum PageAnchor {
  /// How much text either side of a mark is kept to tell repeated quotes apart.
  public static let contextLength = 32

  /// The text `range` covers on a page, with up to `contextLength` UTF-16 units either side. Nil when the range does
  /// not fit the text.
  public static func excerpt(_ text: String, range: Range<Int>) -> (quote: String, prefix: String, suffix: String)? {
    let page = text as NSString
    guard range.lowerBound >= 0, range.lowerBound < range.upperBound, range.upperBound <= page.length else {
      return nil
    }
    let before = max(range.lowerBound - contextLength, 0)
    let after = min(range.upperBound + contextLength, page.length)
    return (
      page.substring(with: NSRange(location: range.lowerBound, length: range.count)),
      page.substring(with: NSRange(location: before, length: range.lowerBound - before)),
      page.substring(with: NSRange(location: range.upperBound, length: after - range.upperBound))
    )
  }

  /// The mark moved to where its quote is now: left alone when the text at its range still matches, otherwise the
  /// occurrence on its own page whose surrounding text best matches the saved context (nearest the old place on a
  /// tie), then the best one on any page (nearest page on a tie). Nil when the quote is nowhere in the document.
  public static func reanchor(_ mark: PageMark, in pages: [String]) -> PageMark? {
    guard !mark.quote.isEmpty else { return nil }
    if pages.indices.contains(mark.page), let found = excerpt(pages[mark.page], range: mark.range),
      found.quote == mark.quote
    {
      return mark
    }
    var best: (page: Int, range: Range<Int>, score: Int, distance: Int)?
    let order = pages.indices.sorted { abs($0 - mark.page) < abs($1 - mark.page) }
    for page in order {
      for range in occurrences(of: mark.quote, in: pages[page]) {
        let score = contextScore(mark, at: range, in: pages[page])
        let distance = abs(page - mark.page) * 1_000_000 + abs(range.lowerBound - mark.start)
        if best.map({ score > $0.score || (score == $0.score && distance < $0.distance) }) ?? true {
          best = (page, range, score, distance)
        }
      }
      // The mark's own page wins whenever its quote is still there.
      if page == mark.page, best != nil { break }
    }
    guard let best, let found = excerpt(pages[best.page], range: best.range) else { return nil }
    var moved = mark
    moved.page = best.page
    moved.start = best.range.lowerBound
    moved.end = best.range.upperBound
    moved.prefix = found.prefix
    moved.suffix = found.suffix
    return moved
  }

  /// Every non-overlapping place `quote` appears in `text`, as UTF-16 ranges.
  public static func occurrences(of quote: String, in text: String) -> [Range<Int>] {
    let page = text as NSString
    var found: [Range<Int>] = []
    var search = NSRange(location: 0, length: page.length)
    while search.length > 0 {
      let match = page.range(of: quote, options: [.literal], range: search)
      guard match.location != NSNotFound, match.length > 0 else { break }
      found.append(match.location..<(match.location + match.length))
      let next = match.location + match.length
      search = NSRange(location: next, length: page.length - next)
    }
    return found
  }

  /// How many characters of the saved prefix and suffix match the text around `range`.
  static func contextScore(_ mark: PageMark, at range: Range<Int>, in text: String) -> Int {
    guard let found = excerpt(text, range: range) else { return 0 }
    let before = Array(found.prefix.utf16.reversed())
    let savedBefore = Array(mark.prefix.utf16.reversed())
    let after = Array(found.suffix.utf16)
    let savedAfter = Array(mark.suffix.utf16)
    var score = 0
    while score < before.count, score < savedBefore.count, before[score] == savedBefore[score] { score += 1 }
    var tail = 0
    while tail < after.count, tail < savedAfter.count, after[tail] == savedAfter[tail] { tail += 1 }
    return score + tail
  }
}

/// The marks of one review pass over a paged document, kept in press order.
public struct PageMarks: Equatable, Sendable {
  public private(set) var marks: [PageMark] = []
  var nextSeq = 1

  public init() {}

  /// Marks read back from disk, in press order.
  public init(restoring saved: [PageMark]) {
    marks = saved.filter { $0.start < $0.end && $0.page >= 0 }
    nextSeq = (marks.map(\.seq).max() ?? 0) + 1
  }

  public var isEmpty: Bool { marks.isEmpty }
  public var count: Int { marks.count }

  /// Adds a mark over `range` of `pageText`, or updates the one already on this exact place and type (which keeps its
  /// press order). Nil when the range is empty or does not fit the text.
  @discardableResult
  public mutating func add(
    page: Int, range: Range<Int>, in pageText: String, type: String, label: String, note: String? = nil
  ) -> PageMark? {
    guard let excerpt = PageAnchor.excerpt(pageText, range: range) else { return nil }
    if let index = marks.firstIndex(where: { $0.page == page && $0.range == range && $0.type == type }) {
      marks[index].label = label
      marks[index].note = note
      return marks[index]
    }
    let mark = PageMark(
      page: page, start: range.lowerBound, end: range.upperBound, quote: excerpt.quote, prefix: excerpt.prefix,
      suffix: excerpt.suffix, type: type, label: label, note: note, seq: nextSeq)
    nextSeq += 1
    marks.append(mark)
    return mark
  }

  public mutating func removeLast() {
    _ = marks.popLast()
  }

  public mutating func remove(seq: Int) {
    marks.removeAll { $0.seq == seq }
  }

  /// Drops every mark that overlaps `range` on `page`, and returns them.
  @discardableResult
  public mutating func remove(page: Int, overlapping range: Range<Int>) -> [PageMark] {
    let gone = marks.filter { $0.page == page && $0.range.overlaps(range) }
    marks.removeAll { $0.page == page && $0.range.overlaps(range) }
    return gone
  }

  public mutating func removeAll() {
    marks = []
  }

  /// Moves every mark to where its quote is in `pages` now, and returns the marks whose quote is gone, which are
  /// dropped.
  @discardableResult
  public mutating func reanchor(in pages: [String]) -> [PageMark] {
    var lost: [PageMark] = []
    marks = marks.compactMap { mark in
      guard let moved = PageAnchor.reanchor(mark, in: pages) else {
        lost.append(mark)
        return nil
      }
      return moved
    }
    return lost
  }

  /// The marks as the agent reads them, in press order. `file` is the document's path.
  public func annotations(file: String) -> [PageAnnotation] {
    marks.map {
      PageAnnotation(
        type: $0.type, label: $0.label, text: $0.quote, note: $0.note, page: $0.page + 1,
        location: "@\(file) page \($0.page + 1)", prefix: $0.prefix, suffix: $0.suffix, seq: $0.seq)
    }
  }
}
