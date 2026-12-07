import TermDownDocument

/// A key that changes the outline while editing: indent or outdent a list item, or move an item or a block.
public enum OutlineCommand: Sendable {
  case indent, outdent, moveUp, moveDown
}

/// One structural edit: a single replacement, and where the old bytes went.
public struct OutlineEdit: Equatable, Sendable {
  public struct Run: Equatable, Sendable {
    /// Bytes of the old source that survive unchanged.
    public var old: Range<Int>
    /// Where that run starts in the new source.
    public var new: Int
  }

  /// The old bytes replaced.
  public var range: Range<Int>
  public var replacement: [UInt8]
  /// Ascending by `old.lowerBound`, covering the whole old source except rewritten bytes.
  public var runs: [Run]

  /// One piece of a replacement, in the new text's order: old bytes kept as they are, or new bytes.
  enum Piece: Equatable {
    case keep(Range<Int>)
    case insert([UInt8])
  }

  /// The edit that rewrites `range` of `source` as `pieces`. Nil when it would change nothing.
  init?(source: [UInt8], range: Range<Int>, pieces: [Piece]) {
    var replacement: [UInt8] = []
    var runs: [Run] = []
    func keep(_ kept: Range<Int>, at position: Int) {
      guard !kept.isEmpty else { return }
      if let last = runs.last, last.old.upperBound == kept.lowerBound, last.new + last.old.count == position {
        runs[runs.count - 1].old = last.old.lowerBound..<kept.upperBound
      } else {
        runs.append(Run(old: kept, new: position))
      }
    }
    keep(0..<range.lowerBound, at: 0)
    for piece in pieces {
      switch piece {
      case .keep(let kept):
        keep(kept, at: range.lowerBound + replacement.count)
        replacement += source[kept]
      case .insert(let inserted):
        replacement += inserted
      }
    }
    guard !source[range].elementsEqual(replacement) else { return nil }
    keep(range.upperBound..<source.count, at: range.lowerBound + replacement.count)
    self.range = range
    self.replacement = replacement
    self.runs = runs.sorted { $0.old.lowerBound < $1.old.lowerBound }
  }

  /// The new offset of an old offset. An offset at the end of a run stays at the end of that run, so a caret at the
  /// end of a line stays there. One that fell in rewritten bytes (indentation, a marker) goes to the start of the
  /// next surviving run.
  public func map(_ offset: Int) -> Int {
    for run in runs {
      if offset < run.old.lowerBound { return run.new }
      if offset <= run.old.upperBound { return run.new + offset - run.old.lowerBound }
    }
    return range.lowerBound + replacement.count
  }

  /// The new range of an old range: from its first surviving byte to its last. Nil when no byte of it survives, or
  /// when its first and last surviving bytes end up out of order.
  public func map(_ range: Range<Int>) -> Range<Int>? {
    guard !range.isEmpty else {
      let position = map(range.lowerBound)
      return position..<position
    }
    var first: Int?
    var last: Int?
    for run in runs {
      let lower = max(run.old.lowerBound, range.lowerBound)
      let upper = min(run.old.upperBound, range.upperBound)
      guard lower < upper else { continue }
      if first == nil { first = run.new + lower - run.old.lowerBound }
      last = run.new + upper - run.old.lowerBound
    }
    guard let first, let last, first < last else { return nil }
    return first..<last
  }
}

public enum OutlineOutcome: Equatable, Sendable {
  case applied(OutlineEdit)
  /// The key applies here but has nowhere to go (the first item, the top level, the edge of the list).
  case nothing
  /// Not in a list (indent, outdent), or the caret is in a raw block (indent, outdent).
  case notApplicable
}

extension EditSession {
  /// Works the edit out without applying it.
  func outlineEdit(_ command: OutlineCommand) -> OutlineOutcome {
    switch command {
    case .indent, .outdent:
      if block(containing: caret)?.isRaw == true { return .notApplicable }
      let outline = OutlineSource(bytes)
      guard let place = outline.place(ofLine: outline.lineNumber(of: caret), in: document.blocks) else {
        return .notApplicable
      }
      return command == .indent ? outline.indent(place) : outline.outdent(place)
    case .moveUp, .moveDown:
      return .notApplicable
    }
  }

  /// Applies it as one undo step. The caret and the selection anchor go through `OutlineEdit.map`.
  public mutating func applyOutline(_ command: OutlineCommand) -> OutlineOutcome {
    let outcome = outlineEdit(command)
    guard case .applied(let edit) = outcome else { return outcome }
    let selectionAnchor = selection == nil ? nil : anchor
    replace(
      edit.range, with: String(decoding: edit.replacement, as: UTF8.self), caretAfter: edit.map(caret), kind: .none)
    if let selectionAnchor {
      let caretAfter = caret
      move(to: edit.map(selectionAnchor), extend: false)
      move(to: caretAfter, extend: true)
    }
    return outcome
  }
}

