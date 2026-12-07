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
    /// The run's last byte is a line feed, so an offset at its end is the start of the next line.
    var endsLine = false
  }

  /// The old bytes replaced.
  public var range: Range<Int>
  public var replacement: [UInt8]
  /// Ascending by `old.lowerBound`, covering the whole old source except rewritten bytes.
  public var runs: [Run]
  /// The old bytes the edit rewrote as syntax: indentation and list markers. Every other old byte outside `runs` was
  /// text, and a mark that loses any of it cannot be kept.
  var syntax: [Range<Int>]

  /// One piece of a replacement, in the new text's order: old bytes kept as they are, or new bytes.
  enum Piece: Equatable {
    case keep(Range<Int>)
    case insert([UInt8])
    /// Old bytes of syntax (indentation, a marker) that the edit leaves out or writes anew.
    case drop(Range<Int>)
  }

  init(range: Range<Int>, replacement: [UInt8], runs: [Run], syntax: [Range<Int>]) {
    self.range = range
    self.replacement = replacement
    self.runs = runs
    self.syntax = syntax
  }

  /// The edit that rewrites `range` of `source` as `pieces`. Nil when it would change nothing.
  init?(source: [UInt8], range: Range<Int>, pieces: [Piece]) {
    var replacement: [UInt8] = []
    var runs: [Run] = []
    var syntax: [Range<Int>] = []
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
      case .drop(let dropped):
        if !dropped.isEmpty { syntax.append(dropped) }
      }
    }
    guard !source[range].elementsEqual(replacement) else { return nil }
    keep(range.upperBound..<source.count, at: range.lowerBound + replacement.count)
    self.range = range
    self.replacement = replacement
    self.syntax = syntax
    self.runs = runs.sorted { $0.old.lowerBound < $1.old.lowerBound }
    for index in self.runs.indices {
      self.runs[index].endsLine = source[self.runs[index].old.upperBound - 1] == UInt8(ascii: "\n")
    }
  }

  /// The new offset of an old offset. An offset at the end of a run stays at the end of that run, so a caret at the
  /// end of a line stays there; but when the run ends with a line feed and another run starts right there, the offset
  /// is the start of that next line and goes with it, so a caret at the start of a moved block moves with the block.
  /// One that fell in rewritten bytes (indentation, a marker) goes to the start of the next surviving run.
  public func map(_ offset: Int) -> Int {
    for (index, run) in runs.enumerated() {
      if offset < run.old.lowerBound { return run.new }
      if offset < run.old.upperBound { return run.new + offset - run.old.lowerBound }
      if offset == run.old.upperBound {
        let nextStartsHere = index + 1 < runs.count && runs[index + 1].old.lowerBound == offset
        if !(run.endsLine && nextStartsHere) { return run.new + run.old.count }
      }
    }
    return range.lowerBound + replacement.count
  }

  /// Where a mark's text goes: its new range, or nil when the mark cannot be kept. Bytes of it that do not survive may
  /// only be syntax the edit rewrote (indentation, a marker), and between its new ends there may be only its own text
  /// and bytes the edit wrote; text from elsewhere that a swap brought in between, or lost text, drops it.
  func carry(_ old: Range<Int>) -> Range<Int>? {
    guard let new = map(old), !new.isEmpty else { return nil }
    var at = old.lowerBound
    for run in runs where run.old.upperBound > old.lowerBound && run.old.lowerBound < old.upperBound {
      if run.old.lowerBound > at, !isSyntax(at..<run.old.lowerBound) { return nil }
      at = max(at, run.old.upperBound)
    }
    if at < old.upperBound, !isSyntax(at..<old.upperBound) { return nil }
    for run in runs {
      let lower = max(run.new, new.lowerBound)
      let upper = min(run.new + run.old.count, new.upperBound)
      guard lower < upper else { continue }
      let start = run.old.lowerBound + lower - run.new
      if start < old.lowerBound || start + (upper - lower) > old.upperBound { return nil }
    }
    return new
  }

  private func isSyntax(_ bytes: Range<Int>) -> Bool {
    bytes.allSatisfy { byte in syntax.contains { $0.contains(byte) } }
  }

  /// The edit that takes the new text back to `old`, the text this edit was made on: what undoing it does. All the
  /// bytes this edit wrote (spaces, markers, a blank line) are syntax, so they are what the reverse rewrites.
  func reversed(restoring old: [UInt8]) -> OutlineEdit {
    let back = range.lowerBound..<(range.lowerBound + replacement.count)
    let runs = self.runs.map { run in
      Run(old: run.new..<(run.new + run.old.count), new: run.old.lowerBound, endsLine: run.endsLine)
    }.sorted { $0.old.lowerBound < $1.old.lowerBound }
    var syntax: [Range<Int>] = []
    var at = back.lowerBound
    for run in runs where run.old.upperBound > back.lowerBound && run.old.lowerBound < back.upperBound {
      if run.old.lowerBound > at { syntax.append(at..<run.old.lowerBound) }
      at = max(at, run.old.upperBound)
    }
    if at < back.upperBound { syntax.append(at..<back.upperBound) }
    return OutlineEdit(range: back, replacement: Array(old[range]), runs: runs, syntax: syntax)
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
  /// The key applies here but has nowhere to go (the first item, the top level, the edge of the list or document).
  case nothing
  /// Not in a list (indent, outdent), or the caret is in a raw block (indent, outdent).
  case notApplicable
}

