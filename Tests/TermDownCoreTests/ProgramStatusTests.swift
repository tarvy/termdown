import XCTest

@testable import TermDownCore

final class ProgramStatusTests: XCTestCase {
  func testIdleCarriesTheAppAndABase64Message() {
    XCTAssertEqual(
      TerminalSequences.programStatus(.idle, message: "Pass 1 sent to claude"),
      "\u{1b}]7501;state=idle:app=termdown:id=termdown:msg=UGFzcyAxIHNlbnQgdG8gY2xhdWRl\u{1b}\\")
  }

  func testTheBytesAreAnOSCEndedByST() {
    let bytes = Array(TerminalSequences.programStatus(.error, message: "x").utf8)
    XCTAssertEqual(Array(bytes.prefix(7)), [0x1b, 0x5d, 0x37, 0x35, 0x30, 0x31, 0x3b])
    XCTAssertEqual(Array(bytes.suffix(2)), [0x1b, 0x5c])
    XCTAssertEqual(
      String(decoding: bytes, as: UTF8.self), "\u{1b}]7501;state=error:app=termdown:id=termdown:msg=eA==\u{1b}\\")
  }

  func testBlockedIsAQuestion() {
    XCTAssertEqual(
      TerminalSequences.programStatus(.blocked, message: "Submit it"),
      "\u{1b}]7501;state=blocked:kind=question:app=termdown:id=termdown:msg=U3VibWl0IGl0\u{1b}\\")
  }

  func testClearAndAnEmptyMessageCarryNoMessage() {
    XCTAssertEqual(
      TerminalSequences.programStatus(.clear, message: "ignored"),
      "\u{1b}]7501;state=clear:app=termdown:id=termdown\u{1b}\\")
    XCTAssertEqual(TerminalSequences.programStatus(.idle), "\u{1b}]7501;state=idle:app=termdown:id=termdown\u{1b}\\")
  }

  func testTheMessageLosesControlCharactersAndIsCut() throws {
    let message = "a\u{1b}]0;x\u{7}b\nc" + String(repeating: "é", count: 400)
    let report = TerminalSequences.programStatus(.error, message: message)
    let encoded = try XCTUnwrap(report.components(separatedBy: ":msg=").last?.dropLast(2))
    let decoded = try XCTUnwrap(Data(base64Encoded: String(encoded)).map { String(decoding: $0, as: UTF8.self) })
    XCTAssertEqual(decoded.count, TerminalSequences.programStatusMessageLimit)
    XCTAssertTrue(decoded.hasPrefix("a]0;xbcé"), decoded)
    XCTAssertFalse(report.dropFirst().dropLast(2).contains("\u{1b}"))
  }
}
