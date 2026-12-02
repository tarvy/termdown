import Foundation

/// A JSON value that keeps its object keys in file order and its numbers as written, so termdown can change one part of
/// another tool's settings file and write the rest back as it was. Only whitespace is normalized.
public indirect enum OrderedJSON: Equatable, Sendable {
  case null
  case bool(Bool)
  /// The number's text as it appeared, so `1.0` stays `1.0`.
  case number(String)
  case string(String)
  case array([OrderedJSON])
  case object([Member])

  public struct Member: Equatable, Sendable {
    public var key: String
    public var value: OrderedJSON

    public init(_ key: String, _ value: OrderedJSON) {
      self.key = key
      self.value = value
    }
  }

  public struct ParseError: Error, Equatable, CustomStringConvertible {
    public let offset: Int
    public let reason: String
    public var description: String { "invalid JSON at character \(offset): \(reason)" }
  }

  public static func parse(_ text: String) throws -> OrderedJSON {
    var parser = Parser(scalars: Array(text.unicodeScalars))
    parser.skipWhitespace()
    let value = try parser.value()
    parser.skipWhitespace()
    guard parser.index == parser.scalars.count else { throw parser.error("unexpected text after the value") }
    return value
  }

  public static func parse(_ data: Data) throws -> OrderedJSON {
    guard let text = String(data: data, encoding: .utf8) else {
      throw ParseError(offset: 0, reason: "not UTF-8")
    }
    return try parse(text)
  }

  // MARK: Access

  public var objectMembers: [Member]? {
    if case .object(let members) = self { return members }
    return nil
  }

  public var arrayValues: [OrderedJSON]? {
    if case .array(let values) = self { return values }
    return nil
  }

  public var stringValue: String? {
    if case .string(let text) = self { return text }
    return nil
  }

  /// The first member named `key` of an object; nil for a missing key or a value that is not an object. Setting a value
  /// replaces the first member of that name in place, or appends one; setting nil removes every member of that name.
  public subscript(key: String) -> OrderedJSON? {
    get { objectMembers?.first { $0.key == key }?.value }
    set {
      guard var members = objectMembers else { return }
      if let newValue {
        if let index = members.firstIndex(where: { $0.key == key }) {
          members[index].value = newValue
        } else {
          members.append(Member(key, newValue))
        }
      } else {
        members.removeAll { $0.key == key }
      }
      self = .object(members)
    }
  }

  // MARK: Writing

  /// Pretty-printed with two-space indents, the way Claude Code writes its settings, ending without a newline.
  public func rendered() -> String {
    var out = ""
    write(into: &out, depth: 0)
    return out
  }

  /// On one line, for hook output.
  public func compact() -> String {
    switch self {
    case .null: return "null"
    case .bool(let value): return value ? "true" : "false"
    case .number(let text): return text
    case .string(let text): return Self.quoted(text)
    case .array(let values): return "[" + values.map { $0.compact() }.joined(separator: ",") + "]"
    case .object(let members):
      return "{" + members.map { Self.quoted($0.key) + ":" + $0.value.compact() }.joined(separator: ",") + "}"
    }
  }

  private func write(into out: inout String, depth: Int) {
    let inner = String(repeating: "  ", count: depth + 1)
    let outer = String(repeating: "  ", count: depth)
    switch self {
    case .array(let values) where !values.isEmpty:
      out += "[\n"
      for (index, value) in values.enumerated() {
        out += inner
        value.write(into: &out, depth: depth + 1)
        out += index == values.count - 1 ? "\n" : ",\n"
      }
      out += outer + "]"
    case .object(let members) where !members.isEmpty:
      out += "{\n"
      for (index, member) in members.enumerated() {
        out += inner + Self.quoted(member.key) + ": "
        member.value.write(into: &out, depth: depth + 1)
        out += index == members.count - 1 ? "\n" : ",\n"
      }
      out += outer + "}"
    default:
      out += compact()
    }
  }

  static func quoted(_ text: String) -> String {
    var out = "\""
    for scalar in text.unicodeScalars {
      switch scalar {
      case "\"": out += "\\\""
      case "\\": out += "\\\\"
      case "\n": out += "\\n"
      case "\r": out += "\\r"
      case "\t": out += "\\t"
      case "\u{08}": out += "\\b"
      case "\u{0C}": out += "\\f"
      case _ where scalar.value < 0x20 || scalar == "\u{2028}" || scalar == "\u{2029}":
        out += String(format: "\\u%04x", scalar.value)
      default: out.unicodeScalars.append(scalar)
      }
    }
    return out + "\""
  }

  // MARK: Parser

  private struct Parser {
    let scalars: [Unicode.Scalar]
    var index = 0
    var depth = 0

    func error(_ reason: String) -> ParseError { ParseError(offset: index, reason: reason) }

    mutating func skipWhitespace() {
      while index < scalars.count, [" ", "\n", "\r", "\t"].contains(scalars[index]) { index += 1 }
    }

    mutating func expect(_ word: String) throws {
      for scalar in word.unicodeScalars {
        guard index < scalars.count, scalars[index] == scalar else { throw error("expected \(word)") }
        index += 1
      }
    }

    mutating func value() throws -> OrderedJSON {
      guard index < scalars.count else { throw error("unexpected end") }
      switch scalars[index] {
      case "{": return try object()
      case "[": return try array()
      case "\"": return .string(try string())
      case "t":
        try expect("true")
        return .bool(true)
      case "f":
        try expect("false")
        return .bool(false)
      case "n":
        try expect("null")
        return .null
      default: return .number(try number())
      }
    }

    mutating func nested<T>(_ body: (inout Parser) throws -> T) throws -> T {
      depth += 1
      defer { depth -= 1 }
      guard depth <= 512 else { throw error("nested too deeply") }
      return try body(&self)
    }

    mutating func object() throws -> OrderedJSON {
      try nested { parser in
        parser.index += 1
        var members: [Member] = []
        parser.skipWhitespace()
        if parser.index < parser.scalars.count, parser.scalars[parser.index] == "}" {
          parser.index += 1
          return .object(members)
        }
        while true {
          parser.skipWhitespace()
          guard parser.index < parser.scalars.count, parser.scalars[parser.index] == "\"" else {
            throw parser.error("expected a key")
          }
          let key = try parser.string()
          parser.skipWhitespace()
          try parser.expect(":")
          parser.skipWhitespace()
          members.append(Member(key, try parser.value()))
          parser.skipWhitespace()
          guard parser.index < parser.scalars.count else { throw parser.error("unexpected end") }
          let next = parser.scalars[parser.index]
          parser.index += 1
          if next == "}" { return .object(members) }
          guard next == "," else { throw parser.error("expected , or }") }
        }
      }
    }

    mutating func array() throws -> OrderedJSON {
      try nested { parser in
        parser.index += 1
        var values: [OrderedJSON] = []
        parser.skipWhitespace()
        if parser.index < parser.scalars.count, parser.scalars[parser.index] == "]" {
          parser.index += 1
          return .array(values)
        }
        while true {
          parser.skipWhitespace()
          values.append(try parser.value())
          parser.skipWhitespace()
          guard parser.index < parser.scalars.count else { throw parser.error("unexpected end") }
          let next = parser.scalars[parser.index]
          parser.index += 1
          if next == "]" { return .array(values) }
          guard next == "," else { throw parser.error("expected , or ]") }
        }
      }
    }

    mutating func hex4() throws -> UInt32 {
      guard index + 4 <= scalars.count else { throw error("short \\u escape") }
      let text = String(String.UnicodeScalarView(scalars[index..<index + 4]))
      guard let value = UInt32(text, radix: 16) else { throw error("bad \\u escape") }
      index += 4
      return value
    }

    mutating func string() throws -> String {
      index += 1
      var out = String.UnicodeScalarView()
      while true {
        guard index < scalars.count else { throw error("unterminated string") }
        let scalar = scalars[index]
        index += 1
        switch scalar {
        case "\"": return String(out)
        case "\\":
          guard index < scalars.count else { throw error("unterminated escape") }
          let escaped = scalars[index]
          index += 1
          switch escaped {
          case "\"", "\\", "/": out.append(escaped)
          case "n": out.append("\n")
          case "r": out.append("\r")
          case "t": out.append("\t")
          case "b": out.append("\u{08}")
          case "f": out.append("\u{0C}")
          case "u":
            var code = try hex4()
            if (0xD800..<0xDC00).contains(code), index + 1 < scalars.count, scalars[index] == "\\",
              scalars[index + 1] == "u"
            {
              index += 2
              let low = try hex4()
              guard (0xDC00..<0xE000).contains(low) else { throw error("bad surrogate pair") }
              code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
            }
            // A lone surrogate has no character to stand for. Refusing it leaves the file as it was, where a
            // replacement character would change the user's text when the file is written back.
            guard let character = Unicode.Scalar(code) else { throw error("unpaired surrogate") }
            out.append(character)
          default: throw error("bad escape")
          }
        case _ where scalar.value < 0x20: throw error("control character in string")
        default: out.append(scalar)
        }
      }
    }

    mutating func number() throws -> String {
      let start = index
      while index < scalars.count, "+-0123456789.eE".unicodeScalars.contains(scalars[index]) { index += 1 }
      let text = String(String.UnicodeScalarView(scalars[start..<index]))
      guard !text.isEmpty, Double(text) != nil else {
        index = start
        throw error("expected a value")
      }
      return text
    }
  }
}
