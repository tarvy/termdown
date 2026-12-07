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

  // MARK: Review between passes

  var reviewHome: TestDirectory?

  override func tearDown() {
    if reviewHome != nil { unsetenv("TERMDOWN_REVIEW_HOME") }
    reviewHome = nil
    super.tearDown()
  }

  func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

  /// An HTML page under review, with the review store in a test folder and one agent idle in a Rex pane that takes
  /// passes as the Markdown host tests' agent does. `other` is a second page in the same folder.
  @MainActor
  func reviewing() throws -> (host: HTMLViewerHost, fixture: EditorFixture, store: ReviewStore, other: URL) {
    let home = try TestDirectory()
    reviewHome = home
    setenv("TERMDOWN_REVIEW_HOME", home.url.path, 1)
    let fixture = try EditorFixture(opener: "block:claude")
    let directory = fixture.hostFixture.directory
    let file = try directory.write(
      "page.html", "<h1>Page</h1><p>The quick brown fox jumps.</p><p><a href=\"other.html\">Other</a></p>")
    let other = try directory.write("other.html", "<p>Another page.</p>")
    let pasted = try rexFixture("agent-pane/pasted-multiline.vt")
    let idle = try rexFixture("agent-pane/idle-placeholder.vt")
    let runner = fixture.runner
    runner.reply(to: "capture", (0, idle, Data()))
    runner.onCall = { arguments in
      if arguments.first == "send" { runner.reply(to: "capture", (0, pasted, Data())) }
      if arguments.first == "send-key" { runner.reply(to: "capture", (0, idle, Data())) }
    }
    let theme = ResolvedTheme(colors: RenderPalette.fallbackColors(dark: true), source: .terminalQuery)
    let services = HostServices(
      output: GatedTerminalOutput(RecordingOutput()), pasteboard: FakePasteboard(), stagers: (MemoryStager(), []),
      environment: InteractionEnvironment(openURL: { _ in true }, copyOnSelect: { false }), images: ImageStore(),
      resolveTheme: { _ in theme }, watchesFiles: false)
    let host = HTMLViewerHost(size: PaneNudge.placeholder, theme: theme, file: file, services: services)
    let ide = IDEBridge(workspaceFolders: [], file: file)
    ide.standIns = [ConnectedAgent(id: 1, block: "block:claude", title: "claude")]
    host.ide = ide
    host.editor = fixture.coordinator
    // As `termdown view` does when an agent connects: the host looks up the agent's pane title for its messages.
    host.agentsChanged()
    spin(until: { host.agentTitle != nil })
    XCTAssertEqual(host.agentTitle, "claude")
    // The page is never loaded here, so it cannot draw marks; that notice would only race the messages checked.
    host.warnedNoHighlights = true
    host.startReview()
    XCTAssertTrue(host.reviewIsOn)
    return (host, fixture, ReviewStore(draft: file), other)
  }

  @MainActor
  func mark(_ quote: String, in host: HTMLViewerHost) throws {
    host.addMark(QuoteSelector(exact: quote), hotkey: try XCTUnwrap(host.hotkeys.first), note: nil)
  }

  @MainActor
  func testASentPassLeavesHTMLReviewOnWithNoMarksAndNoMarksFile() throws {
    try XCTSkipIf(CGSessionCopyCurrentDictionary() == nil, "no window server")
    let (host, _, store, _) = try reviewing()
    defer { host.shutdown() }
    try mark("quick", in: host)
    XCTAssertTrue(exists(store.marksFile))
    host.submitReview()
    XCTAssertEqual(host.message?.text, "Pass 1 sent to claude")
    XCTAssertTrue(host.reviewIsOn, "a sent pass leaves review on")
    XCTAssertTrue(host.marks.isEmpty)
    XCTAssertFalse(exists(store.marksFile), "no marks left to keep")
    XCTAssertTrue(exists(store.lockFile), "the draft's lock is still held")
    XCTAssertTrue(exists(store.passEditsFile(1)))

    try mark("brown", in: host)
    host.submitReview()
    XCTAssertEqual(host.message?.text, "Pass 2 sent to claude", "the next pass needs no m")
    XCTAssertTrue(host.reviewIsOn)
    let edits = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(contentsOf: store.passEditsFile(2))) as? [String: Any])
    let annotations = try XCTUnwrap(edits["annotations"] as? [[String: Any]])
    XCTAssertEqual(annotations.map { $0["text"] as? String }, ["brown"], "pass 2 holds only its own mark")
    XCTAssertTrue(exists(store.lockFile))
  }

  @MainActor
  func testALinkIsFollowedWithReviewOnAndNoMarksAndReviewEndsQuietly() throws {
    try XCTSkipIf(CGSessionCopyCurrentDictionary() == nil, "no window server")
    let (host, _, store, other) = try reviewing()
    defer { host.shutdown() }
    try mark("quick", in: host)
    host.submitReview()
    XCTAssertTrue(host.reviewIsOn)
    XCTAssertTrue(host.page.canLeave(), "no marks are unsent, so a link may be followed")
    let shown = host.message?.text
    host.loaded(other)
    XCTAssertEqual(host.file, other.standardizedFileURL)
    XCTAssertFalse(host.reviewIsOn, "the new page is not under review")
    XCTAssertFalse(exists(store.lockFile), "the old page's lock is let go")
    XCTAssertFalse(exists(store.marksFile))
    XCTAssertFalse(exists(ReviewStore(draft: other).lockFile))
    XCTAssertEqual(host.message?.text, shown, "review ends quietly")
  }

  @MainActor
  func testALinkIsRefusedWhileMarksAreUnsent() throws {
    try XCTSkipIf(CGSessionCopyCurrentDictionary() == nil, "no window server")
    let (host, _, _, _) = try reviewing()
    defer { host.shutdown() }
    XCTAssertTrue(host.page.canLeave())
    try mark("quick", in: host)
    XCTAssertFalse(host.page.canLeave())
    host.removeLastMark()
    XCTAssertTrue(host.page.canLeave(), "with the mark gone there is nothing to lose")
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
