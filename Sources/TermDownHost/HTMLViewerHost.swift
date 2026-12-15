import AppKit
import Foundation
import TermDownCore
import TermDownDisplay
import TermDownInteraction
import TermDownRender
import TermDownWeb

/// The viewer for an HTML page. WebKit renders the page in an offscreen window (`WebPage`); every changed frame is
/// diffed against the last and only what changed goes to the terminal, through the same display transport, staging
/// and pacing as a Markdown preview. Keys and the mouse scroll the page, select text in it and follow its links, and
/// review marks the page by quoted text, sent to the agent as passes like a Markdown review.
@MainActor
public final class HTMLViewerHost {
  public static let messageDuration: TimeInterval = 4
  public static let doubleClickInterval: TimeInterval = 0.4
  public static let wheelRows = 3
  public static let noAgentMessage = "No agent connected: run /ide in a Claude session and pick this preview"
  public static let stoppedMessage = "The page stopped: r reloads it"
  public static let helpMessage =
    "j k scroll · space b page · g G ends · drag select · y copy · m review · 1-9 mark · U undo · x clear · s send"
    + " · A agent · r reload · q quit"

  public let transport: DisplayTransport
  public let driver: DisplayDriver
  public let page: WebPage
  public private(set) var file: URL
  public var onQuit: () -> Void = {}
  public var onRestart: (() -> Void)?
  public var onDocumentShown: (URL) -> Void = { _ in }
  public var ide: IDEBridge?
  public var editor: EditorCoordinator?
  /// Asks Rex to size a pane it left at the placeholder size, as the Markdown and PDF viewer does.
  public var nudgePane: () -> Void = {}
  var paneNudge = PaneNudge.Gate()

  let services: HostServices
  let source: WebFrameSource
  let hotkeys = ReviewHotkeys.load()
  var backingScale: CGFloat
  var palette: RenderPalette
  var parser = InputParser()
  var sizeTracker = PaneSizeTracker()
  var watcher: FileWatcher?
  let sources = HTMLSourceCache()

  /// The frame the terminal will show once pending damage is sent, and the scroll it was captured at.
  var lastFrame: PageFrame?
  var scrollAtLastFrame: CGFloat = 0
  var metrics = PageMetrics()
  var selection: QuoteSelector?
  var message: StatusMessage?
  var messageID = 0
  var press: (point: CGPoint, at: Date, clicks: Int)?
  var pressing = false
  var framesCaptured = 0
  var framesChanged = 0
  var warnedNoHighlights = false

  /// Review: on or off, its marks, and the store holding the lock while it is on.
  var reviewStore: ReviewStore?
  var marks = QuoteMarks()
  var savedMarks = QuoteMarks()
  var confirmingDiscard = false
  var noteField: String?
  var pendingNote: (hotkey: ReviewHotkey, selector: QuoteSelector)?
  var connectedAgents = 0
  var agentTitle: String?
  var agentGeneration = 0

  public var reviewIsOn: Bool { reviewStore != nil }

