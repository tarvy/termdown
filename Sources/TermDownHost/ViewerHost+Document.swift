import CoreGraphics
import Foundation
import TermDownCore
import TermDownDisplay
import TermDownInteraction
import TermDownPDF
import TermDownRender

/// Showing a document kind other than Markdown (a PDF) in the viewer. The kind's `DocumentSession` takes the input and
/// draws the page area; the host keeps doing the rest (display, theme, agents, review files) as it does for Markdown.
/// The Markdown interaction stays as it was underneath, so `h` goes back to it unchanged.
extension ViewerHost {
  /// What an editor request says while a document that cannot be edited is shown.
  static let pdfEditRefusal = "A PDF is shown as it is: leave it to edit the Markdown"

  /// The session for a paged kind, or nil when the file cannot be read as one.
  func makeDocument(_ url: URL, returnTo: URL?) -> DocumentSession? {
    switch DocumentKind(url: url) {
    case .pdf:
      let viewport = transport.viewport
      let session = PDFSession(
        url: url, geometry: Self.geometry(viewport), backingScale: backingScale, palette: palette,
        environment: services.environment, hotkeys: interaction.reviewHotkeys, returnTo: returnTo)
      session?.log = services.log
      session?.clock = { Self.now() }
      session?.remote = interaction.remote
      return session
    case .markdown, .html, nil:
      return nil
    }
  }

  /// Shows a paged document, replacing one already shown. False (with a message) when it cannot be read.
  @discardableResult
  func showDocument(_ url: URL) -> Bool {
    // Back goes to Markdown only; the interaction holds a paged file when it stood in for one that could not be read.
    let returnTo = document?.returnTo ?? interaction.file.flatMap { DocumentKind(url: $0)?.isPaged == true ? nil : $0 }
    guard let session = makeDocument(url, returnTo: returnTo) else {
      showStatus(Self.cannotRead(url), kind: .error)
      return false
    }
    leaveDocument(redraw: false)
    trace("document \(session.kind.rawValue) \(url.lastPathComponent)")
    let shown = ObjectIdentifier(session)
    session.onRedraw = { [weak self] rect in
      guard let self, let document = self.document, ObjectIdentifier(document) == shown else { return }
      if !self.inRelayout, !rect.isEmpty { self.transport.invalidate(page: rect) }
      self.settle()
    }
    session.onEffects = { [weak self] effects in
      guard let self, let document = self.document, ObjectIdentifier(document) == shown else { return }
      self.performDocument(effects)
      self.settle()
    }
    document = session
    source.canvas = session.canvas
    refreshReviewAgent()
    var viewport = transport.viewport
    viewport.setPageHeight(session.pageHeight)
    viewport.scroll(to: 0)
    transport.replaceViewport(viewport)
    syncDocumentFrame()
    transport.invalidateAll()
    watch(url)
    return true
  }

  /// Back to the Markdown interaction underneath, as it was, at the pane's current size.
  func leaveDocument(redraw: Bool = true) {
    guard let document else { return }
    keepDocumentReviewSafe()
    releaseDocumentReview()
    document.close()
    self.document = nil
    source.canvas = nil
    guard redraw else { return }
    let viewport = transport.viewport
    services.images.setDisplayWidth(viewport.frameWidth)
    perform(interaction.setBackingScale(backingScale))
    perform(interaction.resize(Self.geometry(viewport)))
    if interaction.layout != nil { layoutChanged() }
    var shown = transport.viewport
    shown.setPageHeight(interaction.pageHeight)
    shown.scroll(to: interaction.offset)
    transport.replaceViewport(shown)
    syncFrameSource()
    transport.invalidateAll()
    if let file = interaction.file { watch(file) } else { watcher?.stop() }
  }

  /// The file shown is a paged kind that could not be read when it was opened: try it again. True when it is one (shown
  /// now, or still unreadable), so its bytes are never read as Markdown.
  func retryDocument() -> Bool {
    guard document == nil, let file = interaction.file, DocumentKind(url: file)?.isPaged == true else { return false }
    if showDocument(file) { onDocumentShown(file) }
    return true
  }

  /// `load` for a paged kind, and for the Markdown file a paged document was opened from. True when handled here.
  func loadDocument(_ url: URL) -> Bool {
    if DocumentKind(url: url)?.isPaged == true {
      if showDocument(url) { onDocumentShown(url) }
      return true
    }
    guard document != nil else { return false }
    if let file = interaction.file, canonicalPath(file.path) == canonicalPath(url.path) {
      leaveDocument()
      // It was not watched while the document was shown: read it again, keeping the place, unless it shows the
      // editor's unsaved text, which stayed up to date meanwhile.
      if !interaction.liveBuffer { reloadMarkdown() }
      onDocumentShown(file)
      return true
    }
    leaveDocument()
    return false
  }