extension EditSession {
  /// Works the edit out without applying it. With a selection the key acts on every item or block it touches.
  func outlineEdit(_ command: OutlineCommand) -> OutlineOutcome {
    let isIndenting = command == .indent || command == .outdent
    let span = selection ?? caret..<caret
    // In a raw block (code in a list item, say) Tab and Shift-Tab are text keys.
    if isIndenting, let block = block(containing: caret), block.isRaw, block.source.lowerBound <= span.lowerBound,
      span.upperBound <= block.source.upperBound
    {
      return .notApplicable
    }
    let outline = OutlineSource(bytes)
    let low = outline.lineNumber(of: span.lowerBound)
    // A selection that ends at the start of a line does not touch that line.
    var end = span.upperBound
    if end > span.lowerBound, bytes[end - 1] == UInt8(ascii: "\n") { end -= 1 }
    let high = outline.lineNumber(of: end)
    // In a list the items move, even from inside a code block in one; elsewhere the outermost blocks do.
    if let run = outline.items(fromLine: low, toLine: high, in: document.blocks) {
      switch command {
      case .indent: return outline.indent(run)
      case .outdent: return outline.outdent(run)
      case .moveUp, .moveDown: return outline.move(run, up: command == .moveUp)
      }
    }
    guard let touched = outline.blocks(fromLine: low, toLine: high, in: document.blocks) else {
      return isIndenting && selection == nil ? .notApplicable : .nothing
    }
    if isIndenting {
      // A selection across lists and other blocks has no one list to change level in, but is not text to replace.
      let touchesList = document.blocks[touched].contains { block in
        if case .list = block.kind { return true }
        return false
      }
      return touchesList ? .nothing : .notApplicable
    }
    return outline.moveBlocks(touched, in: document.blocks, up: command == .moveUp)
  }

