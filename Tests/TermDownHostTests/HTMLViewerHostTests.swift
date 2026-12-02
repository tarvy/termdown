import XCTest

@testable import TermDownHost

final class HTMLViewerHostTests: XCTestCase {
  /// Text copied from a page loses its control characters, so pasting it into a terminal cannot run escapes.
  func testCopiedTextLosesControlCharacters() {
    XCTAssertEqual(
      HTMLViewerHost.clipboardText("a\u{1b}[201~b\u{7}\tc\r\nd\u{9b}e\u{2028}f"), "a[201~b\tc\nde\nf")
  }
}
