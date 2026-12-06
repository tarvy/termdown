import CoreGraphics
import Foundation
import PDFKit
import TermDownCore
import TermDownInteraction
import TermDownRender

/// A run of text on one page: UTF-16 offsets into that page's text.
public struct PageRange: Hashable, Sendable, Comparable {
  public var page: Int
  public var range: Range<Int>

  public init(page: Int, range: Range<Int>) {
    self.page = page
    self.range = range
  }

  public static func < (lhs: PageRange, rhs: PageRange) -> Bool {
    (lhs.page, lhs.range.lowerBound, lhs.range.upperBound) < (rhs.page, rhs.range.lowerBound, rhs.range.upperBound)
  }
}

/// A PDF shown in the viewer: PDFKit reads, renders and hit-tests it; this keeps the place, the selection, find and
/// the review marks, and answers input with the same `InteractionEffect`s the Markdown interaction returns.
@MainActor
public final class PDFSession: DocumentSession {
  public static let lineRows = ViewerInteraction.lineRows
  public static let findLimit = 5000
  /// Pages find reads on the main thread while the rest of the text is still being read in the background.
  static let pagesReadForFind = 8

  struct Press {
    var start: CGPoint
    var anchor: (page: Int, point: CGPoint)
    var moved = false
    var count = 1
  }

  struct TimedMessage {
    var message: StatusMessage
    var expires: UInt64?
  }