  /// `open` (a click, `termdown open`) for a paged kind: the same file reloads, another replaces it. True when
  /// handled here; a Markdown file while a paged one is shown leaves it first and returns false.
  func openDocument(_ url: URL) -> Bool {
    if DocumentKind(url: url)?.isPaged == true {
      if let document, canonicalPath(document.file.path) == canonicalPath(url.path) {
        performDocument(document.reload(at: Self.now()))
      } else if showDocument(url) {
        onDocumentShown(url)
      }
      return true
    }
    if document != nil { leaveDocument() }
    return false
  }

  /// `termdown review` for a paged kind: show it, then ask for review the way `m` does.
  func reviewDocument(_ url: URL) -> Bool {
    guard DocumentKind(url: url)?.isPaged == true else {
      if document != nil { leaveDocument() }
      return false
    }
    if document.map({ canonicalPath($0.file.path) != canonicalPath(url.path) }) ?? true {
      guard showDocument(url) else { return true }
      onDocumentShown(url)
    }
    if let document { performDocument(document.requestReview(at: Self.now())) }
    return true
  }

  // MARK: Effects

  /// Effects the Markdown interaction returns that draw its page; dropped while another kind is shown.
  static func drawsMarkdown(_ effect: InteractionEffect) -> Bool {
    switch effect {
    case .scroll, .redraw, .redrawStatusBar, .redrawAll, .layoutChanged, .regionScrolled, .pointerShape: true
    default: false
    }
  }

  func performDocument(_ effects: [InteractionEffect]) {
    for effect in effects { performDocument(effect) }
    keepDocumentReviewSafe()
  }

  func performDocument(_ effect: InteractionEffect) {
    guard let document else { return }
    switch effect {
    case .scroll(let offset):
      trace("scroll \(offset)")
      if !inRelayout { transport.scroll(to: offset) }
      source.status = document.status
    case .redraw(let rect):
      syncDocumentFrame()
      if !inRelayout, !rect.isEmpty { transport.invalidate(page: rect) }
    case .redrawStatusBar:
      source.status = document.status
      if !inRelayout { transport.invalidateStatusBar() }
    case .redrawAll:
      syncDocumentFrame()
      if !inRelayout { transport.invalidateAll() }
    case .layoutChanged:
      trace("layout \(document.file.lastPathComponent) height \(document.pageHeight)")
      if !inRelayout {
        var viewport = transport.viewport
        viewport.setPageHeight(document.pageHeight)
        transport.replaceViewport(viewport)
      }
    case .writeClipboard(let text, let markdown):
      trace("clipboard \(text.count) characters")
      if !services.pasteboard.write(text, markdown: markdown) {
        showStatus("Could not copy to the clipboard", kind: .error)
      }
    case .pointerShape(let shape):
      services.output.write(TerminalSequences.pointerShape(shape))
    case .loadDocument(let url):
      trace("load \(url.lastPathComponent)")
      load(url)
    case .reload:
      watcher?.rearmIfNeeded()
      performDocument(document.reload(at: Self.now()))
      requestTheme(.reload)
    case .quit:
      flushEdits()
      keepDocumentReviewSafe()
      releaseDocumentReview()
      releaseReviewLock()
      closeChanges()
      onQuit()
    case .openAgentPicker:
      openAgentPicker()
    case .chooseReviewAgent:
      openAgentPicker(forReview: true)
    case .chooseAgent(let action):
      chooseAgent(action)
    case .reviewLaunched:
      launchDocumentReview()
    case .submitReview:
      submitDocumentReview()
    default:
      break
    }
  }

  func syncDocumentFrame() {
    guard let document else { return }
    let chrome = document.chrome
    source.canvas = document.canvas
    source.showsHelp = chrome.helpVisible
    source.editorPicker = nil
    source.agentPicker = chrome.agentPicker
    source.marksList = chrome.marksList
    source.noteDialog = chrome.noteDialog
    source.status = document.status
  }

  /// A status message for whichever document is shown.
  func showStatus(_ text: String, kind: StatusMessage.Kind) {
    if let document {
      performDocument(document.show(text, kind: kind, at: Self.now()))
    } else {
      perform(interaction.show(text, kind: kind, at: Self.now()))
    }
  }