  /// Applies it as one undo step. The caret and the selection anchor go through `OutlineEdit.map`.
  public mutating func applyOutline(_ command: OutlineCommand) -> OutlineOutcome {
    let outcome = outlineEdit(command)
    guard case .applied(let edit) = outcome else { return outcome }
    let selectionAnchor = selection == nil ? nil : anchor
    replace(
      edit.range, with: String(decoding: edit.replacement, as: UTF8.self), caretAfter: edit.map(caret), kind: .none)
    // Undo and redo, and whoever shows the text, carry marks through the edit's own map.
    undoStack[undoStack.count - 1].outline = edit
    structuralChange = edit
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

/// The item under the caret, the item its list is nested in (none at the top level, or across a block quote), and
/// how many items hold it, itself included, counted inside its innermost block quote.
struct OutlinePlace {
  var item: OutlineItem
  var parent: OutlineItem?
  var level: Int
}

/// Consecutive sibling items a key acts on, and where the first of them sits.
struct OutlineRun {
  var place: OutlinePlace
  var indices: ClosedRange<Int>

  var list: List { place.item.list }
}

/// A list marker on a line.
struct OutlineMarker {
  /// The column of the bullet or the first digit.
  var column: Int
  /// The column the item's text starts at.
  var contentColumn: Int
  /// The bytes of the bullet, or of the number and its delimiter.
  var token: Range<Int>
  /// The number of a numbered item; nil for a bullet.
  var number: Int?
  /// The bullet character, or the delimiter after the number.
  var symbol: UInt8
  /// Nothing follows the marker on its line.
  var isEmpty: Bool

  /// Whether two items can sit in one list: the same bullet character, or numbers with the same delimiter.
  func isSameKind(as other: OutlineMarker) -> Bool {
    (number == nil) == (other.number == nil) && symbol == other.symbol
  }
}

/// A list item as written: its lines, nested items included, and its marker.
struct OutlineEntry {
  var lines: ClosedRange<Int>
  var marker: OutlineMarker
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
    var value: Int?
    if index < line.upperBound, [UInt8(ascii: "-"), UInt8(ascii: "*"), UInt8(ascii: "+")].contains(bytes[index]) {
      index += 1
    } else {
      while index < line.upperBound, index - start < 9, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[index]) {
        index += 1
      }
      guard index > start, index < line.upperBound,
        bytes[index] == UInt8(ascii: ".") || bytes[index] == UInt8(ascii: ")")
      else { return nil }
      value = Int(String(decoding: bytes[start..<index], as: UTF8.self))
      index += 1
    }
    let token = start..<index
    let markerEnd = indent.column + token.count
    var after = index
    var column = markerEnd
    while after < line.upperBound, isIndentation(bytes[after]) {
      column = advance(column, over: bytes[after])
      after += 1
    }
    let isEmpty = after == line.upperBound
    guard isEmpty || after > index else { return nil }
    let contentColumn = isEmpty || column - markerEnd > 4 ? markerEnd + 1 : column
    return OutlineMarker(
      column: indent.column, contentColumn: contentColumn, token: token, number: value, symbol: bytes[index - 1],
      isEmpty: isEmpty)
  }

  /// The lines of an item: its marker line through its last non-blank line, nested items included.
  func lines(of item: ListItem, depth: Int) -> ClosedRange<Int> {
    lines(of: item.range, depth: depth)
  }

  /// The lines of a top-level block, through its last non-blank line.
  func lines(of block: Block) -> ClosedRange<Int> {
    lines(of: block.range, depth: 0)
  }

  private func lines(of range: SourceRange, depth: Int) -> ClosedRange<Int> {
    let first = range.start.line
    var last = min(max(range.end.line, first), lineStarts.count)
    while last > first, isBlank(last, depth: depth) { last -= 1 }
    return first...last
  }

  /// Every item of a list as written. Nil when a marker line cannot be read.
  func entries(of list: List, depth: Int) -> [OutlineEntry]? {
    var result: [OutlineEntry] = []
    for item in list.items {
      guard let marker = marker(item.range.start.line, depth: depth) else { return nil }
      result.append(OutlineEntry(lines: lines(of: item, depth: depth), marker: marker))
    }
    return result.isEmpty ? nil : result
  }

  // MARK: Finding the items

  /// The innermost list item holding a line, walking lists and Markdown block quotes.
  func place(ofLine number: Int, in blocks: [Block]) -> OutlinePlace? {
    chain(ofLine: number, in: blocks).last
  }

  /// Every list item holding a line, outermost first.
  func chain(ofLine number: Int, in blocks: [Block]) -> [OutlinePlace] {
    var result: [OutlinePlace] = []
    collect(ofLine: number, in: blocks, quoteDepth: 0, parent: nil, level: 0, into: &result)
    return result
  }