  public let kind = DocumentKind.pdf
  public let file: URL
  public internal(set) var document: PDFDocument
  public internal(set) var layout: PDFPageLayout
  public internal(set) var geometry: ViewGeometry
  public internal(set) var backingScale: CGFloat
  public internal(set) var offset: CGFloat = 0
  public var timing = InteractionTiming()
  public var hotkeys: [ReviewHotkey]
  public var onRedraw: ((CGRect) -> Void)?
  public var onEffects: (([InteractionEffect]) -> Void)?
  /// The time for messages shown after background work, in the host's clock.
  public var clock: () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }
  /// Where `h` and Backspace go: the Markdown file the PDF was opened from.
  public let returnTo: URL?
  public var log: (String) -> Void = { _ in }
  /// Set when the PDF is the mirror copy of a file on another host: the bar and the copied path name the remote file,
  /// and keys that review, edit or pair an agent explain that they are not available, as in a remote Markdown preview.
  public var remote: RemoteOrigin?
  let environment: InteractionEnvironment
  let renderer: PDFPageRenderer
  let pdfCanvas: PDFCanvas
  var texts: [String?]
  let textReader = PDFTextReader()
  /// Every page's text is being read in the background.
  public internal(set) var isReadingText = false
  /// The version of the file `document` was read from, so the text read in the background is of the same one.
  var documentStamp: PDFTextReader.Stamp?
  /// Reads tried again in a row after one came back unusable.
  var textRetries = 0
  static let textRetryLimit = 3
  public static let readingTextMessage = "Reading the PDF\u{2026}"
  public static let noTextMessage = "The PDF has no text yet: marks wait for it"

  /// The marks are not yet anchored to the document's current text: they are not drawn until they are.
  public internal(set) var marksAwaitText = false
  /// How many marks were restored from disk, while they wait for the text to be anchored to.
  var restoring: Int?
  /// The find matches cover only the pages whose text was read when it ran.
  var findIsPartial = false
  var copyOnSelect: Bool

  public internal(set) var selection: [PageRange] = []
  var press: Press?
  var clicks: (time: UInt64, point: CGPoint, count: Int)?
  var pointer: CGPoint?
  var autoScrollDeadline: UInt64?
  var wheel = WheelAccelerator()
  /// Line rects in PDF space for each run of text asked about, so highlights cost PDFKit once.
  var lineRects: [PageRange: [CGRect]] = [:]

  public internal(set) var findField: String?
  public internal(set) var findQuery: String?
  public internal(set) var matches: [PageRange] = []
  public internal(set) var currentMatch: Int?
  var findBefore: (query: String?, offset: CGFloat)?
  var message: TimedMessage?

  var helpVisible = false
  var agentPicker: AgentPickerContent?
  var marksList: MarksListContent?
  public internal(set) var noteField: String?
  var pendingNote: (ranges: [PageRange], hotkey: ReviewHotkey)?
  public internal(set) var confirm: ReviewConfirm?

  public internal(set) var reviewIsOn = false
  public internal(set) var marks = PageMarks()
  var pass = 0
  public internal(set) var reviewAgent = ReviewAgentStatus(connected: 0, title: nil, chosen: false)
  var reviewPending = false

  /// Opens `url`, or nil when PDFKit cannot read it (missing, damaged or locked).
  public init?(
    url: URL, geometry: ViewGeometry, backingScale: CGFloat, palette: RenderPalette,
    environment: InteractionEnvironment, hotkeys: [ReviewHotkey] = ReviewHotkeys.load(), returnTo: URL? = nil,
    budget: Int = PDFPageRenderer.defaultBudget
  ) {
    let stamp = PDFTextReader.Stamp(url)
    guard let document = PDFDocument(url: url), !document.isLocked else { return nil }
    documentStamp = stamp
    file = url
    self.document = document
    self.geometry = geometry
    self.backingScale = backingScale
    self.environment = environment
    self.hotkeys = hotkeys
    self.returnTo = returnTo
    copyOnSelect = environment.copyOnSelect()
    texts = Array(repeating: nil, count: document.pageCount)
    layout = PDFPageLayout(pages: Self.geometries(of: document), width: geometry.width, backingScale: backingScale)
    renderer = PDFPageRenderer(url: url, budget: budget)
    pdfCanvas = PDFCanvas(palette: palette, backingScale: backingScale, layout: layout, renderer: renderer)
    pdfCanvas.highlights = { [unowned self] pages in MainActor.assumeIsolated { highlights(on: pages) } }
    renderer.onRendered = { [weak self] page in
      MainActor.assumeIsolated { self?.pageRendered(page) }
    }
    readAllText()
  }

  static func geometries(of document: PDFDocument) -> [PDFPageGeometry] {
    (0..<document.pageCount).map { index in
      guard let page = document.page(at: index) else { return PDFPageGeometry(box: .zero) }
      return PDFPageGeometry(box: page.bounds(for: .cropBox), rotation: page.rotation)
    }
  }

  public var canvas: DocumentCanvas { pdfCanvas }
  public var pageCount: Int { document.pageCount }
  public var pageHeight: CGFloat { layout.height }
  public var hasUnsentMarks: Bool { reviewIsOn && !marks.isEmpty }

  /// The page's text, read from PDFKit once.
  public func text(of page: Int) -> String {
    guard texts.indices.contains(page) else { return "" }
    if let text = texts[page] { return text }
    let text = document.page(at: page)?.string ?? ""
    texts[page] = text
    return text
  }

  public func close() {
    renderer.onRendered = nil
    renderer.reset()
    textReader.cancel()
    isReadingText = false
    autoScrollDeadline = nil
    onRedraw = nil
    onEffects = nil
  }

  func pageRendered(_ page: Int) {
    guard layout.frames.indices.contains(page) else { return }
    let shown = Set(layout.pages(in: visibleRect))
    renderer.trim(keeping: shown, focus: shown.min() ?? page)
    if shown.contains(page) { onRedraw?(layout.frames[page]) }
  }

  public var chrome: DocumentChrome {
    var dialog: NoteDialogContent?
    if let noteField, let pending = pendingNote {
      var title = pending.hotkey.label
      while let last = title.last, last == "." || last == "\u{2026}" { title.removeLast() }
      dialog = NoteDialogContent(
        title: title.isEmpty ? "Note" : title, prompt: pending.hotkey.prompt ?? "",
        excerpt: plainText(pending.ranges).split(whereSeparator: \.isWhitespace).joined(separator: " "),
        text: noteField, color: pending.hotkey.color)
    }
    return DocumentChrome(helpVisible: helpVisible, agentPicker: agentPicker, marksList: marksList, noteDialog: dialog)
  }

  public var nextDeadline: UInt64? {
    [message?.expires, autoScrollDeadline].compactMap { $0 }.min()
  }

  // MARK: Geometry and scrolling

  var visibleRect: CGRect {
    CGRect(x: 0, y: offset, width: geometry.width, height: geometry.contentHeight)
  }

  /// The page at the top of the view, as the status bar counts it.
  public var currentPage: Int {
    layout.frames.isEmpty ? 0 : layout.nearestPage(to: offset + min(geometry.contentHeight / 3, geometry.rowHeight * 4))
  }

  public var maximumOffset: CGFloat {
    let row = geometry.rowHeight
    let overflow = pageHeight - geometry.contentHeight
    guard overflow > 0 else { return 0 }
    return row > 0 ? (overflow / row).rounded(.up) * row : overflow
  }

  func snapped(_ target: CGFloat) -> CGFloat {
    let maximum = maximumOffset
    let clamped = target.isFinite ? min(max(target, 0), maximum) : (target > 0 ? maximum : 0)
    let row = geometry.rowHeight
    return row > 0 ? min((clamped / row).rounded() * row, maximum) : clamped
  }

  func setOffset(_ target: CGFloat, force: Bool = false) -> [InteractionEffect] {
    let next = snapped(target)
    guard next != offset || force else { return [] }
    let page = currentPage
    offset = next
    // Renders asked for pages more than a screen away are no longer worth drawing.
    let near = visibleRect.insetBy(dx: 0, dy: -geometry.contentHeight)
    renderer.keepRequests(for: Set(layout.pages(in: near)))
    return [.scroll(to: next)] + (page != currentPage ? [.redrawStatusBar] : [])
  }

  func scroll(by delta: CGFloat) -> [InteractionEffect] {
    setOffset(offset + delta)
  }

  func reveal(_ rect: CGRect, centered: Bool = false) -> [InteractionEffect] {
    let pad = geometry.rowHeight
    let height = geometry.contentHeight
    if rect.minY >= offset + pad * 0.5, rect.maxY <= offset + height - pad * 0.5 { return [] }
    if centered { return setOffset(rect.minY - height / 3) }
    if rect.minY < offset || rect.height > height - pad * 2 { return setOffset(rect.minY - pad) }
    return setOffset(rect.maxY - height + pad)
  }

  /// Scrolls so `page`'s top is at the top of the view.
  func goToPage(_ page: Int) -> [InteractionEffect] {
    guard layout.frames.indices.contains(page) else { return [] }
    return setOffset(layout.frames[page].minY - layout.gap)
  }

  public func resize(_ geometry: ViewGeometry, backingScale: CGFloat) -> [InteractionEffect] {
    guard geometry != self.geometry || backingScale != self.backingScale else { return [] }
    let relayout = geometry.width != self.geometry.width || backingScale != self.backingScale
    let anchor = layout.anchor(at: offset)
    self.geometry = geometry
    self.backingScale = backingScale
    pdfCanvas.backingScale = backingScale
    guard relayout else { return setOffset(offset, force: true) + [.redrawAll] }
    layout = PDFPageLayout(pages: layout.pages, width: geometry.width, backingScale: backingScale)
    pdfCanvas.layout = layout
    return [.layoutChanged] + setOffset(layout.offset(for: anchor), force: true) + [.redrawAll]
  }

  public func setPalette(_ palette: RenderPalette) -> [InteractionEffect] {
    pdfCanvas.palette = palette
    return [.redrawAll]
  }

  // MARK: Reloading

  /// Reads the file again: the place stays on the same page, the selection and an open note dialog go, and find runs
  /// again. The marks move to where their quotes are once the new text has been read in the background; a mark whose
  /// quote is gone is kept as unmatched and reported. A file that cannot be read, or has no pages, is one still being
  /// written: everything stays as it was until the next change.
  public func reload(at now: UInt64) -> [InteractionEffect] {
    let stamp = PDFTextReader.Stamp(file)
    guard let fresh = PDFDocument(url: file), !fresh.isLocked else {
      return show("Cannot read \(file.lastPathComponent)", kind: .error, at: now)
    }
    guard fresh.pageCount > 0 else {
      return show("\(file.lastPathComponent) has no pages yet", kind: .info, at: now)
    }
    let anchor = layout.anchor(at: offset)
    document = fresh
    documentStamp = stamp
    textRetries = 0
    texts = Array(repeating: nil, count: fresh.pageCount)
    lineRects = [:]
    layout = PDFPageLayout(pages: Self.geometries(of: fresh), width: geometry.width, backingScale: backingScale)
    pdfCanvas.layout = layout
    renderer.reset()
    selection = []
    press = nil
    autoScrollDeadline = nil
    // The dialog quotes text that may have changed; Enter would mark whatever is at the old place now.
    noteField = nil
    pendingNote = nil
    if !marks.isEmpty { marksAwaitText = true }
    readAllText()
    var effects: [InteractionEffect] = [.layoutChanged]
    effects += setOffset(layout.offset(for: anchor), force: true)
    if let query = findQuery, !query.isEmpty { loadMatches(query, near: offset) }
    return effects + [.redrawAll, .redrawStatusBar]
  }

  /// Starts reading every page's text in the background; `textRead` takes it from there.
  func readAllText() {
    isReadingText = true
    textReader.read(file, expecting: documentStamp) { [weak self] pages in self?.textRead(pages) }
  }

  func textRead(_ pages: [String]?) {
    isReadingText = false
    // Nil or another page count: the file changed under the reader. Its reload reads it again; in case none comes,
    // read again a few times while marks or find wait for the text.
    guard let pages, pages.count == pageCount else {
      if marksAwaitText || findIsPartial, textRetries < Self.textRetryLimit {
        textRetries += 1
        readAllText()
      }
      return
    }
    textRetries = 0
    for (index, text) in pages.enumerated() where texts[index] == nil { texts[index] = text }
    var effects: [InteractionEffect] = []
    if findIsPartial, let query = findQuery, !query.isEmpty {
      loadMatches(query, near: offset)
      effects += [.redrawAll, .redrawStatusBar]
    }
    effects += anchorMarks(to: pages, at: clock())
    if !effects.isEmpty { onEffects?(effects) }
  }

  /// Why marks cannot change while they wait for the text, or nil when they can.
  func waitingForText(at now: UInt64) -> [InteractionEffect]? {
    guard marksAwaitText else { return nil }
    return show(isReadingText ? Self.readingTextMessage : Self.noTextMessage, kind: .info, at: now)
  }

  /// Moves the marks waiting for the text to where their quotes are in `pages`, and says which no longer match.
  /// Pages with no text at all are a document still being written: the marks wait for the next version.
  func anchorMarks(to pages: [String], at now: UInt64) -> [InteractionEffect] {
    guard marksAwaitText else { return [] }
    if pages.allSatisfy({ $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
      log("pdf \(file.lastPathComponent): no text; \(marks.count) mark(s) kept as they were")
      return show("\(file.lastPathComponent) has no text yet: marks kept as they were", kind: .info, at: now)
    }
    marksAwaitText = false
    let restored = restoring
    restoring = nil
    let unmatched = marks.reanchor(in: pages)
    refreshMarksList()
    let quotes = unmatched.map { Self.logQuote($0.quote) }.joined(separator: ", ")
    if !unmatched.isEmpty {
      log("pdf \(file.lastPathComponent): \(unmatched.count) mark(s) no longer match: \(quotes)")
    }
    let effects: [InteractionEffect] = [.redrawAll, .redrawStatusBar]
    let one = unmatched.count == 1
    let noLonger = one ? "no longer matches" : "no longer match"
    if restored != nil {
      var text = marks.isEmpty ? "" : "Restored \(marksCount) from your last review"
      if !unmatched.isEmpty { text += "; \(unmatched.count) \(noLonger) the PDF: \(quotes)" }
      return effects + (text.isEmpty ? [] : show(text, kind: unmatched.isEmpty ? .info : .error, at: now))
    }
    guard !unmatched.isEmpty else { return effects }
    let count = one ? "1 mark" : "\(unmatched.count) marks"
    let until = one ? "it does" : "they do"
    return effects + show("\(count) \(noLonger) the PDF, kept until \(until): \(quotes)", kind: .error, at: now)
  }

  /// A quote as it may go in a log or the status bar: on one line, shortened, without control characters.
  static func logQuote(_ text: String) -> String {
    let flat = MarksListRow.quote(of: text)
    let clean = String(
      String.UnicodeScalarView(flat.unicodeScalars.filter { $0.properties.generalCategory != .control }))
    return "\"\(clean)\""
  }

  // MARK: Text and highlights

  /// The text of each run, joined with line breaks between runs.
  func plainText(_ ranges: [PageRange]) -> String {
    ranges.compactMap { run -> String? in
      let text = self.text(of: run.page) as NSString
      guard run.range.upperBound <= text.length else { return nil }
      return text.substring(with: NSRange(location: run.range.lowerBound, length: run.range.count))
    }.joined(separator: "\n")
  }

  /// The lines a run of text covers, in view pixels.
  func viewRects(_ run: PageRange) -> [CGRect] {
    guard layout.frames.indices.contains(run.page) else { return [] }
    let rects: [CGRect]
    if let cached = lineRects[run] {
      rects = cached
    } else {
      var found: [CGRect] = []
      if let page = document.page(at: run.page),
        let selection = page.selection(for: NSRange(location: run.range.lowerBound, length: run.range.count))
      {
        found = selection.selectionsByLine().map { $0.bounds(for: page) }.filter { !$0.isEmpty }
      }
      lineRects[run] = found
      rects = found
    }
    return rects.map { layout.viewRect(page: run.page, $0).insetBy(dx: -1, dy: -1).integral }
  }

  func highlights(on pages: [Int]) -> [PDFHighlight] {
    let shown = Set(pages)
    var result: [PDFHighlight] = []
    for mark in marks.marks where !marksAwaitText && !mark.isUnmatched && shown.contains(mark.page) {
      let color = parseHexColor(hotkeys.first { $0.type == mark.type }?.color ?? "") ?? RGB(hex: 0x9ca3af)
      result.append(PDFHighlight(kind: .mark(color), rects: viewRects(PageRange(page: mark.page, range: mark.range))))
    }
    for (index, match) in matches.enumerated() where shown.contains(match.page) {
      result.append(PDFHighlight(kind: index == currentMatch ? .currentMatch : .match, rects: viewRects(match)))
    }
    for run in selection where shown.contains(run.page) {
      result.append(PDFHighlight(kind: .selection, rects: viewRects(run)))
    }
    return result
  }

  /// One redraw per page a set of runs touches, covering their lines.
  func redraws(_ runs: [PageRange]) -> [InteractionEffect] {
    var bands: [Int: CGRect] = [:]
    for run in runs {
      for rect in viewRects(run) { bands[run.page] = bands[run.page]?.union(rect) ?? rect }
    }
    let visible = visibleRect
    return bands.values.filter { $0.intersects(visible) }.map { .redraw($0.insetBy(dx: -4, dy: -4)) }
  }

  // MARK: Status

  public var status: StatusBarContent {
    var shown = message?.message
    if let confirm { shown = StatusMessage(confirm.prompt) }
    if shown == nil, let findQuery, !findQuery.isEmpty {
      shown =
        matches.isEmpty
        ? StatusMessage("No matches", kind: .find)
        : StatusMessage(
          "\((currentMatch ?? 0) + 1)/\(matches.count)\(matches.count >= Self.findLimit ? "+" : "")", kind: .find)
    }
    var name = file.lastPathComponent
    var folder = ViewerInteraction.abbreviatedFolder(file.deletingLastPathComponent().path)
    if let remote {
      let remotePath = remote.path as NSString
      name = remotePath.lastPathComponent
      folder = remote.host + ":" + ViewerInteraction.abbreviatedFolder(remotePath.deletingLastPathComponent, home: "")
    }
    return StatusBarContent(
      fileName: name,
      folder: folder,
      progress: ScrollProgress(offset: offset, viewport: geometry.contentHeight, content: pageHeight),
      message: shown, findField: findField, editor: "Page \(min(currentPage + 1, max(pageCount, 1)))/\(pageCount)",
      agent: reviewAgent.connected == 0 ? nil : reviewAgent.title ?? "",
      review: reviewIsOn ? ReviewBarContent(legend: ViewerInteraction.reviewLegend(hotkeys), marks: marks.count) : nil)
  }

  public func show(_ text: String, kind: StatusMessage.Kind, at now: UInt64) -> [InteractionEffect] {
    let duration: UInt64 =
      switch kind {
      case .success: timing.successNanoseconds
      case .error: timing.errorNanoseconds
      case .info, .find: timing.infoNanoseconds
      }
    message = TimedMessage(message: StatusMessage(text, kind: kind), expires: now + duration)
    return [.redrawStatusBar]
  }

  public func clearMessage(_ text: String) -> [InteractionEffect] {
    guard message?.message.text == text else { return [] }
    message = nil
    return [.redrawStatusBar]
  }

  public func tick(at now: UInt64) -> [InteractionEffect] {
    var effects: [InteractionEffect] = []
    if let expires = message?.expires, now >= expires {
      message = nil
      effects.append(.redrawStatusBar)
    }
    if let deadline = autoScrollDeadline, now >= deadline { effects += autoScroll(at: now) }
    return effects
  }

  // MARK: Find

  func openFind() -> [InteractionEffect] {
    findBefore = (findQuery, offset)
    findField = ""
    return [.redrawStatusBar]
  }

  func handleFindField(_ key: Key, at now: UInt64) -> [InteractionEffect] {
    switch key {
    case .char(let character):
      findField?.append(character)
      return updateFind(findField ?? "")
    case .backspace:
      if findField?.isEmpty == true { return cancelFind() }
      findField?.removeLast()
      return updateFind(findField ?? "")
    case .enter:
      let query = findField ?? ""
      findField = nil
      findBefore = nil
      return query.isEmpty ? closeFind() : [.redrawStatusBar]
    case .escape:
      return cancelFind()
    case .ctrl("c"), .ctrl("q"):
      return [.quit]
    default:
      return []
    }
  }

  func cancelFind() -> [InteractionEffect] {
    let before = findBefore
    findField = nil
    findBefore = nil
    var effects = closeFind()
    if let before {
      if let query = before.query { effects += updateFind(query) }
      effects += setOffset(before.offset)
    }
    return effects
  }

  func closeFind() -> [InteractionEffect] {
    let old = matches
    findField = nil
    findQuery = nil
    matches = []
    currentMatch = nil
    return redraws(old) + [.redrawStatusBar]
  }

  /// Every match of `query` in the document, in page order, case-insensitive unless the query has a capital (as
  /// Markdown's find), with the current one the first at or below `top`.
  func loadMatches(_ query: String, near top: CGFloat) {
    let options: NSString.CompareOptions =
      ViewerInteraction.isCaseSensitive(query) ? [.literal] : [.caseInsensitive, .diacriticInsensitive]
    var found: [PageRange] = []
    // While the text is read in the background, only a few unread pages are read here, nearest the view first; the
    // matches are found again once all of it is in.
    let topPage = layout.frames.isEmpty ? 0 : layout.nearestPage(to: top)
    var unread = Set((0..<pageCount).filter { texts[$0] == nil })
    if isReadingText {
      unread.subtract(unread.sorted { abs($0 - topPage) < abs($1 - topPage) }.prefix(Self.pagesReadForFind))
    } else {
      unread = []
    }
    findIsPartial = !unread.isEmpty
    pages: for page in 0..<pageCount where !unread.contains(page) {
      let text = self.text(of: page) as NSString
      var search = NSRange(location: 0, length: text.length)
      while search.length > 0 {
        let match = text.range(of: query, options: options, range: search)
        guard match.location != NSNotFound, match.length > 0 else { break }
        found.append(PageRange(page: page, range: match.location..<(match.location + match.length)))
        if found.count >= Self.findLimit { break pages }
        let next = match.location + match.length
        search = NSRange(location: next, length: text.length - next)
      }
    }
    matches = found
    currentMatch = found.isEmpty ? nil : found.firstIndex { $0.page >= topPage } ?? 0
  }

  func updateFind(_ query: String) -> [InteractionEffect] {
    let old = matches
    findQuery = query
    matches = []
    currentMatch = nil
    guard !query.isEmpty else { return redraws(old) + [.redrawStatusBar] }
    loadMatches(query, near: findBefore?.offset ?? offset)
    var effects = redraws(old) + revealCurrentMatch()
    effects += redraws(matches.filter { layout.pages(in: visibleRect).contains($0.page) })
    return effects + [.redrawStatusBar]
  }

  func stepMatch(forward: Bool, at now: UInt64) -> [InteractionEffect] {
    guard findQuery != nil else { return show("No search; / to search", kind: .info, at: now) }
    guard !matches.isEmpty else { return show("No matches", kind: .find, at: now) }
    let old = currentMatch
    currentMatch = cycle(from: old, count: matches.count, forward: forward)
    let changed = [old, currentMatch].compactMap { $0 }.map { matches[$0] }
    return redraws(changed) + revealCurrentMatch() + [.redrawStatusBar]
  }

  func revealCurrentMatch() -> [InteractionEffect] {
    guard let index = currentMatch, matches.indices.contains(index) else { return [] }
    let match = matches[index]
    let rect = viewRects(match).first ?? layout.frames[match.page]
    return reveal(rect, centered: true)
  }
}