/// A list item an outline key acts on: its list, where it sits in it, and how many block quotes hold the list.
struct OutlineItem {
  var list: List
  var index: Int
  var quoteDepth: Int

  var item: ListItem { list.items[index] }
}

/// The item under the caret, and the item its list is nested in (none at the top level, or across a block quote).
struct OutlinePlace {
  var item: OutlineItem
  var parent: OutlineItem?
}

/// A list marker on a line: the column of its bullet or first digit, and the column its text starts at.
struct OutlineMarker {
  var column: Int
  var contentColumn: Int
}

/// The source split into lines, with the questions an outline edit asks of them. Lines are 1-based like
/// `SourcePosition`; columns are counted after the block quote markers that hold the list, a tab reaching the next
/// multiple of 4.
struct OutlineSource {
  let bytes: [UInt8]
  let lineStarts: [Int]

  init(_ bytes: [UInt8]) {
    self.bytes = bytes
    var starts = [0]
    for (index, byte) in bytes.enumerated() where byte == UInt8(ascii: "\n") { starts.append(index + 1) }
    lineStarts = starts
  }

  /// A line's bytes, without its line ending.
  func line(_ number: Int) -> Range<Int> {
    let start = lineStarts[number - 1]
    var end = number < lineStarts.count ? lineStarts[number] - 1 : bytes.count
    if end > start, bytes[end - 1] == UInt8(ascii: "\r") { end -= 1 }
    return start..<end
  }

  func lineNumber(of offset: Int) -> Int {
    var low = 0
    var high = lineStarts.count - 1
    while low < high {
      let middle = (low + high + 1) / 2
      if lineStarts[middle] <= offset { low = middle } else { high = middle - 1 }
    }
    return low + 1
  }

  /// Where a line's text starts once `depth` block quote markers are passed. A lazy line with fewer markers starts
  /// after the ones it has.
  func afterQuotes(_ number: Int, depth: Int) -> Int {
    let line = self.line(number)
    guard depth > 0 else { return line.lowerBound }
    let quotes = LinePrefix(bytes[line]).quotes
    guard !quotes.isEmpty else { return line.lowerBound }
    return line.lowerBound + quotes[min(depth, quotes.count) - 1].upperBound
  }

  /// The spaces and tabs after the quote markers: their bytes, and the column the line's text starts at.
  func indentation(_ number: Int, depth: Int) -> (bytes: Range<Int>, column: Int) {
    let line = self.line(number)
    let start = afterQuotes(number, depth: depth)
    var end = start
    var column = 0
    while end < line.upperBound, isIndentation(bytes[end]) {
      column = advance(column, over: bytes[end])
      end += 1
    }
    return (start..<end, column)
  }

  func isBlank(_ number: Int, depth: Int) -> Bool {
    indentation(number, depth: depth).bytes.upperBound == line(number).upperBound
  }