  private func collect(
    ofLine number: Int, in blocks: [Block], quoteDepth: Int, parent: OutlineItem?, level: Int,
    into result: inout [OutlinePlace]
  ) {
    guard let block = blocks.first(where: { $0.range.start.line <= number && number <= $0.range.end.line }) else {
      return
    }
    switch block.kind {
    case .blockQuote(let children):
      guard isMarkdownQuote(block) else { return }
      // An item does not leave the quote it is in, so a list inside a quote has no parent item here.
      collect(ofLine: number, in: children, quoteDepth: quoteDepth + 1, parent: nil, level: 0, into: &result)
    case .list(let list):
      guard let index = list.items.firstIndex(where: { $0.range.start.line <= number && number <= $0.range.end.line })
      else { return }
      let here = OutlineItem(list: list, index: index, quoteDepth: quoteDepth)
      result.append(OutlinePlace(item: here, parent: parent, level: level + 1))
      collect(
        ofLine: number, in: list.items[index].blocks, quoteDepth: quoteDepth, parent: here, level: level + 1,
        into: &result)
    default:
      return
    }
  }

  /// The sibling items a key acts on when its lines run from `low` to `high`: the outermost items touched in the
  /// deepest list that holds both ends. With both ends in one item, that item alone. Nil when the ends share no list.
  func items(fromLine low: Int, toLine high: Int, in blocks: [Block]) -> OutlineRun? {
    let top = chain(ofLine: low, in: blocks)
    let bottom = chain(ofLine: high, in: blocks)
    var depth = 0
    while depth < top.count, depth < bottom.count, Self.isSameList(top[depth].item, bottom[depth].item) {
      let first = top[depth].item.index
      let last = bottom[depth].item.index
      if first != last { return OutlineRun(place: top[depth], indices: min(first, last)...max(first, last)) }
      depth += 1
    }
    guard depth > 0 else { return nil }
    let place = top[depth - 1]
    return OutlineRun(place: place, indices: place.item.index...place.item.index)
  }

  private static func isSameList(_ one: OutlineItem, _ other: OutlineItem) -> Bool {
    one.quoteDepth == other.quoteDepth && one.list.items.first?.range.start == other.list.items.first?.range.start
  }

  /// The top-level blocks a key acts on when its lines run from `low` to `high`: every block they touch. Nil when
  /// they touch none (a caret on a blank line between blocks).
  func blocks(fromLine low: Int, toLine high: Int, in blocks: [Block]) -> ClosedRange<Int>? {
    guard let first = blocks.firstIndex(where: { $0.range.end.line >= low }),
      let last = blocks.lastIndex(where: { $0.range.start.line <= high }), first <= last
    else { return nil }
    return first...last
  }

  private func isMarkdownQuote(_ block: Block) -> Bool {
    let number = block.range.start.line
    guard number >= 1, number <= lineStarts.count else { return false }
    let offset = lineStarts[number - 1] + max(block.range.start.column - 1, 0)
    return offset < bytes.count && bytes[offset] == UInt8(ascii: ">")
  }

  // MARK: Indent and outdent

  /// Tab: the items become the last children of the sibling above the first of them. They join that sibling's nested
  /// list when the sibling ends with one, and otherwise start a new list of their own kind.
  func indent(_ run: OutlineRun) -> OutlineOutcome {
    let first = run.indices.lowerBound
    guard first > 0 else { return .nothing }
    let depth = run.place.item.quoteDepth
    guard let siblings = entries(of: run.list, depth: depth) else { return .nothing }
    let units = Array(siblings[run.indices])
    let above = siblings[first - 1]
    var changes = OutlineChanges(source: self, depth: depth)
    changes.renumber(Array(siblings[..<first]) + Array(siblings[(run.indices.upperBound + 1)...]), leftOf: siblings)
    var column = above.marker.contentColumn
    if let last = run.list.items[first - 1].blocks.last, case .list(let nested) = last.kind {
      guard let joined = entries(of: nested, depth: depth) else { return .nothing }
      column = joined[0].marker.column
      changes.join(units, to: joined, at: joined.count)
    } else if OutlineChanges.isLazy(siblings) {
      // A new list counts from 1; a lazily numbered one stays lazy, at 1.
      for unit in units where unit.marker.number != nil {
        changes.write(OutlineChanges.token(1, unit.marker.symbol), on: unit)
      }
    } else {
      changes.renumber(units, from: 1)
    }
    // A renumbered sibling whose number changed width has moved its text, and what hangs under it, with it.
    column += changes.widthChange(of: above)
    for unit in units { changes.shift(unit, by: column - unit.marker.column) }
    return finish(changes, units: units, level: run.place.level + 1)
  }

