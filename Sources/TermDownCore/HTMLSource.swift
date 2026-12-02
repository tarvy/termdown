import Foundation

/// The text of an HTML file, decoded as a browser would: UTF-8 when the bytes are UTF-8, else the charset the page
/// declares in its first kilobyte, else Windows-1252, the web's default.
public enum HTMLSource {
  public static func decode(_ data: Data) -> String {
    if let text = String(data: data, encoding: .utf8) { return text }
    if let declared = declaredEncoding(in: data), let text = String(data: data, encoding: declared) { return text }
    if let text = String(data: data, encoding: .windowsCP1252) { return text }
    return String(decoding: data, as: UTF8.self)
  }

  /// The encoding named by a `<meta charset>` or `http-equiv` content type near the top of the file.
  static func declaredEncoding(in data: Data) -> String.Encoding? {
    let head = String(decoding: data.prefix(1024).map { $0 < 0x80 ? $0 : 0x3F }, as: UTF8.self)
    let pattern = #"<meta[^>]*charset\s*=\s*["']?\s*([A-Za-z0-9._:\-]+)"#
    guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
      let match = regex.firstMatch(in: head, range: NSRange(head.startIndex..., in: head)),
      let range = Range(match.range(at: 1), in: head)
    else { return nil }
    let encoding = CFStringConvertIANACharSetNameToEncoding(String(head[range]) as CFString)
    guard encoding != kCFStringEncodingInvalidId else { return nil }
    return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding))
  }
}

/// The decoded source of HTML files, read again only when a file's size or modification date changes.
public final class HTMLSourceCache {
  private let read: (URL) throws -> Data
  private var cached: (path: String, version: [AnyHashable], text: String)?

  public init(read: @escaping (URL) throws -> Data = { try Data(contentsOf: $0) }) {
    self.read = read
  }

  public func text(of url: URL) -> String? {
    // Read fresh each time: a URL's resource values are cached on it.
    let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
    let keys: [FileAttributeKey] = [.modificationDate, .size, .systemFileNumber]
    let version: [AnyHashable] = keys.map { attributes?[$0] as? AnyHashable ?? AnyHashable(0) }
    if let cached, cached.path == url.path, cached.version == version { return cached.text }
    guard let data = try? read(url) else { return nil }
    let text = HTMLSource.decode(data)
    cached = (url.path, version, text)
    return text
  }
}