  var agentPickerShown: Bool {
    if let document { return document.chrome.agentPicker != nil }
    return interaction.agentPicker != nil
  }

  func relayoutDocument(_ size: PaneSize, _ old: DisplayViewport) -> DisplayViewport {
    inRelayout = true
    defer { inRelayout = false }
    if size != PaneNudge.placeholder, size.pixelHeight > 0 {
      backingScale = Self.backingScale(for: size, services: services)
    }
    var viewport = DisplayViewport(
      size: size, backingScale: backingScale, pageHeight: old.pageHeight, offset: old.offset)
    guard let document else { return viewport }
    performDocument(document.resize(Self.geometry(viewport), backingScale: backingScale))
    viewport.setPageHeight(document.pageHeight)
    viewport.scroll(to: document.offset)
    syncDocumentFrame()
    return viewport
  }

  // MARK: Review

  /// Review turned on for a paged document: take the draft's review lock and restore marks an earlier viewer left.
  func launchDocumentReview() {
    guard let document else { return }
    let store = ReviewStore(draft: document.file)
    guard store.acquireLock(pid: getpid()) else {
      performDocument(document.cancelReview(message: Self.reviewLockedMessage, at: Self.now()))
      return
    }
    documentReview = (store, [])
    document.setReviewPass(store.nextPass() - 1)
    pinReviewAgent()
    if let saved = store.loadPageMarks(kind: document.kind), !saved.isEmpty {
      documentReview?.saved = saved
      performDocument(document.restoreMarks(saved, at: Self.now()))
    }
    trace("review launch \(document.kind.rawValue) \(store.directory.path)")
  }

  /// After any batch of document effects: write the marks when they changed (removing the file when none are left),
  /// and let go of the lock once review is off.
  func keepDocumentReviewSafe() {
    guard let document, var session = documentReview else { return }
    let marks = document.savedMarks
    if marks != session.saved {
      if marks.isEmpty {
        session.store.clearMarks()
        session.saved = marks
      } else if (try? session.store.savePageMarks(marks, kind: document.kind)) != nil {
        session.saved = marks
      } else {
        trace("review marks not saved \(session.store.marksFile.path)")
      }
    }
    if document.reviewIsOn {
      documentReview = session
    } else {
      session.store.releaseLock()
      documentReview = nil
    }
  }

  func releaseDocumentReview() {
    documentReview?.store.releaseLock()
    documentReview = nil
  }

  /// `s` on a paged document: write the pass file and send the hand-off, as `submitReview` does for Markdown.
  func submitDocumentReview() {
    guard let document else { return }
    guard let editor else { return showStatus(ViewerInteraction.noAgentMessage, kind: .info) }
    let store = ReviewStore(draft: document.file)
    let annotations = document.passAnnotations(draft: store.draft.path)
    let kind = document.kind
    var pass = 0
    let result: ReviewSendResult
    do {
      result = try editor.sendReview(
        prompt: { [self] in
          pass = try store.submitPages(
            action: .finish, kind: kind, annotations: annotations, about: store.about(pass: store.nextPass()))
          let edits = store.passEditsFile(pass)
          trace("review pass \(pass) \(kind.rawValue) \(edits.path)")
          return AgentPrompt.pagedReview(draft: store.draft.path, edits: edits.path, pass: pass, kind: kind)
        }, agent: ide?.reviewAgent)
    } catch {
      return showStatus("Could not write the review files", kind: .error)
    }
    switch result {
    case .sent(let title):
      performDocument(document.reviewSubmitted(pass: pass))
      let agent = (title ?? document.reviewAgent.title).map { " to \($0)" } ?? ""
      showStatus("Pass \(pass) sent\(agent)", kind: .success)
    case .pasted(let dialog):
      performDocument(document.reviewSubmitted(pass: pass))
      let why = dialog ? "a dialog is open in the agent's pane" : "check the agent's pane"
      showStatus("Pass \(pass) written but not submitted: \(why)", kind: .info)
    case .unreachable:
      showStatus("Could not reach the agent's pane: pass \(pass) is saved, press s to resend", kind: .error)
    case .busy:
      showStatus(Self.agentBusyMessage, kind: .error)
    case .notFound(let miss):
      showStatus(miss.message, kind: .error)
    case .unreadable:
      showStatus(Self.agentUnreadableMessage, kind: .error)
    case .noAgent:
      showStatus(ViewerInteraction.noAgentMessage, kind: .info)
    }
  }
}