  public init(size: PaneSize, theme: ResolvedTheme, file: URL, services: HostServices) {
    self.services = services
    self.file = file.standardizedFileURL
    palette = theme.palette
    backingScale = ViewerHost.backingScale(for: size, services: services)
    let viewport = DisplayViewport(size: size, backingScale: backingScale, pageHeight: 0)
    source = WebFrameSource(palette: palette, backingScale: backingScale)
    transport = DisplayTransport(
      viewport: viewport, output: services.output, source: source, stager: services.stagers.primary,
      fallbacks: services.stagers.fallbacks
    ) { _, viewport in viewport }
    driver = DisplayDriver(transport: transport)
    page = WebPage(geometry: Self.geometry(viewport, scale: backingScale), dark: palette.dark)
    transport.relayout = { [unowned self] size, _ in relayout(size) }
    transport.onEvent = { [unowned self] event in displayEvent(event) }
    page.surface.onFrame = { [unowned self] frame, capture in frameArrived(frame, capture: capture) }
    page.surface.isPaused = { [unowned self] in transport.isStopped }
    page.onMetrics = { [unowned self] metrics in metricsChanged(metrics) }
    page.onSelection = { [unowned self] selector, _ in selection = selector }
    page.onLoaded = { [unowned self] url in loaded(url) }
    page.onFailed = { [unowned self] reason in show("Could not show the page: \(reason)", kind: .error) }
    page.onStopped = { [unowned self] in
      services.log("html: the page's web content process ended")
      refreshStatus()
    }
    page.onNavigation = { [unowned self] decision, url in navigation(decision, url) }
    page.canLeave = { [unowned self] in !reviewIsOn || marks.isEmpty }
    page.appLinks = services.environment.appLinks
    source.status = status
    nudgePane = { [unowned self] in
      PaneNudge.nudgeInBackground(
        target: editor.flatMap {
          PaneNudge.Target(rexPath: $0.context.rexPath, session: $0.context.session, block: $0.context.block)
        }, log: services.log)
    }
  }

  static func geometry(_ viewport: DisplayViewport, scale: CGFloat) -> PageGeometry {
    PageGeometry(
      pixelWidth: viewport.frameWidth, pixelHeight: viewport.contentHeight, paneScale: scale,
      screenScale: NSScreen.main?.backingScaleFactor ?? 2)
  }

  // MARK: Entry points

  public func start(windowSize: PaneSize) {
    page.load(file)
    page.surface.start()
    services.log(
      "html: \(file.lastPathComponent), occlusion detection off: \(page.surface.keepsPainting ? "yes" : "no"),"
        + " peer connections off: \(page.peerConnectionsOff ? "yes" : "no, removed by script"),"
        + " DNS prefetch off: \(page.dnsPrefetchOff ? "yes" : "no, by meta tag")")
    onDocumentShown(file)
    watch(file)
    apply(sizeTracker.windowChanged(windowSize))
    settle()
  }

  public func receive(_ bytes: [UInt8]) {
    let now = DisplayDriver.now()
    for event in parser.feed(bytes, at: now) { handle(event) }
    if let deadline = parser.escapeDeadline {
      DispatchQueue.main.asyncAfter(deadline: DispatchTime(uptimeNanoseconds: deadline)) { [weak self] in
        MainActor.assumeIsolated { self?.flushEscape() }
      }
    }
    settle()
  }

  func flushEscape() {
    for event in parser.flushEscape(at: DisplayDriver.now()) { handle(event) }
    settle()
  }

  public func windowChanged(_ size: PaneSize) {
    apply(sizeTracker.windowChanged(size))
    settle()
  }

  public func fileChanged() {
    trace("reload \(file.lastPathComponent): changed on disk")
    page.reload()
  }

  public func shutdown() {
    watcher?.stop()
    watcher = nil
    reviewStore?.releaseLock()
    page.close()
    ide?.stop()
    editor?.shutdown()
    transport.shutdown()
    services.log("html: \(framesCaptured) frames captured, \(framesChanged) changed")
  }

  func settle() {
    driver.kick()
  }

  func trace(_ text: @autoclosure () -> String) {
    services.trace?(text())
  }

  func apply(_ actions: [PaneSizeTracker.Action]) {
    for action in actions {
      switch action {
      case .observe(let size):
        trace("observe \(size.columns)x\(size.rows) \(size.pixelWidth)x\(size.pixelHeight)")
        if paneNudge.observe(size) { nudgePane() }
        driver.observe(size)
      case .queryCellSize: services.output.write(TerminalSequences.queryCellSize)
      }
    }
  }

  func relayout(_ size: PaneSize) -> DisplayViewport {
    backingScale = ViewerHost.backingScale(for: size, services: services)
    source.backingScale = backingScale
    let viewport = DisplayViewport(size: size, backingScale: backingScale, pageHeight: 0)
    page.surface.resize(Self.geometry(viewport, scale: backingScale))
    lastFrame = nil
    trace("html size \(viewport.frameWidth)x\(viewport.contentHeight) scale \(backingScale)")
    return viewport
  }

