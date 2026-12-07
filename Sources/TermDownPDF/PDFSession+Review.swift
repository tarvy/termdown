import CoreGraphics
import Foundation
import TermDownCore
import TermDownInteraction
import TermDownRender

/// Review on a PDF: the same keys, agent rules and pass flow as Markdown, with marks kept as page ranges and quotes.
extension PDFSession {
  /// A selection that is only figures and punctuation is not marked, as in Markdown.
  static func looksNumeric(_ text: String) -> Bool {
    let allowed = Set(".,:;%$€£+-/()")
    return !text.isEmpty && text.utf16.count <= 24
      && text.allSatisfy { ("0"..."9").contains($0) || $0.isWhitespace || allowed.contains($0) }
  }

  /// The selection's runs that hold more than whitespace.
  var markableSelection: [PageRange] {
    selection.filter { !plainText([$0]).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
  }

  /// A digit with review on marks the selection with that hotkey; a hotkey that takes a note asks for it first.
  func markSelection(digit: Character, at now: UInt64) -> [InteractionEffect] {
    guard reviewIsOn, let hotkey = hotkeys.first(where: { $0.key == String(digit) }) else { return [] }
    if let waiting = waitingForText(at: now) { return waiting }
    let runs = markableSelection
    guard !runs.isEmpty else { return show("Select text to mark", kind: .info, at: now) }
    if Self.looksNumeric(plainText(runs)) { return [] }
    if hotkey.prompt != nil {
      pendingNote = (runs, hotkey)
      noteField = ""
      helpVisible = false
      return [.redrawAll]
    }
    return addMarks(runs, hotkey: hotkey, note: nil, at: now)
  }

  /// One mark per page the selection covers, so each names its own page.
  func addMarks(_ runs: [PageRange], hotkey: ReviewHotkey, note: String?, at now: UInt64) -> [InteractionEffect] {
    var added: [PageRange] = []
    for run in runs {
      if marks.add(
        page: run.page, range: run.range, in: text(of: run.page), type: hotkey.type, label: hotkey.label, note: note)
        != nil
      {
        added.append(run)
      }
    }
    guard !added.isEmpty else { return [] }
    // The selection is spent; a repeated digit then asks for a new one.
    return redraws(added) + setSelection([]) + show("\(hotkey.label): \(marksCount)", kind: .info, at: now)
      + refreshedList()
  }

  var marksCount: String { marks.count == 1 ? "1 mark" : "\(marks.count) marks" }

  func handleNoteField(_ key: Key, at now: UInt64) -> [InteractionEffect] {
    switch key {
    case .char(let character):
      noteField?.append(character)
    case .backspace:
      if noteField?.isEmpty == false { noteField?.removeLast() }
    case .enter:
      let note = (noteField ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let pending = pendingNote
      noteField = nil
      pendingNote = nil
      guard !note.isEmpty, let pending else { return [.redrawAll] }
      return [.redrawAll] + addMarks(pending.ranges, hotkey: pending.hotkey, note: note, at: now)
    case .escape:
      noteField = nil
      pendingNote = nil
    case .ctrl("c"), .ctrl("q"):
      return [.quit]
    default:
      return []
    }
    return [.redrawAll]
  }

  func removeLastMark(at now: UInt64) -> [InteractionEffect] {
    guard reviewIsOn else { return [] }
    guard let last = marks.marks.last else { return show("No marks", kind: .info, at: now) }
    marks.removeLast()
    return redraws([PageRange(page: last.page, range: last.range)])
      + show("Removed \(last.label): \(marksCount)", kind: .info, at: now) + refreshedList()
  }

  func removeSelectedMarks(at now: UInt64) -> [InteractionEffect] {
    guard reviewIsOn else { return [] }
    guard !selection.isEmpty else { return show("Select text to clear its marks", kind: .info, at: now) }
    if let waiting = waitingForText(at: now) { return waiting }
    var removed: [PageMark] = []
    for run in selection { removed += marks.remove(page: run.page, overlapping: run.range) }
    guard !removed.isEmpty else { return show("No marks in the selection", kind: .info, at: now) }
    return redraws(removed.map { PageRange(page: $0.page, range: $0.range) })
      + show("Cleared \(removed.count): \(marksCount)", kind: .info, at: now) + refreshedList()
  }

  // MARK: Review on and off

  func toggleReview(at now: UInt64) -> [InteractionEffect] {
    if reviewIsOn {
      guard !marks.isEmpty else { return stopReview(at: now) }
      return confirmDiscard(.discardAndStop)
    }
    return gateReview(at: now) ?? startReview(at: now)
  }

  /// Why review cannot start now, as Markdown says it, or nil when it can.
  func gateReview(at now: UInt64) -> [InteractionEffect]? {
    if reviewAgent.connected == 0 { return show(ViewerInteraction.noAgentMessage, kind: .info, at: now) }
    if reviewAgent.outsideRex { return show(ViewerInteraction.outsideRexMessage, kind: .info, at: now) }
    if !reviewAgent.chosen { return [.chooseReviewAgent] }
    return nil
  }

  public func requestReview(at now: UInt64) -> [InteractionEffect] {
    if let remote { return show(ViewerInteraction.remoteReviewMessage(remote.host), kind: .info, at: now) }
    if reviewIsOn {
      reviewPending = false
      return show("Review is already on", kind: .info, at: now)
    }
    if reviewAgent.connected == 0 {
      reviewPending = true
      return show(ViewerInteraction.noAgentMessage, kind: .info, at: now)
    }
    return gateReview(at: now) ?? startReview(at: now)
  }

  public func awaitReviewAgent() {
    if !reviewIsOn { reviewPending = true }
  }

  public func startReview(at now: UInt64) -> [InteractionEffect] {
    reviewPending = false
    if let remote { return show(ViewerInteraction.remoteReviewMessage(remote.host), kind: .info, at: now) }
    reviewIsOn = true
    return [.reviewLaunched, .redrawStatusBar]
      + show("Review on: select text, then 1-9 to mark, s to send", kind: .info, at: now)
  }

  public func setReviewPass(_ pass: Int) {
    self.pass = pass
  }

  public func restoreMarks(_ saved: [PageMark], at now: UInt64) -> [InteractionEffect] {
    guard reviewIsOn, marks.isEmpty, !saved.isEmpty else { return [] }
    marks = PageMarks(restoring: saved)
    guard !marks.isEmpty else { return [] }
    restoring = marks.count
    marksAwaitText = true
    if !isReadingText {
      if texts.allSatisfy({ $0 != nil }) { return anchorMarks(to: texts.map { $0 ?? "" }, at: now) }
      readAllText()
    }
    return [.redrawStatusBar]
  }

  public func cancelReview(message: String, at now: UInt64) -> [InteractionEffect] {
    endReview() + show(message, kind: .info, at: now)
  }

  func stopReview(at now: UInt64) -> [InteractionEffect] {
    endReview() + show("Review off", kind: .info, at: now)
  }

  func endReview() -> [InteractionEffect] {
    let redraws = redraws(marks.marks.map { PageRange(page: $0.page, range: $0.range) })
    let listOpen = marksList != nil
    reviewIsOn = false
    marks.removeAll()
    confirm = nil
    marksList = nil
    return redraws + (listOpen ? [.redrawAll] : []) + [.redrawStatusBar]
  }

  public func setReviewAgent(_ status: ReviewAgentStatus, at now: UInt64) -> [InteractionEffect] {
    guard status != reviewAgent else { return [] }
    reviewAgent = status
    guard reviewPending, status.chosen else { return [.redrawStatusBar] }
    if reviewIsOn {
      reviewPending = false
      return [.redrawStatusBar]
    }
    return [.redrawStatusBar] + startReview(at: now)
  }

  func confirmDiscard(_ action: ConfirmAction) -> [InteractionEffect] {
    confirm = ReviewConfirm(prompt: "Discard \(marksCount)? y / n", action: action)
    return [.redrawStatusBar]
  }

  func handleConfirm(_ key: Key, at now: UInt64) -> [InteractionEffect] {
    guard let pending = confirm else { return [] }
    switch key {
    case .char("y"):
      confirm = nil
      switch pending.action {
      case .discardAndStop: return stopReview(at: now)
      case .discardAndQuit: return endReview() + [.quit]
      case .discardAndOpen(let url): return endReview() + [.loadDocument(url)]
      }
    case .char("n"), .escape:
      confirm = nil
      return [.redrawStatusBar]
    case .ctrl("c"), .ctrl("q"):
      return [.quit]
    default:
      return []
    }
  }

  // MARK: Sending

  func submitReview(at now: UInt64) -> [InteractionEffect] {
    guard reviewIsOn else { return show("Review is off: m starts it", kind: .info, at: now) }
    if marks.isEmpty { return show("Nothing to send: mark text first", kind: .info, at: now) }
    if let waiting = waitingForText(at: now) { return waiting }
    if reviewAgent.connected == 0 { return show(ViewerInteraction.noAgentMessage, kind: .info, at: now) }
    if reviewAgent.outsideRex { return show(ViewerInteraction.outsideRexMessage, kind: .info, at: now) }
    if !reviewAgent.chosen { return show("Choose one agent for the review: press A", kind: .info, at: now) }
    return [.submitReview]
  }

  public var savedMarks: [PageMark] { marks.marks }

  public func passAnnotations(draft: String) -> [PageAnnotation] {
    marks.annotations(file: draft)
  }

  /// After the host delivered a pass: its marks are cleared and review stays on for the next one, until `m` ends it.
  public func reviewSubmitted(pass: Int) -> [InteractionEffect] {
    let redraws = redraws(marks.marks.map { PageRange(page: $0.page, range: $0.range) })
    let listOpen = marksList != nil
    self.pass = pass
    marks.removeAll()
    confirm = nil
    marksList = nil
    return redraws + (listOpen ? [.redrawAll] : []) + [.redrawStatusBar]
  }

  // MARK: Marks list

  func markRows() -> [MarksListRow] {
    marks.marks.sorted { ($0.page, $0.start, $0.seq) < ($1.page, $1.start, $1.seq) }.map { mark in
      let hotkey = hotkeys.first { $0.type == mark.type }
      var row = MarksListRow(
        seq: mark.seq, key: hotkey?.key ?? "?", label: mark.label,
        color: hotkey.map { $0.color.isEmpty ? "#9ca3af" : $0.color } ?? "#9ca3af",
        quote: MarksListRow.quote(of: mark.quote), note: mark.note, line: mark.page + 1)
      // An unmatched mark's page is where it last was.
      row.place = "p\(mark.page + 1)\(mark.isUnmatched ? "?" : "")"
      return row
    }
  }

  /// Rebuilds an open list after the marks changed, keeping the selected mark selected while it exists.
  func refreshMarksList() {
    guard let current = marksList else { return }
    let rows = reviewIsOn ? markRows() : []
    guard !rows.isEmpty else {
      marksList = nil
      return
    }
    let seq = current.rows.indices.contains(current.selected) ? current.rows[current.selected].seq : nil
    let kept = seq.flatMap { seq in rows.firstIndex { $0.seq == seq } }
    marksList = MarksListContent(rows: rows, selected: min(kept ?? current.selected, rows.count - 1), pass: pass + 1)
  }

  func refreshedList() -> [InteractionEffect] {
    guard marksList != nil else { return [] }
    refreshMarksList()
    return [.redrawAll]
  }

  func openMarksList(at now: UInt64) -> [InteractionEffect] {
    guard reviewIsOn else { return show("Review is off: m starts it", kind: .info, at: now) }
    let rows = markRows()
    guard !rows.isEmpty else { return show("No marks yet: select text, then 1-9", kind: .info, at: now) }
    marksList = MarksListContent(rows: rows, selected: 0, pass: pass + 1)
    helpVisible = false
    return [.redrawAll]
  }

  func handleMarksList(_ key: Key, at now: UInt64) -> [InteractionEffect] {
    guard var list = marksList else { return [] }
    switch key {
    case .ctrl("c"), .ctrl("q"):
      return [.quit]
    case .char("j"), .down, .char("k"), .up:
      let forward = key == .char("j") || key == .down
      list.selected = cycle(from: list.selected, count: list.rows.count, forward: forward) ?? 0
      marksList = list
      return [.redrawAll]
    case .enter:
      return jumpToListedMark(list.selected)
    case .escape, .char("M"):
      marksList = nil
      return [.redrawAll]
    case .char("x"):
      guard list.rows.indices.contains(list.selected),
        let mark = marks.marks.first(where: { $0.seq == list.rows[list.selected].seq })
      else { return [] }
      marks.remove(seq: mark.seq)
      refreshMarksList()
      return [.redrawAll] + show("Removed \(mark.label): \(marksCount)", kind: .info, at: now)
    default:
      // TODO: retype a listed mark with a digit and edit its note with `n`, as the Markdown list does.
      return []
    }
  }

  func marksListPressed(at point: CGPoint, at now: UInt64) -> [InteractionEffect] {
    guard let list = marksList else { return [] }
    let view = MarksList(content: list, backingScale: backingScale)
    let area = CGRect(x: 0, y: 0, width: geometry.width, height: geometry.contentHeight)
    if let row = view.row(at: point, in: area) { return jumpToListedMark(row) }
    if view.panel(in: area).contains(point) { return [] }
    marksList = nil
    return [.redrawAll]
  }

  /// Closes the list, selects the mark's text and scrolls it into view.
  func jumpToListedMark(_ index: Int) -> [InteractionEffect] {
    guard let list = marksList, list.rows.indices.contains(index),
      let mark = marks.marks.first(where: { $0.seq == list.rows[index].seq })
    else { return [] }
    marksList = nil
    if mark.isUnmatched {
      return [.redrawAll] + goToPage(mark.page)
        + show("Its text is not in this version of the PDF; x in the list removes it", kind: .info, at: clock())
    }
    let run = PageRange(page: mark.page, range: mark.range)
    var effects: [InteractionEffect] = [.redrawAll] + setSelection([run])
    if let rect = viewRects(run).first { effects += reveal(rect, centered: true) }
    return effects
  }
}