  /// Shift-Tab: the items move out one level, their markers lining up with their parent's, and join the parent's list
  /// after the parent. The siblings that followed them become the last one's children.
  func outdent(_ run: OutlineRun) -> OutlineOutcome {
    guard let parent = run.place.parent else { return .nothing }
    let depth = run.place.item.quoteDepth
    guard let siblings = entries(of: run.list, depth: depth), let outer = entries(of: parent.list, depth: depth)
    else { return .nothing }
    let units = Array(siblings[run.indices])
    let followers = Array(siblings[(run.indices.upperBound + 1)...])
    var changes = OutlineChanges(source: self, depth: depth)
    changes.join(units, to: outer, at: parent.index + 1)
    let parentColumn = outer[parent.index].marker.column
    for unit in units { changes.shift(unit, by: parentColumn - unit.marker.column) }
    changes.renumber(Array(siblings[..<run.indices.lowerBound]), leftOf: siblings)
    let level = run.place.level - 1
    guard !followers.isEmpty else { return finish(changes, units: units, level: level) }
    // The followers must sit at or right of the last item's new content column to be its children.
    let last = units[units.count - 1]
    let contentColumn = last.marker.contentColumn + parentColumn - last.marker.column + changes.widthChange(of: last)
    for follower in followers {
      changes.shift(follower, by: max(contentColumn - follower.marker.column, 0))
    }
    // They continue the item's own nested list when it ends with one of their kind, and otherwise start a new list.
    if let block = run.list.items[run.indices.upperBound].blocks.last, case .list(let nested) = block.kind,
      let children = entries(of: nested, depth: depth), children[0].marker.isSameKind(as: followers[0].marker)
    {
      let all = children + followers
      if let start = children[0].marker.number, !OutlineChanges.isLazy(all) { changes.renumber(all, from: start) }
    } else if !OutlineChanges.isLazy(siblings) {
      changes.renumber(followers, from: 1)
    } else {
      // Still lazy, but at 1: a numbered list can interrupt the item's paragraph only when it starts at 1.
      for follower in followers where follower.marker.number != nil {
        changes.write(OutlineChanges.token(1, follower.marker.symbol), on: follower)
      }
    }
    return finish(changes, units: units, level: level)
  }

  private func finish(_ changes: OutlineChanges, units: [OutlineEntry], level: Int) -> OutlineOutcome {
    guard let edit = changes.edit() else { return .nothing }
    assert(keepsItems(edit, units: units, level: level), "an outline edit broke its list")
    return .applied(edit)
  }

  /// Debug check: after the edit each unit's marker line still starts a list item, at `level`. An empty item is let
  /// off: it cannot interrupt a paragraph, so the parser may read it as text.
  private func keepsItems(_ edit: OutlineEdit, units: [OutlineEntry], level: Int) -> Bool {
    var next = bytes
    next.replaceSubrange(edit.range, with: edit.replacement)
    let source = OutlineSource(next)
    let blocks = Document.parse(String(decoding: next, as: UTF8.self)).blocks
    return units.allSatisfy { unit in
      guard !unit.marker.isEmpty else { return true }
      let line = unit.lines.lowerBound
      guard let found = source.place(ofLine: line, in: blocks) else { return false }
      return found.item.item.range.start.line == line && found.level == level
    }
  }

  // MARK: Moving

