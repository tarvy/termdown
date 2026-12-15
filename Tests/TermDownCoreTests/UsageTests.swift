import XCTest

@testable import TermDownCore

final class UsageTests: XCTestCase {
  func testViewIsDescribedAsAFullPreviewInThisPane() {
    XCTAssertTrue(commandUsage.contains("view <file>   Render a Markdown or PDF preview in this pane"))
    XCTAssertFalse(commandUsage.contains("in the terminal"))
  }

  func testOpenDescribesBothFlags() {
    XCTAssertTrue(commandUsage.contains("open [--new | --replace] <file>"))
    XCTAssertTrue(commandUsage.contains("--new always\n"))
    XCTAssertTrue(commandUsage.contains("--replace updates the preview this pane\n"))
  }

  func testEditAndConfigAreDescribed() {
    XCTAssertTrue(commandUsage.contains("edit [--here] [--line N] <file>"))
    XCTAssertTrue(commandUsage.contains("config [get|set|unset <name> [value]]"))
  }

  func testReviewIsDescribed() {
    XCTAssertTrue(commandUsage.contains("review [--check] [--speedy] <file>"))
    XCTAssertTrue(commandUsage.contains("agent-pairing, agent, review-style,\n                link-schemes"))
    XCTAssertTrue(commandUsage.contains("agent-guide [review]"))
  }
}
