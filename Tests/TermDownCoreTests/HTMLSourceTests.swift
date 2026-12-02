import Foundation
import XCTest

@testable import TermDownCore

final class HTMLSourceTests: XCTestCase {
  func testUTF8IsReadAsIs() {
    XCTAssertEqual(HTMLSource.decode(Data("<p>café</p>".utf8)), "<p>café</p>")
  }

  func testTheDeclaredCharsetIsUsedWhenTheBytesAreNotUTF8() throws {
    let html = "<html><head><meta charset=\"iso-8859-1\"></head><body>café</body></html>"
    let data = try XCTUnwrap(html.data(using: .isoLatin1))
    XCTAssertEqual(HTMLSource.decode(data), html)
    let shiftJIS = "<meta http-equiv='Content-Type' content='text/html; charset=Shift_JIS'><p>日本語</p>"
    XCTAssertEqual(HTMLSource.decode(try XCTUnwrap(shiftJIS.data(using: .shiftJIS))), shiftJIS)
  }

  /// With no declaration the web's default, Windows-1252, reads it, as a browser would.
  func testUndeclaredBytesFallBackToWindows1252() throws {
    let html = "<p>na\u{EF}ve \u{201C}quotes\u{201D}</p>"
    let data = try XCTUnwrap(html.data(using: .windowsCP1252))
    XCTAssertEqual(HTMLSource.decode(data), html)
  }

  func testTheCacheReadsAFileOncePerVersion() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("termdown-source-\(UUID())")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("page.html")
    try "<p>one</p>".write(to: file, atomically: true, encoding: .utf8)
    var reads = 0
    let cache = HTMLSourceCache { url in
      reads += 1
      return try Data(contentsOf: url)
    }
    XCTAssertEqual(cache.text(of: file), "<p>one</p>")
    XCTAssertEqual(cache.text(of: file), "<p>one</p>")
    XCTAssertEqual(reads, 1)
    try "<p>two, longer</p>".write(to: file, atomically: true, encoding: .utf8)
    XCTAssertEqual(cache.text(of: file), "<p>two, longer</p>")
    XCTAssertEqual(reads, 2)
  }
}
