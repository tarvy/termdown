import Foundation

/// Ticks or clears one task item's box in the Markdown source. Exactly one byte changes, the box's mark (`[ ]` to
/// `[x]`, `[x]` or `[X]` to `[ ]`), so line endings, a missing final newline and every other byte stay as they were.
public struct TaskToggle: Hashable, Sendable {
  /// Where the box's `[` is: line and byte column, both from 1.
  public var box: SourcePosition
  /// The box's line as the preview showed it, without its line ending.
  public var line: [UInt8]

  /// The toggle for the box at `box` in `source` (the text the preview showed), or nil when no box is there.
  public init?(source: [UInt8], box: SourcePosition) {
    guard let range = Self.lineRange(box.line, in: source), Self.mark(at: box.column, in: source[range]) != nil else {
      return nil
    }
    self.box = box
    self.line = Array(source[range])
  }

  /// `disk` with the box flipped, or nil when it must be left alone. When `disk` is not the text the preview showed
  /// (`shown`), someone changed the file since: the box's line must still read the same, and still hold a task item's
  /// box once the file is parsed again; otherwise the toggle would land on text the person never saw.
  public func apply(to disk: [UInt8], shown: [UInt8]) -> [UInt8]? {
    guard let range = Self.lineRange(box.line, in: disk), let mark = Self.mark(at: box.column, in: disk[range]) else {
      return nil
    }
    if disk != shown {
      guard disk[range].elementsEqual(line), let text = String(bytes: disk, encoding: .utf8),
        Document.parse(text).taskBoxes.contains(box)
      else { return nil }
    }
    var result = disk
    result[range.lowerBound + box.column] = mark == UInt8(ascii: " ") ? UInt8(ascii: "x") : UInt8(ascii: " ")
    return result
  }

  /// The bytes of line `number` (from 1), without its `\n` or `\r\n`.
  static func lineRange(_ number: Int, in bytes: [UInt8]) -> Range<Int>? {
    guard number >= 1 else { return nil }
    var start = 0
    var line = 1
    while line < number {
      guard let newline = bytes[start...].firstIndex(of: UInt8(ascii: "\n")) else { return nil }
      start = newline + 1
      line += 1
    }
    var end = bytes[start...].firstIndex(of: UInt8(ascii: "\n")) ?? bytes.count
    if end > start, bytes[end - 1] == UInt8(ascii: "\r") { end -= 1 }
    return start..<end
  }

  /// The mark inside a box whose `[` is at byte `column` (from 1) of `line`, or nil when no box is there.
  static func mark(at column: Int, in line: ArraySlice<UInt8>) -> UInt8? {
    let open = line.startIndex + column - 1
    guard column >= 1, open + 2 < line.endIndex, line[open] == UInt8(ascii: "["), line[open + 2] == UInt8(ascii: "]")
    else { return nil }
    let mark = line[open + 1]
    return [UInt8(ascii: " "), UInt8(ascii: "x"), UInt8(ascii: "X")].contains(mark) ? mark : nil
  }
}

extension Document {
  /// Where every task item's box is, in document order.
  public var taskBoxes: [SourcePosition] {
    var result: [SourcePosition] = []
    func walk(_ blocks: [Block]) {
      for block in blocks {
        switch block.kind {
        case .blockQuote(let children): walk(children)
        case .alert(let alert): walk(alert.blocks)
        case .footnoteDefinition(let footnote): walk(footnote.blocks)
        case .details(let details): walk(details.blocks)
        case .division(let division): walk(division.blocks)
        case .table(let table):
          for row in [table.header].compactMap({ $0 }) + table.rows { for cell in row.cells { walk(cell.content) } }
        case .list(let list):
          for item in list.items {
            if let box = item.taskBox { result.append(box) }
            walk(item.blocks)
          }
        case .heading, .paragraph, .codeBlock, .plain, .thematicBreak: break
        }
      }
    }
    walk(blocks)
    return result
  }
}
