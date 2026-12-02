import AppKit
import TermDownCore
import TermDownDisplay
import TermDownInteraction
import TermDownRender
import XCTest

@testable import TermDownHost

final class HTMLViewerHostTests: XCTestCase {
  /// Text copied from a page loses its control characters, so pasting it into a terminal cannot run escapes.
  func testCopiedTextLosesControlCharacters() {
    XCTAssertEqual(
      HTMLViewerHost.clipboardText("a\u{1b}[201~b\u{7}\tc\r\nd\u{9b}e\u{2028}f"), "a[201~b\tc\nde\nf")
  }

  /// A page opened in a new split starts at Rex's 80x24 placeholder: the host asks Rex for the pane's real size, as
  /// the Markdown and PDF viewer does, once.
  @MainActor
  func testAPlaceholderSizedPaneIsNudged() throws {
    try XCTSkipIf(CGSessionCopyCurrentDictionary() == nil, "no window server")
    let directory = try TestDirectory()
    let file = try directory.write("page.html", "<p>page</p>")
    let theme = ResolvedTheme(colors: RenderPalette.fallbackColors(dark: true), source: .terminalQuery)
    let services = HostServices(
      output: GatedTerminalOutput(RecordingOutput()), pasteboard: FakePasteboard(), stagers: (MemoryStager(), []),
      environment: InteractionEnvironment(openURL: { _ in true }, copyOnSelect: { false }), images: ImageStore(),
      resolveTheme: { _ in theme }, watchesFiles: false)
    let host = HTMLViewerHost(size: PaneNudge.placeholder, theme: theme, file: file, services: services)
    defer { host.shutdown() }
    var nudges = 0
    host.nudgePane = { nudges += 1 }
    host.apply([.observe(PaneNudge.placeholder)])
    host.apply([.observe(PaneNudge.placeholder)])
    XCTAssertEqual(nudges, 1)
  }
}