  /// Option-Up and Option-Down in a list: the items swap places with the sibling above or below them, each bringing
  /// what is nested in it. A move stops at the edge of its list.
  func move(_ run: OutlineRun, up: Bool) -> OutlineOutcome {
    guard let pair = Self.pair(run.indices, count: run.list.items.count, up: up) else { return .nothing }
    let depth = run.place.item.quoteDepth
    guard let siblings = entries(of: run.list, depth: depth) else { return .nothing }
    var changes = OutlineChanges(source: self, depth: depth)
    if let start = siblings[0].marker.number, !OutlineChanges.isLazy(siblings) {
      changes.renumber(Self.swapped(siblings, pair.above, pair.below), from: start)
    }
    let expected = Self.swapped(run.list.items.map { $0.blocks.map(Self.shape) }, pair.above, pair.below)
    let top = pair.above.lowerBound
    let line = siblings[top].lines.lowerBound
    let above = siblings[pair.above.lowerBound].lines.lowerBound...siblings[pair.above.upperBound].lines.upperBound
    let below = siblings[pair.below.lowerBound].lines.lowerBound...siblings[pair.below.upperBound].lines.upperBound
    let level = run.place.level
    return swap(above, below, changes: changes) { next, document in
      guard let found = next.place(ofLine: line, in: document.blocks) else { return false }
      return found.level == level && found.item.index == top
        && found.item.list.items.map { $0.blocks.map(Self.shape) } == expected
    }
  }

  /// Option-Up and Option-Down outside a list: the outermost blocks under the caret or selection swap places with
  /// the block above or below. Front matter is not one of the document's blocks, so nothing moves past it.
  func moveBlocks(_ run: ClosedRange<Int>, in blocks: [Block], up: Bool) -> OutlineOutcome {
    guard let pair = Self.pair(run, count: blocks.count, up: up) else { return .nothing }
    let expected = Self.swapped(blocks.map(Self.shape), pair.above, pair.below)
    let above = lines(of: blocks[pair.above.lowerBound]).lowerBound
      ... lines(of: blocks[pair.above.upperBound]).upperBound
    let below = lines(of: blocks[pair.below.lowerBound]).lowerBound
      ... lines(of: blocks[pair.below.upperBound]).upperBound
    return swap(above, below, changes: OutlineChanges(source: self, depth: 0)) { _, document in
      document.blocks.map(Self.shape) == expected
    }
  }

  /// The two stretches a move swaps, upper one first: the run and the one item or block next to it. Nil at the edge.
  private static func pair(_ run: ClosedRange<Int>, count: Int, up: Bool) -> (
    above: ClosedRange<Int>, below: ClosedRange<Int>
  )? {
    if up {
      guard run.lowerBound > 0 else { return nil }
      return ((run.lowerBound - 1)...(run.lowerBound - 1), run)
    }
    guard run.upperBound + 1 < count else { return nil }
    return (run, (run.upperBound + 1)...(run.upperBound + 1))
  }

  /// The elements with two neighbouring stretches swapped.
  private static func swapped<Element>(_ elements: [Element], _ above: ClosedRange<Int>, _ below: ClosedRange<Int>)
    -> [Element]
  {
    Array(elements[..<above.lowerBound]) + Array(elements[below]) + Array(elements[above])
      + Array(elements[(below.upperBound + 1)...])
  }

  /// Swaps the bytes of two units, each from the start of its first line to the end of its last, with `changes`
  /// applied; what lies between them stays where it is, so the end of the file keeps its final newline or lack of
  /// one. When `keeps` finds the parser reads the result as other blocks, it tries once more with a blank line
  /// between the units, and otherwise does nothing.
  private func swap(
    _ above: ClosedRange<Int>, _ below: ClosedRange<Int>, changes: OutlineChanges,
    keeps: (OutlineSource, Document) -> Bool
  ) -> OutlineOutcome {
    guard above.upperBound < below.lowerBound else { return .nothing }
    let first = line(above.lowerBound).lowerBound..<line(above.upperBound).upperBound
    let second = line(below.lowerBound).lowerBound..<line(below.upperBound).upperBound
    let between = first.upperBound..<second.lowerBound
    let changed = changes.changedLines
    let start = min(first.lowerBound, changed.first.map { line($0).lowerBound } ?? first.lowerBound)
    let end = max(second.upperBound, changed.last.map { line($0).upperBound } ?? second.upperBound)
    // Units on adjacent lines have only a line ending between them, and may get a blank line.
    let adjacent = bytes[between].filter { $0 == UInt8(ascii: "\n") }.count == 1
    for widened in adjacent ? [false, true] : [false] {
      var pieces = changes.pieces(over: start..<first.lowerBound) + changes.pieces(over: second)
      pieces += changes.pieces(over: between)
      if widened {
        pieces.append(.insert(blankLine(at: below.lowerBound, depth: changes.depth) + Array(bytes[between])))
      }
      pieces += changes.pieces(over: first) + changes.pieces(over: second.upperBound..<end)
      guard let edit = OutlineEdit(source: bytes, range: start..<end, pieces: pieces) else { return .nothing }
      var next = bytes
      next.replaceSubrange(edit.range, with: edit.replacement)
      if keeps(OutlineSource(next), Document.parse(String(decoding: next, as: UTF8.self))) { return .applied(edit) }
    }
    return .nothing
  }