  /// The list marker a line's text starts with, if any. The text starts after the spaces that follow the marker,
  /// or one column after it when there are more than four or none before the line's end.
  func marker(_ number: Int, depth: Int) -> OutlineMarker? {
    let line = self.line(number)
    let indent = indentation(number, depth: depth)
    let start = indent.bytes.upperBound
    var index = start
    if index < line.upperBound, [UInt8(ascii: "-"), UInt8(ascii: "*"), UInt8(ascii: "+")].contains(bytes[index]) {
      index += 1
    } else {
      while index < line.upperBound, index - start < 9, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[index]) {
        index += 1
      }
      guard index > start, index < line.upperBound,
        bytes[index] == UInt8(ascii: ".") || bytes[index] == UInt8(ascii: ")")
      else { return nil }
      index += 1
    }
    let markerEnd = indent.column + (index - start)
    var after = index
    var column = markerEnd
    while after < line.upperBound, isIndentation(bytes[after]) {
      column = advance(column, over: bytes[after])
      after += 1
    }
    if after == line.upperBound { return OutlineMarker(column: indent.column, contentColumn: markerEnd + 1) }
    guard after > index else { return nil }
    return OutlineMarker(column: indent.column, contentColumn: column - markerEnd > 4 ? markerEnd + 1 : column)
  }

  /// The lines of an item: its marker line through its last non-blank line, nested items included.
  func lines(of item: OutlineItem) -> ClosedRange<Int> {
    let first = item.item.range.start.line
    var last = min(max(item.item.range.end.line, first), lineStarts.count)
    while last > first, isBlank(last, depth: item.quoteDepth) { last -= 1 }
    return first...last
  }

  // MARK: Finding the item

  /// The innermost list item holding a line, walking lists and Markdown block quotes.
  func place(ofLine number: Int, in blocks: [Block]) -> OutlinePlace? {
    place(ofLine: number, in: blocks, quoteDepth: 0, parent: nil)
  }

  private func place(ofLine number: Int, in blocks: [Block], quoteDepth: Int, parent: OutlineItem?) -> OutlinePlace? {
    guard let block = blocks.first(where: { $0.range.start.line <= number && number <= $0.range.end.line }) else {
      return nil
    }
    switch block.kind {
    case .blockQuote(let children):
      guard isMarkdownQuote(block) else { return nil }
      // An item does not leave the quote it is in, so a list inside a quote has no parent item here.
      return place(ofLine: number, in: children, quoteDepth: quoteDepth + 1, parent: nil)
    case .list(let list):
      guard let index = list.items.firstIndex(where: { $0.range.start.line <= number && number <= $0.range.end.line })
      else { return nil }
      let here = OutlineItem(list: list, index: index, quoteDepth: quoteDepth)
      return place(ofLine: number, in: list.items[index].blocks, quoteDepth: quoteDepth, parent: here)
        ?? OutlinePlace(item: here, parent: parent)
    default:
      return nil
    }
  }

  private func isMarkdownQuote(_ block: Block) -> Bool {
    let number = block.range.start.line
    guard number >= 1, number <= lineStarts.count else { return false }
    let offset = lineStarts[number - 1] + max(block.range.start.column - 1, 0)
    return offset < bytes.count && bytes[offset] == UInt8(ascii: ">")
  }

  // MARK: Indent and outdent

  /// Tab: the item becomes the last child of the sibling above it.
  func indent(_ place: OutlinePlace) -> OutlineOutcome {
    let item = place.item
    guard item.index > 0 else { return .nothing }
    let depth = item.quoteDepth
    let sibling = item.list.items[item.index - 1]
    guard let own = marker(item.item.range.start.line, depth: depth),
      let above = marker(sibling.range.start.line, depth: depth)
    else { return .nothing }
    var column = above.contentColumn
    if let last = sibling.blocks.last, case .list(let nested) = last.kind, let first = nested.items.first,
      let nestedMarker = marker(first.range.start.line, depth: depth)
    {
      column = nestedMarker.column
    }
    return shift(lines(of: item), depth: depth, by: column - own.column)
  }

  /// Shift-Tab: the item moves out one level, its marker lining up with its parent's.
  func outdent(_ place: OutlinePlace) -> OutlineOutcome {
    guard let parent = place.parent else { return .nothing }
    let item = place.item
    let depth = item.quoteDepth
    guard let own = marker(item.item.range.start.line, depth: depth),
      let outer = marker(parent.item.range.start.line, depth: depth)
    else { return .nothing }
    return shift(lines(of: item), depth: depth, by: outer.column - own.column)
  }

  /// Moves the text of every non-blank line by `delta` columns, adding or removing spaces just before it. Tabs before
  /// the new column are kept; a tab that reaches past it is removed and the spaces still needed are added.
  func shift(_ lines: ClosedRange<Int>, depth: Int, by delta: Int) -> OutlineOutcome {
    var pieces: [OutlineEdit.Piece] = []
    var first: Int?
    var cursor = 0
    var last = 0
    for number in lines where !isBlank(number, depth: depth) {
      let indent = indentation(number, depth: depth)
      let target = max(indent.column + delta, 0)
      guard target != indent.column else { continue }
      var kept = indent.bytes.lowerBound
      var keptColumn = 0
      while kept < indent.bytes.upperBound {
        let next = advance(keptColumn, over: bytes[kept])
        guard next <= target else { break }
        keptColumn = next
        kept += 1
      }
      let line = self.line(number)
      if first == nil {
        first = line.lowerBound
        cursor = line.lowerBound
      }
      pieces.append(.keep(cursor..<kept))
      pieces.append(.insert([UInt8](repeating: UInt8(ascii: " "), count: target - keptColumn)))
      cursor = indent.bytes.upperBound
      last = line.upperBound
    }
    guard let first else { return .nothing }
    pieces.append(.keep(cursor..<last))
    guard let edit = OutlineEdit(source: bytes, range: first..<last, pieces: pieces) else { return .nothing }
    return .applied(edit)
  }

  private func isIndentation(_ byte: UInt8) -> Bool { byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") }

  private func advance(_ column: Int, over byte: UInt8) -> Int {
    byte == UInt8(ascii: "\t") ? column + 4 - column % 4 : column + 1
  }
}