  // MARK: Frames

  var geometry: PageGeometry { page.surface.geometry }

  /// A new capture: compared with the last, the terminal's image is shifted by the scroll the rows show, and only the
  /// rects that still differ are redrawn. An identical frame sends nothing.
  func frameArrived(_ frame: PageFrame, capture: WebSurface.Capture) {
    framesCaptured += 1
    let viewport = transport.viewport
    guard frame.width == viewport.frameWidth, frame.height == viewport.contentHeight else { return }
    let hint = geometry.pixels(css: metrics.y - scrollAtLastFrame)
    if let change = FrameDiff.change(from: lastFrame, to: frame, hint: hint) {
      guard !change.isEmpty else {
        page.surface.frameChanged(false)
        page.surface.recycle(frame)
        return
      }
      if change.shift != 0, noteField == nil {
        transport.shiftContent(by: change.shift)
        for rect in change.rects { transport.invalidate(pane: rect) }
      } else if change.shift != 0 {
        transport.invalidate(pane: viewport.contentRect)
      } else {
        for rect in change.rects { transport.invalidate(pane: rect) }
      }
      trace("frame \(capture.rawValue) shift \(change.shift) rects \(change.rects.count)")
    } else {
      transport.invalidate(pane: viewport.contentRect)
      trace("frame \(capture.rawValue) full \(frame.width)x\(frame.height)")
    }
    framesChanged += 1
    let previous = lastFrame
    lastFrame = frame
    scrollAtLastFrame = metrics.y
    source.frame = frame
    if let previous, previous !== frame { page.surface.recycle(previous) }
    page.surface.frameChanged(true)
    settle()
  }

  func metricsChanged(_ metrics: PageMetrics) {
    guard metrics != self.metrics else { return }
    self.metrics = metrics
    refreshStatus()
  }

  func displayEvent(_ event: DisplayEvent) {
    if services.trace != nil { trace(ViewerHost.describe(event)) }
    // An acknowledged frame can end a stop: capture again soon instead of after the paused second.
    if case .acknowledged = event, !transport.isStopped { page.surface.resumed() }
    guard case .failed(let message) = event else { return }
    services.log("display: \(message)")
  }

  // MARK: Status

  var status: StatusBarContent {
    var shown = message
    // Stays until the page is reloaded, as the pane shows nothing new until then.
    if shown == nil, page.hasStopped { shown = StatusMessage(Self.stoppedMessage, kind: .error) }
    if confirmingDiscard { shown = StatusMessage("Discard \(marksCount)? y / n") }
    var review: ReviewBarContent?
    if reviewIsOn {
      let legend = hotkeys.map {
        LegendEntry(
          key: $0.key, label: $0.label, short: ViewerInteraction.legendShort[$0.type],
          color: $0.color.isEmpty ? "#9ca3af" : $0.color)
      }
      review = ReviewBarContent(legend: legend, marks: marks.count)
    }
    return StatusBarContent(
      fileName: file.lastPathComponent,
      folder: ViewerInteraction.abbreviatedFolder(file.deletingLastPathComponent().path),
      progress: ScrollProgress(offset: metrics.y, viewport: metrics.viewport, content: metrics.height),
      message: shown, agent: connectedAgents == 0 ? nil : agentTitle ?? "", review: review)
  }

  var marksCount: String { marks.count == 1 ? "1 mark" : "\(marks.count) marks" }

  func refreshStatus() {
    let next = status
    guard next != source.status else { return }
    source.status = next
    transport.invalidateStatusBar()
    settle()
  }