  /// A blank line that stays inside the block quotes around a line: their markers, without trailing spaces.
  private func blankLine(at number: Int, depth: Int) -> [UInt8] {
    var markers = Array(bytes[line(number).lowerBound..<afterQuotes(number, depth: depth)])
    while let last = markers.last, isIndentation(last) { markers.removeLast() }
    return markers
  }

  /// What kind of block this is, to tell whether a move made the parser read the text as other blocks.
  static func shape(_ block: Block) -> String {
    switch block.kind {
    case .heading(let heading): "heading \(heading.level)"
    case .paragraph: "paragraph"
    case .blockQuote(let children): "quote \(children.count)"
    case .alert(let alert): "alert \(alert.blocks.count)"
    case .list(let list): "\(list.kind == .bullet ? "bullet" : "numbered") list \(list.items.count)"
    case .codeBlock: "code"
    case .table: "table"
    case .footnoteDefinition: "footnote"
    case .details: "details"
    case .division: "division"
    case .plain: "plain"
    case .thematicBreak: "rule"
    }
  }

  func isIndentation(_ byte: UInt8) -> Bool { byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") }

  func advance(_ column: Int, over byte: UInt8) -> Int {
    byte == UInt8(ascii: "\t") ? column + 4 - column % 4 : column + 1
  }
}

/// The line changes one structural edit is made of: columns to move each line's text by, and new marker tokens.
/// Changes to the same line add up, so an item can move with its parent and be renumbered in one edit.
struct OutlineChanges {
  let source: OutlineSource
  let depth: Int
  var shifts: [Int: Int] = [:]
  var tokens: [Int: [UInt8]] = [:]

  init(source: OutlineSource, depth: Int) {
    self.source = source
    self.depth = depth
  }

  static func token(_ number: Int, _ delimiter: UInt8) -> [UInt8] { Array(String(number).utf8) + [delimiter] }

  /// An ordered list of two or more items that all carry the same number.
  static func isLazy(_ list: [OutlineEntry]) -> Bool {
    guard list.count >= 2, let first = list[0].marker.number else { return false }
    return list.allSatisfy { $0.marker.number == first }
  }

  /// Rule 1: every non-blank line of the item moves by `delta` columns.
  mutating func shift(_ entry: OutlineEntry, by delta: Int) {
    shift(entry.lines, by: delta)
  }

  private mutating func shift(_ lines: ClosedRange<Int>, by delta: Int) {
    guard delta != 0 else { return }
    for number in lines where !source.isBlank(number, depth: depth) { shifts[number, default: 0] += delta }
  }

  /// Gives the item a new marker token. When its width changes, the item's other lines move with its text.
  mutating func write(_ token: [UInt8], on entry: OutlineEntry) {
    guard !source.bytes[entry.marker.token].elementsEqual(token) else { return }
    tokens[entry.lines.lowerBound] = token
    let delta = token.count - entry.marker.token.count
    guard entry.lines.count > 1 else { return }
    shift((entry.lines.lowerBound + 1)...entry.lines.upperBound, by: delta)
  }

