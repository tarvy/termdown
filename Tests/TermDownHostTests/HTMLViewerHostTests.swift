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

  /// Built as `termdown view page.html` builds it, with its editor and the default nudge: a placeholder size asks the
  /// pane's real size of the Rex the editor names, for the viewer's own block.
  @MainActor
  func testThePlaceholderAsksRexThroughTheEditorAsTheCommandBuildsIt() throws {
    try XCTSkipIf(CGSessionCopyCurrentDictionary() == nil, "no window server")
    let directory = try TestDirectory()
    let file = try directory.write("page.html", "<p>page</p>")
    let calls = directory.url.appendingPathComponent("calls")
    let rex = try directory.write("rex", "#!/bin/sh\necho \"$@\" >> '\(calls.path)'\n")
    XCTAssertEqual(chmod(rex.path, 0o755), 0)
    let theme = ResolvedTheme(colors: RenderPalette.fallbackColors(dark: true), source: .terminalQuery)
    let services = HostServices(
      output: GatedTerminalOutput(RecordingOutput()), pasteboard: FakePasteboard(), stagers: (MemoryStager(), []),
      environment: InteractionEnvironment(openURL: { _ in true }, copyOnSelect: { false }), images: ImageStore(),
      resolveTheme: { _ in theme }, watchesFiles: false)
    let host = HTMLViewerHost(size: PaneNudge.placeholder, theme: theme, file: file, services: services)
    defer { host.shutdown() }
    host.editor = EditorCoordinator(
      context: EditorContext(
        paths: SupportPaths(home: directory.url), rexPath: rex.path, session: "session:s", block: "block:viewer",
        previewSocket: nil, ownEnvironment: [:]))
    host.start(windowSize: PaneNudge.placeholder)
    let deadline = Date().addingTimeInterval(5)
    var asked = ""
    while Date() < deadline, !asked.contains("size") {
      RunLoop.main.run(until: Date().addingTimeInterval(0.05))
      asked = (try? String(contentsOf: calls, encoding: .utf8)) ?? ""
    }
    XCTAssertEqual(asked.split(separator: "\n").first, "block call -b block:viewer size")
  }

  /// Without a Rex to ask, the viewer says so in its log instead of saying nothing.
  func testANudgeWithoutRexIsLogged() {
    let lines = LockedLines()
    PaneNudge.nudgeInBackground(target: nil, log: { lines.append($0) })
    XCTAssertEqual(
      lines.all, ["pane size: Rex left this pane at 80x24 but it cannot be asked: no rex, Rex session or block"])
  }
}

private final class LockedLines: @unchecked Sendable {
  private let lock = NSLock()
  private var lines: [String] = []
  func append(_ line: String) { lock.withLock { lines.append(line) } }
  var all: [String] { lock.withLock { lines } }
}
