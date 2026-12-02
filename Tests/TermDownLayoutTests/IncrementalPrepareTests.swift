import CoreGraphics
import CoreText
import Foundation
import TermDownDocument
import XCTest

@testable import TermDownLayout

/// Preparing again after a keystroke reuses shaped runs and labels from the shared cache. For random edits and
/// carets on varied documents, a prepare with the cache warm from the previous edits must equal one made from
/// scratch with the cache cleared: the same text, byte maps, units, links, segments, labels, and page layout.
final class IncrementalPrepareTests: XCTestCase {
  /// A small deterministic generator, so a failure names a seed that reproduces it.
  struct Random {
    var state: UInt64

    mutating func next() -> UInt64 {
      state &+= 0x9E37_79B9_7F4A_7C15
      var z = state
      z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
      z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
      return z ^ (z >> 31)
    }

    mutating func below(_ bound: Int) -> Int { bound <= 0 ? 0 : Int(next() % UInt64(bound)) }
  }

  static let varied = """
    ---
    title: Varied
    tags: test
    ---

    # Heading one

    A paragraph with **bold**, *italic*, `code`, ~~strike~~, a [link](https://example.com) and a footnote[^1].
    Second line of the same paragraph, with <kbd>Ctrl</kbd> and an autolink https://example.org.

    Setext heading
    --------------

    > [!NOTE]
    > An alert with *emphasis* inside.

    > A quote
    > > nested quote with `code`

    1. one
    2. two
       - nested bullet
       - [ ] task open
       - [x] task done
    3. three

    i. roman one
    ii. roman two

    | Left | Center | Right |
    | :--- | :----: | ----: |
    | a | **b** | 1 |
    | longer cell | `c` | 22 |

    ```swift
    let value = 1
    print(value)
    ```

    ```mermaid
    graph TD; A-->B;
    ```

    <details open>
    <summary>Open details</summary>

    Inside the details, with a [reference link][ref].

    </details>

    <details>
    <summary>Closed details</summary>

    Hidden body text.

    </details>

    ![An image](picture.png)

    Arabic: مرحبا بالعالم and Hebrew: שלום עולם, emoji 👩‍💻 and accents café.

    ---

    [ref]: https://example.net
    [^1]: The footnote text.

    """

  static let snippets = [
    "x", " ", "word ", "**", "*", "`", "\n", "\n\n", "# ", "- ", "1. ", "> ", "|", "[", "](u)", "~~", "é", "👍", "\\",
    "<", "```\n", "---\n", "[^1]", "    ", "\t", "  \n",
  ]

  static func scalarStart(_ bytes: [UInt8], _ offset: Int) -> Int {
    var offset = min(max(offset, 0), bytes.count)
    while offset > 0, offset < bytes.count, bytes[offset] & 0xC0 == 0x80 { offset -= 1 }
    return offset
  }

  static func inputs(_ source: String) -> EditInputs {
    let document = Document.parse(source)
    let text = EditableText(source: source)
    return EditInputs(
      source: source, document: document, text: text, blocks: text.allBlocks(document),
      leaves: text.leafRanges(document))
  }

  func testWarmPrepareMatchesAFreshOne() throws {
    let typography = Typography(bodySize: 15, zoom: 1, backingScale: 2)
    let documents = [
      ("varied", Self.varied),
      ("varied crlf", Self.varied.replacingOccurrences(of: "\n", with: "\r\n")),
      ("sample", try fixture("sample")),
      ("generated", generatedLargeDocument(lines: 120)),
    ]
    for (index, (name, original)) in documents.enumerated() {
      var random = Random(state: UInt64(index + 1) * 7919)
      var bytes = Array(original.utf8)
      ShapingCache.shared.clear()
      for step in 0..<40 {
        if step > 0 {
          let at = Self.scalarStart(bytes, random.below(bytes.count + 1))
          if random.below(3) == 0, at < bytes.count {
            let end = Self.scalarStart(bytes, at + 1 + random.below(6))
            if end > at { bytes.removeSubrange(at..<end) }
          } else {
            bytes.insert(contentsOf: Array(Self.snippets[random.below(Self.snippets.count)].utf8), at: at)
          }
        }
        let source = String(decoding: bytes, as: UTF8.self)
        bytes = Array(source.utf8)
        let caret: Int? = random.below(5) == 0 ? nil : Self.scalarStart(bytes, random.below(bytes.count + 1))
        let editing = random.below(6) == 0 ? nil : EditingOptions(caret: caret, revision: step)
        let context = "\(name) step \(step) caret \(caret.map(String.init) ?? "none") editing \(editing != nil)"

        let warm =
          editing.map { PreparedDocument(inputs: Self.inputs(source), typography: typography, editing: $0) }
          ?? PreparedDocument(markdown: source, typography: typography)
        ShapingCache.shared.clear()
        let fresh = PreparedDocument(markdown: source, typography: typography, editing: editing)
        try assertSame(warm, fresh, context)
        // The next step starts from the cache this edit left, like typing does.
        _ = PreparedDocument(markdown: source, typography: typography, editing: editing)
      }
    }
  }

