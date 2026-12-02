import Foundation

/// A passage on an HTML page, found again by its text rather than by an offset: the selected text, up to
/// `contextLength` characters on either side, and the CSS path of the element that holds it. Text is taken with every
/// run of whitespace collapsed to one space, so reformatting the file does not lose a mark.
public struct QuoteSelector: Codable, Hashable, Sendable {
  public static let contextLength = 32

  public var exact: String
  public var prefix: String
  public var suffix: String
  /// The CSS path from `body` to the deepest element holding the whole selection.
  public var cssPath: String
  /// The text of the nearest heading before the passage, when there is one.
  public var heading: String?

  public init(exact: String, prefix: String = "", suffix: String = "", cssPath: String = "", heading: String? = nil) {
    self.exact = exact
    self.prefix = prefix
    self.suffix = suffix
    self.cssPath = cssPath
    self.heading = heading
  }

  enum CodingKeys: String, CodingKey {
    case exact, prefix, suffix, heading
    case cssPath = "css_path"
  }

  /// A selector from a page's message, or nil when it carries no text.
  public init?(message: [String: Any]) {
    guard let exact = message["exact"] as? String, !exact.trimmingCharacters(in: .whitespaces).isEmpty else {
      return nil
    }
    let heading = (message["heading"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    self.init(
      exact: exact, prefix: message["prefix"] as? String ?? "", suffix: message["suffix"] as? String ?? "",
      cssPath: message["cssPath"] as? String ?? "", heading: heading)
  }

  /// The selector as the page script takes it.
  public var message: [String: Any] {
    ["exact": exact, "prefix": prefix, "suffix": suffix, "cssPath": cssPath]
  }
}

/// One review mark on an HTML page: a quoted passage tagged with a hotkey's type and label, in press order.
public struct QuoteMark: Codable, Equatable, Sendable {
  public var selector: QuoteSelector
  public var type: String
  public var label: String
  public var note: String?
  public var seq: Int

  public init(selector: QuoteSelector, type: String, label: String, note: String? = nil, seq: Int) {
    self.selector = selector
    self.type = type
    self.label = label
    self.note = note
    self.seq = seq
  }
}

/// The marks of one review pass on an HTML page, kept in press order.
public struct QuoteMarks: Equatable, Sendable {
  public private(set) var marks: [QuoteMark] = []
  var nextSeq = 1

  public init() {}

  /// Marks read back from disk, in press order.
  public init(restoring saved: [QuoteMark]) {
    marks = saved.filter { !$0.selector.exact.isEmpty }.sorted { $0.seq < $1.seq }
    nextSeq = (marks.map(\.seq).max() ?? 0) + 1
  }

  public var isEmpty: Bool { marks.isEmpty }
  public var count: Int { marks.count }

  /// Adds a mark, or updates the one already on this exact passage and type (which keeps its press order).
  @discardableResult
  public mutating func add(_ selector: QuoteSelector, type: String, label: String, note: String? = nil) -> QuoteMark? {
    guard !selector.exact.isEmpty else { return nil }
    if let index = marks.firstIndex(where: { $0.selector == selector && $0.type == type }) {
      marks[index].label = label
      marks[index].note = note
      return marks[index]
    }
    let mark = QuoteMark(selector: selector, type: type, label: label, note: note, seq: nextSeq)
    nextSeq += 1
    marks.append(mark)
    return mark
  }

  public mutating func removeLast() {
    _ = marks.popLast()
  }

  public mutating func remove(seqs: Set<Int>) {
    marks.removeAll { seqs.contains($0.seq) }
  }

  public mutating func removeAll() {
    marks = []
  }
}

/// One mark of an HTML review pass, as the edits file carries it. The page has no lines or columns of its own, so a
/// mark names its passage by text: the quote, its surroundings, the element holding it and the heading above it. `line`
/// is a hint only: where the quoted words first appear in the file's source, when they can be found there.
public struct HTMLReviewAnnotation: Equatable, Sendable, Encodable {
  public var type: String
  public var label: String
  public var text: String
  public var note: String?
  public var context: String
  public var cssPath: String
  public var heading: String?
  public var line: Int?
  public var seq: Int

  public init(_ mark: QuoteMark, source: String? = nil) {
    type = mark.type
    label = mark.label
    text = mark.selector.exact
    note = mark.note
    context = mark.selector.prefix + mark.selector.exact + mark.selector.suffix
    cssPath = mark.selector.cssPath
    heading = mark.selector.heading
    line = source.flatMap { HTMLSourceLocator.line(of: mark.selector, in: $0) }
    seq = mark.seq
  }

  enum CodingKeys: String, CodingKey {
    case type, label, text, note, context, heading, line, seq
    case cssPath = "css_path"
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(type, forKey: .type)
    try c.encode(label, forKey: .label)
    try c.encode(text, forKey: .text)
    try c.encode(note, forKey: .note)
    try c.encode(context, forKey: .context)
    try c.encode(cssPath, forKey: .cssPath)
    try c.encode(heading, forKey: .heading)
    try c.encode(line, forKey: .line)
    try c.encode(seq, forKey: .seq)
  }
}

/// Finds a quoted passage in an HTML file's source, where tags and line breaks can sit between its words.
public enum HTMLSourceLocator {
  /// The 1-based line where the passage's words start in `source`, or nil when they cannot be found. With several
  /// matches, the one whose preceding text ends with the selector's prefix words wins, then the first.
  public static func line(of selector: QuoteSelector, in source: String) -> Int? {
    let words = selector.exact.split(whereSeparator: \.isWhitespace).map(String.init)
    guard !words.isEmpty, let pattern = try? NSRegularExpression(pattern: Self.pattern(words)) else { return nil }
    let text = source as NSString
    let matches = pattern.matches(in: source, range: NSRange(location: 0, length: text.length))
    guard let first = matches.first else { return nil }
    var best = first
    if matches.count > 1, let lastPrefixWord = selector.prefix.split(whereSeparator: \.isWhitespace).last {
      let wanted = String(lastPrefixWord)
      best =
        matches.first { match in
          let start = max(match.range.location - 400, 0)
          let before = text.substring(with: NSRange(location: start, length: match.range.location - start))
          return stripTags(before).split(whereSeparator: \.isWhitespace).last.map(String.init) == wanted
        } ?? first
    }
    let head = text.substring(to: best.range.location)
    return head.reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
  }

  /// The words in order, with whitespace or whole tags between them.
  static func pattern(_ words: [String]) -> String {
    words.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: #"(?:\s|<[^>]*>)+"#)
  }

  static func stripTags(_ text: String) -> String {
    text.replacingOccurrences(of: #"<[^>]*>?"#, with: " ", options: .regularExpression)
  }
}