  /// How far a token written on the item moved its text.
  func widthChange(of entry: OutlineEntry) -> Int {
    tokens[entry.lines.lowerBound].map { $0.count - entry.marker.token.count } ?? 0
  }

  /// Rule 3: the numbered items count up from `start`, each keeping its delimiter.
  mutating func renumber(_ entries: [OutlineEntry], from start: Int) {
    for (offset, entry) in entries.enumerated() where entry.marker.number != nil {
      write(Self.token(start + offset, entry.marker.symbol), on: entry)
    }
  }

  /// Rule 3 for a list that lost items: what is left counts up from the list's first number, unless the list was
  /// lazily numbered.
  mutating func renumber(_ rest: [OutlineEntry], leftOf list: [OutlineEntry]) {
    guard let start = list.first?.marker.number, !Self.isLazy(list) else { return }
    renumber(rest, from: start)
  }

  /// Rule 2: the items join `list` at `position` and take its marker: its bullet character, or its delimiter and
  /// the numbers their places give them, the list being renumbered around them. A lazily numbered list gives them
  /// its number.
  mutating func join(_ joining: [OutlineEntry], to list: [OutlineEntry], at position: Int) {
    let first = list[0].marker
    guard let start = first.number else {
      for entry in joining { write([first.symbol], on: entry) }
      return
    }
    if Self.isLazy(list) {
      for entry in joining { write(Self.token(start, first.symbol), on: entry) }
      return
    }
    // Counted as numbered items with the list's delimiter; their old tokens' bytes are what get replaced.
    let numbered = joining.map { entry -> OutlineEntry in
      var numbered = entry
      numbered.marker.number = start
      numbered.marker.symbol = first.symbol
      return numbered
    }
    var all = list
    all.insert(contentsOf: numbered, at: position)
    renumber(all, from: start)
  }

  /// The lines these changes rewrite, in order.
  var changedLines: [Int] {
    Set(shifts.keys).union(tokens.keys).sorted().filter { number in
      tokens[number] != nil || newColumn(number) != source.indentation(number, depth: depth).column
    }
  }

  private func newColumn(_ number: Int) -> Int {
    max(source.indentation(number, depth: depth).column + (shifts[number] ?? 0), 0)
  }

  /// The edit these changes make. Nil when they change nothing.
  func edit() -> OutlineEdit? {
    let lines = changedLines
    guard let first = lines.first, let last = lines.last else { return nil }
    let range = source.line(first).lowerBound..<source.line(last).upperBound
    return OutlineEdit(source: source.bytes, range: range, pieces: pieces(over: range))
  }

  /// The pieces that write `region` of the source with these changes applied to the lines inside it.
  func pieces(over region: Range<Int>) -> [OutlineEdit.Piece] {
    guard !region.isEmpty else { return [] }
    var pieces: [OutlineEdit.Piece] = []
    var cursor = region.lowerBound
    for number in changedLines {
      let line = source.line(number)
      guard line.lowerBound >= region.lowerBound, line.upperBound <= region.upperBound else { continue }
      let indent = source.indentation(number, depth: depth)
      let target = newColumn(number)
      if target != indent.column {
        // Spaces are added or removed just before the text. Tabs before the new column are kept; a tab that reaches
        // past it is removed and the spaces still needed are added.
        var kept = indent.bytes.lowerBound
        var keptColumn = 0
        while kept < indent.bytes.upperBound {
          let next = source.advance(keptColumn, over: source.bytes[kept])
          guard next <= target else { break }
          keptColumn = next
          kept += 1
        }
        pieces.append(.keep(cursor..<kept))
        pieces.append(.drop(kept..<indent.bytes.upperBound))
        pieces.append(.insert([UInt8](repeating: UInt8(ascii: " "), count: target - keptColumn)))
        cursor = indent.bytes.upperBound
      }
      if let token = tokens[number], let marker = source.marker(number, depth: depth) {
        pieces.append(.keep(cursor..<marker.token.lowerBound))
        pieces.append(.drop(marker.token))
        pieces.append(.insert(token))
        cursor = marker.token.upperBound
      }
    }
    pieces.append(.keep(cursor..<region.upperBound))
    return pieces
  }
}