  func show(_ text: String, kind: StatusMessage.Kind = .info) {
    trace("status \(text)")
    message = StatusMessage(text, kind: kind)
    messageID += 1
    let id = messageID
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.messageDuration * (kind == .error ? 1.5 : 1)) {
      [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.messageID == id else { return }
        self.message = nil
        self.refreshStatus()
      }
    }
    refreshStatus()
  }

  // MARK: Input

  func handle(_ event: InputEvent) {
    switch event {
    case .key(let key):
      if transport.isStopped { transport.resume() }
      page.surface.resumed()
      page.surface.busy()
      handleKey(key)
    case .mouse(let mouse):
      if transport.isStopped { transport.resume() }
      page.surface.resumed()
      page.surface.busy()
      handleMouse(mouse)
    case .paste(let text):
      if noteField != nil { editNote { $0 += text } }
    case .colorScheme(let scheme):
      page.setDark(scheme == .dark)
    case .paneSize(let size):
      apply(sizeTracker.inBandReport(size))
    case .cellSize(let width, let height):
      apply(sizeTracker.cellSizeReport(width: width, height: height))
    case .modeReport(let report):
      apply(sizeTracker.modeReport(report))
    case .graphics(let response):
      driver.handle(response)
    case .restart:
      onRestart?()
    case .copyPath:
      copy(file.path, what: "the file path")
    case .deviceAttributes, .selectAgent:
      break
    }
  }

  var rowCSS: CGFloat { geometry.css(pixels: CGFloat(transport.viewport.cellHeight)) }
  var pageCSS: CGFloat {
    let viewport = transport.viewport
    return geometry.css(pixels: CGFloat(max(viewport.contentHeight - viewport.cellHeight, viewport.cellHeight)))
  }

  func handleKey(_ key: Key) {
    if confirmingDiscard { return answerDiscard(key) }
    if noteField != nil { return handleNoteKey(key) }
    switch key {
    case .char("q"), .ctrl("q"), .ctrl("c"): onQuit()
    case .char("j"): page.scroll(dx: 0, dy: rowCSS)
    case .char("k"): page.scroll(dx: 0, dy: -rowCSS)
    case .char("d"): page.scroll(dx: 0, dy: pageCSS / 2)
    case .char("u"): page.scroll(dx: 0, dy: -pageCSS / 2)
    case .char("g"): page.scrollToEdge(bottom: false)
    case .char("G"): page.scrollToEdge(bottom: true)
    case .char("b"): page.scroll(dx: 0, dy: -pageCSS)
    case .down: forward(.down) { $0.page.scroll(dx: 0, dy: $0.rowCSS) }
    case .up: forward(.up) { $0.page.scroll(dx: 0, dy: -$0.rowCSS) }
    case .char(" "): forward(.space) { $0.page.scroll(dx: 0, dy: $0.pageCSS) }
    case .pageDown: forward(.pageDown) { $0.page.scroll(dx: 0, dy: $0.pageCSS) }
    case .pageUp: forward(.pageUp) { $0.page.scroll(dx: 0, dy: -$0.pageCSS) }
    case .home: forward(.home) { $0.page.scrollToEdge(bottom: false) }
    case .end: forward(.end) { $0.page.scrollToEdge(bottom: true) }
    case .left: forward(.left) { $0.page.scroll(dx: -$0.rowCSS * 3, dy: 0) }
    case .right: forward(.right) { $0.page.scroll(dx: $0.rowCSS * 3, dy: 0) }
    case .enter: forward(.enter) { _ in }
    case .char("r"), .command("r"):
      page.reload()
      show("Reloaded \(file.lastPathComponent)")
    case .char("y"), .command("c"): copySelection()
    case .command("a"): page.selectAll()
    case .escape:
      page.clearSelection()
      selection = nil
    case .char("m"): toggleReview()
    case .char("A"): cycleAgent()
    case .char("U"): removeLastMark()
    case .char("x"): removeSelectedMarks()
    case .char("s"): submitReview()
    case .char("?"): show(Self.helpMessage)
    case .char(let digit) where digit.isASCII && digit.isNumber: mark(digit)
    default: break
    }
  }

  /// Gives the page a key first, as a slide deck wants its arrows and space; `fallback` runs when it does not use it.
  func forward(_ key: PageKey, fallback: @escaping @MainActor (HTMLViewerHost) -> Void) {
    page.key(key) { [weak self] handled in
      guard let self, !handled else { return }
      fallback(self)
    }
  }

  func handleMouse(_ mouse: MouseEvent) {
    let viewport = transport.viewport
    let point = CGPoint(x: mouse.x, y: mouse.y)
    switch mouse.kind {
    case .wheelUp, .wheelDown, .wheelLeft, .wheelRight:
      guard let css = geometry.cssPoint(fromPane: point) else { return }
      let step = rowCSS * CGFloat(Self.wheelRows)
      var dx: CGFloat = 0
      var dy: CGFloat = 0
      switch mouse.kind {
      case .wheelUp: dy = -step
      case .wheelDown: dy = step
      case .wheelLeft: dx = -step
      default: dx = step
      }
      if mouse.modifiers.contains(.shift), dx == 0 { (dx, dy) = (dy, 0) }
      page.wheel(at: css, dx: dx, dy: dy)
    case .press where mouse.button == 0:
      guard noteField == nil else { return }
      if point.y >= CGFloat(viewport.contentHeight) { return clickStatusBar(at: point) }
      guard let css = geometry.cssPoint(fromPane: point) else { return }
      let now = Date()
      var clicks = 1
      if let last = press, now.timeIntervalSince(last.at) < Self.doubleClickInterval,
        abs(last.point.x - point.x) <= CGFloat(viewport.cellWidth),
        abs(last.point.y - point.y) <= CGFloat(viewport.cellHeight)
      {
        clicks = min(last.clicks + 1, 3)
      }
      press = (point, now, clicks)
      pressing = true
      page.pointerDown(at: css, clicks: clicks, shift: mouse.modifiers.contains(.shift))
    case .motion where mouse.button == 0 && pressing:
      page.pointerMoved(to: CGPoint(x: geometry.css(pixels: point.x), y: geometry.css(pixels: point.y)))
    case .release where pressing:
      pressing = false
      page.pointerUp(at: geometry.clampedCSSPoint(fromPane: point))
    default:
      break
    }
  }

  /// A click on a legend key in the status bar marks the selection with it, as the digit would.
  func clickStatusBar(at point: CGPoint) {
    guard reviewIsOn, let status = source.status else { return }
    let bar = transport.viewport.statusBarRect.cgRect
    let local = CGPoint(x: point.x - bar.minX, y: point.y - bar.minY)
    let rects = StatusBar(palette: palette, backingScale: backingScale, keyHintTiers: WebFrameSource.keyHints)
      .legendRects(status, in: CGRect(origin: .zero, size: bar.size))
    guard let hit = rects.first(where: { $0.rect.contains(local) }), let digit = hit.key.first else { return }
    mark(digit)
  }

  func copySelection() {
    page.selectionText { [weak self] text in
      guard let self else { return }
      guard !text.isEmpty else { return show("Select text to copy") }
      copy(text, what: text.count == 1 ? "1 character" : "\(text.count) characters")
    }
  }

  /// Page text as it goes to the clipboard: without control characters (tabs and newlines stay), so pasting it into
  /// a terminal cannot send escapes or end a bracketed paste.
  nonisolated static func clipboardText(_ text: String) -> String {
    AgentPrompt.plain(text)
  }

  func copy(_ text: String, what: String) {
    if services.pasteboard.write(Self.clipboardText(text), markdown: false) {
      show("Copied \(what)", kind: .success)
    } else {
      show("Could not copy to the clipboard", kind: .error)
    }
  }

  // MARK: Pages and links

  func watch(_ url: URL) {
    watcher?.stop()
    watcher = nil
    guard services.watchesFiles else { return }
    watcher = FileWatcher(
      url: url, onChange: { [unowned self] in fileChanged() },
      onMissing: { [unowned self] in show("\(url.lastPathComponent) is missing; r to reload", kind: .error) })
  }

  func loaded(_ url: URL?) {
    if let url, url.isFileURL, url.standardizedFileURL.path != file.path {
      // Review belongs to the page it started on. A link is followed only when no marks are unsent, so review ends
      // quietly here, and the old page's lock is let go before the new page is set up.
      if reviewIsOn { endReview() }
      file = url.standardizedFileURL
      watch(file)
      onDocumentShown(file)
      refreshStatus()
    }
    trace("loaded \(url?.lastPathComponent ?? "")")
    if reviewIsOn || !marks.isEmpty { pushMarks(reportUnmatched: true) }
  }

  /// What the bar names after a link opens: a file's name, a web page's host, or the whole address for any other app.
  static func openedName(_ url: URL) -> String {
    if url.isFileURL { return url.lastPathComponent }
    guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return url.absoluteString }
    return url.host ?? url.absoluteString
  }

  func navigation(_ decision: NavigationDecision, _ url: URL?) {
    switch decision {
    case .openExternally(let target):
      if services.environment.openURL(target) {
        show("Opened \(Self.openedName(target))")
      } else {
        show("Could not open \(target.absoluteString)", kind: .error)
      }
    case .refuse(let reason):
      show(reason)
    case .allow, .cancel:
      break
    }
  }

  // MARK: Review

  /// `m`: on needs an agent in a Rex pane to send passes to; off asks before dropping marks.
  func toggleReview() {
    if reviewIsOn {
      guard marks.isEmpty else {
        confirmingDiscard = true
        return refreshStatus()
      }
      return endReview()
    }
    guard let ide, !ide.agentState().agents.isEmpty else { return show(Self.noAgentMessage) }
    guard ide.reviewAgent != nil else {
      return show("Several agents are connected: press A to choose the one reviews go to")
    }
    guard ide.reviewTarget != nil else { return show(ViewerInteraction.outsideRexMessage) }
    startReview()
  }

  func startReview() {
    let store = ReviewStore(draft: file)
    guard store.acquireLock(pid: getpid()) else { return show(ViewerHost.reviewLockedMessage, kind: .error) }
    reviewStore = store
    marks = QuoteMarks()
    if let saved = store.loadQuoteMarks() { marks = QuoteMarks(restoring: saved.marks) }
    savedMarks = marks
    do {
      try store.logLaunch(snapshot: pageSource() ?? "", about: store.about(pass: store.nextPass()))
    } catch {
      show("Could not write the review log", kind: .error)
    }
    pinReviewAgent()
    pushMarks(reportUnmatched: true)
    show(marks.isEmpty ? "Review on: select text, then press 1-9" : "Review on with \(marksCount) kept from before")
  }

  func endReview(discard: Bool = false) {
    if discard { reviewStore?.clearMarks() }
    reviewStore?.releaseLock()
    reviewStore = nil
    marks = QuoteMarks()
    savedMarks = marks
    pushMarks(reportUnmatched: false)
    refreshStatus()
  }

  func answerDiscard(_ key: Key) {
    confirmingDiscard = false
    if key == .char("y") || key == .char("Y") {
      endReview(discard: true)
      show("Review off; marks discarded")
    } else {
      refreshStatus()
    }
  }

  /// Review started with the only agent as its target: pin it, so another connecting does not change the target.
  func pinReviewAgent() {
    guard let ide, let agent = ide.reviewAgent, ide.agentState().choice != .agent(agent.id) else { return }
    ide.choose(.agent(agent.id))
  }

  /// `A`: reviews go to the next connected agent that runs in a Rex pane.
  func cycleAgent() {
    guard let ide else { return show(Self.noAgentMessage) }
    let agents = ide.agentState().agents.filter { $0.block != nil }
    guard !agents.isEmpty else { return show(Self.noAgentMessage) }
    let current = ide.reviewAgent.flatMap { agent in agents.firstIndex { $0.id == agent.id } }
    let next = agents[((current ?? -1) + 1) % agents.count]
    ide.choose(.agent(next.id))
    agentsChanged()
    show("Reviews go to \(next.title ?? next.block ?? "agent \(next.id)")", kind: .success)
  }

  func mark(_ digit: Character) {
    guard reviewIsOn else { return show("Press m to start review, then mark the selection") }
    guard let hotkey = hotkeys.first(where: { $0.key == String(digit) }) else { return }
    guard let selection else { return show("Select text to mark") }
    if hotkey.prompt != nil {
      noteField = ""
      pendingNote = (hotkey, selection)
      showNoteDialog()
      return
    }
    addMark(selection, hotkey: hotkey, note: nil)
  }

  func addMark(_ selector: QuoteSelector, hotkey: ReviewHotkey, note: String?) {
    marks.add(selector, type: hotkey.type, label: hotkey.label, note: note)
    saveMarks()
    page.clearSelection()
    selection = nil
    pushMarks(reportUnmatched: true)
    refreshStatus()
  }

  func removeLastMark() {
    guard reviewIsOn else { return }
    guard !marks.isEmpty else { return show("No marks") }
    marks.removeLast()
    saveMarks()
    pushMarks(reportUnmatched: false)
    refreshStatus()
  }

  func removeSelectedMarks() {
    guard reviewIsOn else { return }
    guard selection != nil else { return show("Select text to clear its marks") }
    page.marksInSelection { [weak self] seqs in
      guard let self else { return }
      guard !seqs.isEmpty else { return show("No marks in the selection") }
      marks.remove(seqs: Set(seqs))
      saveMarks()
      pushMarks(reportUnmatched: false)
      show(seqs.count == 1 ? "Removed 1 mark" : "Removed \(seqs.count) marks")
    }
  }

  /// Writes the marks if they changed, so a viewer that quits or dies keeps them for the next review of this page.
  func saveMarks() {
    guard let store = reviewStore, marks != savedMarks else { return }
    if marks.isEmpty {
      store.clearMarks()
      savedMarks = marks
    } else if (try? store.saveQuoteMarks(marks.marks, snapshot: "")) != nil {
      // No snapshot: a quote mark finds its passage by its text, so the file's source is not copied on every mark.
      savedMarks = marks
    } else {
      trace("review marks not saved \(store.marksFile.path)")
    }
  }

  /// Draws the marks in the page, finding each again by its quote. Marks whose text is gone are reported, and kept.
  func pushMarks(reportUnmatched: Bool) {
    var colors: [String: String] = [:]
    for hotkey in hotkeys { colors[hotkey.type] = hotkey.color }
    let count = marks.count
    page.setMarks(marks.marks, colors: colors) { [weak self] result in
      guard let self else { return }
      if reportUnmatched, !result.unmatched.isEmpty {
        let lost = result.unmatched.count
        show(
          lost == 1 ? "1 mark no longer matches the page" : "\(lost) marks no longer match the page", kind: .error)
      } else if count > 0, !result.drawn, !warnedNoHighlights {
        warnedNoHighlights = true
        show("This macOS cannot draw marks in a page; they are kept and sent")
      }
    }
  }

  /// The page's source, decoded as the browser would, read again only when the file changes.
  func pageSource() -> String? {
    sources.text(of: file)
  }

  // MARK: Notes

  func showNoteDialog() {
    guard let noteField, let pending = pendingNote else {
      source.noteDialog = nil
      transport.invalidate(pane: transport.viewport.contentRect)
      return settle()
    }
    var title = pending.hotkey.label
    while let last = title.last, last == "." || last == "\u{2026}" { title.removeLast() }
    source.noteDialog = NoteDialogContent(
      title: title.isEmpty ? "Note" : title, prompt: pending.hotkey.prompt ?? "", excerpt: pending.selector.exact,
      text: noteField, color: pending.hotkey.color)
    transport.invalidate(pane: transport.viewport.contentRect)
    settle()
  }

  func editNote(_ change: (inout String) -> Void) {
    guard var text = noteField else { return }
    change(&text)
    noteField = text
    showNoteDialog()
  }

  func handleNoteKey(_ key: Key) {
    switch key {
    case .escape:
      closeNote()
    case .enter:
      let note = (noteField ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let pending = pendingNote
      closeNote()
      if let pending, !note.isEmpty { addMark(pending.selector, hotkey: pending.hotkey, note: note) }
    case .backspace:
      editNote { if !$0.isEmpty { $0.removeLast() } }
    case .char(let character):
      editNote { $0.append(character) }
    default:
      break
    }
  }

  func closeNote() {
    noteField = nil
    pendingNote = nil
    showNoteDialog()
  }

  // MARK: Sending a pass

  /// `s`: writes the pass's edits file and log record and sends the handoff to the review agent's pane. A delivered
  /// pass clears the marks and review stays on for the next one; a pass that could not be delivered keeps the marks.
  func submitReview() {
    guard let store = reviewStore else { return show("Press m to start review") }
    guard !marks.isEmpty else { return show("No marks to send") }
    guard let editor else { return show(Self.noAgentMessage) }
    let text = pageSource() ?? ""
    let annotations = marks.marks.map { HTMLReviewAnnotation($0, source: text) }
    var pass = 0
    let result: ReviewSendResult
    do {
      result = try editor.sendReview(
        prompt: {
          pass = try store.submitHTML(
            action: .finish, annotations: annotations, launchText: text, finalText: text,
            about: store.about(pass: store.nextPass()))
          return AgentPrompt.htmlReview(draft: store.draft.path, edits: store.passEditsFile(pass).path, pass: pass)
        }, agent: ide?.reviewAgent)
    } catch {
      return show("Could not write the review files", kind: .error)
    }
    trace("review pass \(pass) \(result)")
    switch result {
    case .sent(let title):
      passDelivered()
      let agent = (title ?? agentTitle).map { " to \($0)" } ?? ""
      show("Pass \(pass) sent\(agent)", kind: .success)
    case .pasted(let dialog):
      passDelivered()
      let why = dialog ? "a dialog is open in the agent's pane" : "check the agent's pane"
      show("Pass \(pass) written but not submitted: \(why)")
    case .unreachable:
      show("Could not reach the agent's pane: pass \(pass) is saved, press s to resend", kind: .error)
    case .busy:
      show(ViewerHost.agentBusyMessage, kind: .error)
    case .notFound(let miss):
      show(miss.message, kind: .error)
    case .unreadable:
      show(ViewerHost.agentUnreadableMessage, kind: .error)
    case .noAgent:
      show(Self.noAgentMessage)
    }
  }

  /// A pass was delivered: its marks are cleared, in the page and on disk, and review stays on with its store, lock and
  /// pinned agent for the next pass.
  func passDelivered() {
    marks = QuoteMarks()
    saveMarks()
    pushMarks(reportUnmatched: false)
    refreshStatus()
  }

  // MARK: Agents

  /// An agent connected or left: the plug and the review agent's pane title follow.
  public func agentsChanged() {
    guard let ide else { return }
    let state = ide.agentState()
    connectedAgents = state.agents.count
    let target = ide.reviewAgent
    agentGeneration += 1
    let generation = agentGeneration
    let apply: @MainActor @Sendable (AgentPanes) -> Void = { [weak self] panes in
      guard let self, generation == agentGeneration else { return }
      agentTitle = target?.block.flatMap { panes.titles[$0] } ?? target?.title
      refreshStatus()
    }
    if let editor, let target, target.block != nil {
      editor.describeAgents([target], completion: apply)
    } else {
      apply(AgentPanes())
    }
  }
}