  private func assertSame(_ warm: PreparedDocument, _ fresh: PreparedDocument, _ context: String) throws {
    XCTAssertEqual(warm.text as String, fresh.text as String, context)
    XCTAssertEqual(warm.units, fresh.units, context)
    XCTAssertEqual(warm.links, fresh.links, context)
    XCTAssertEqual(warm.editRegions, fresh.editRegions, context)
    XCTAssertEqual(warm.codeBlocks, fresh.codeBlocks, context)
    XCTAssertEqual(warm.initiallyExpandedDetails, fresh.initiallyExpandedDetails, context)
    XCTAssertEqual(warm.detailsBodies, fresh.detailsBodies, context)
    XCTAssertEqual(warm.anchorAncestors, fresh.anchorAncestors, context)
    XCTAssertEqual(warm.sourceLines, fresh.sourceLines, context)
    XCTAssertEqual(warm.sourceSpans.map(\.range), fresh.sourceSpans.map(\.range), context)
    XCTAssertEqual(warm.sourceSpans.map(\.source), fresh.sourceSpans.map(\.source), context)
    XCTAssertEqual(warm.images.map(\.image), fresh.images.map(\.image), context)
    XCTAssertEqual(warm.images.map(\.link), fresh.images.map(\.link), context)
    XCTAssertEqual(warm.images.map(\.block), fresh.images.map(\.block), context)
    XCTAssertEqual(warm.segments.count, fresh.segments.count, context)
    // Box groups are identity tokens: a reused run takes fresh numbers, so compare them by first appearance.
    let warmGroups = Self.groupOrder(warm.segments)
    let freshGroups = Self.groupOrder(fresh.segments)
    for (a, b) in zip(warm.segments, fresh.segments) {
      let keyA = Self.segmentKey(a, group: a.boxGroup.flatMap { warmGroups[$0] })
      let keyB = Self.segmentKey(b, group: b.boxGroup.flatMap { freshGroups[$0] })
      guard keyA == keyB else { return XCTFail("\(context): segment \(a.range) differs: \(keyA) vs \(keyB)") }
    }
    XCTAssertEqual(warm.labels.map(Self.labelKey), fresh.labels.map(Self.labelKey), context)

    // The rendered <-> source byte maps, at every offset.
    let sourceCount = warm.source.utf8.count
    for offset in 0...sourceCount
    where warm.renderedOffset(forSource: offset) != fresh.renderedOffset(forSource: offset) {
      return XCTFail("\(context): rendered offset of source \(offset) differs")
    }
    for offset in 0...warm.text.length
    where warm.sourceOffset(forRendered: offset) != fresh.sourceOffset(forRendered: offset) {
      return XCTFail("\(context): source offset of rendered \(offset) differs")
    }

    for width in [CGFloat(700), 1400] {
      let a = warm.layout(width: width)
      let b = fresh.layout(width: width)
      XCTAssertEqual(a.height, b.height, context)
      XCTAssertEqual(a.fragments, b.fragments, "\(context) width \(width)")
      XCTAssertEqual(a.decorations, b.decorations, "\(context) width \(width)")
      XCTAssertEqual(a.labels, b.labels, "\(context) width \(width)")
      XCTAssertEqual(a.images, b.images, "\(context) width \(width)")
      XCTAssertEqual(a.targets, b.targets, "\(context) width \(width)")
      XCTAssertEqual(a.regions, b.regions, "\(context) width \(width)")
      XCTAssertEqual(a.hiddenRanges, b.hiddenRanges, "\(context) width \(width)")
      XCTAssertEqual(a.anchorOffsets, b.anchorOffsets, "\(context) width \(width)")
    }
  }

  static func groupOrder(_ segments: [ShapedSegment]) -> [Int: Int] {
    var order: [Int: Int] = [:]
    for segment in segments {
      if let group = segment.boxGroup, order[group] == nil { order[group] = order.count }
    }
    return order
  }

  /// Everything a segment carries, with its shaped line reduced to what it draws.
  static func segmentKey(_ segment: ShapedSegment, group: Int?) -> String {
    let line = CTLineGetStringRange(segment.line)
    return [
      "\(segment.range)", "\(segment.lineStart)", "\(segment.style)", "\(segment.width)",
      "\(segment.trailingWhitespace)", "\(segment.ascent)", "\(segment.descent)", "\(segment.fontSize)",
      "\(segment.baselineShift)", "\(segment.above)", "\(segment.below)", "\(segment.leadingPad)",
      "\(segment.trailingPad)", "\(segment.boxVerticalPad)", "\(segment.breakAfter)", "\(group as Any)",
      "\(segment.affectsLineHeight)", "\(segment.bidiLevel)", "\(segment.drawOffset)",
      "\(segment.offset(at: segment.range.upperBound))", "glyphs \(CTLineGetGlyphCount(segment.line))",
      "line \(line.location)+\(line.length)",
    ].joined(separator: " ")
  }

  static func labelKey(_ label: ShapedLabel) -> String {
    "\(label.text) \(label.width) \(label.ascent) \(label.descent) \(label.role) \(label.color) "
      + "glyphs \(CTLineGetGlyphCount(label.line))"
  }
}
