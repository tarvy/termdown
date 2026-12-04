import CoreGraphics
import Foundation
import PDFKit
import TermDownCore
import TermDownInteraction
import TermDownRender

extension PDFSession {
  public static let readOnlyMessage = "PDFs are shown as they are: nothing here edits them"

  /// The help overlay's keys while a PDF is shown.
  public nonisolated static let helpEntries: [(keys: String, action: String)] = [
    ("j  k  Up  Down", "Scroll three rows"),
    ("d  u", "Scroll half a view"),
    ("Space  b  PgDn  PgUp", "Scroll a view"),
    ("g  G  Home  End", "Top or bottom"),
    ("]  [  Right  Left", "Next or previous page"),
    ("Wheel", "Scroll"),
    ("Drag, double-click, triple-click", "Select text, words or lines"),
    ("y  Cmd-C", "Copy the selection as text"),
    ("p", "Copy the file's path"),
    ("A", "Choose which agent gets review passes"),
    ("/  Cmd-F", "Find"),
    ("n  N", "Next or previous match"),
    ("Backspace  h", "Back to the Markdown file this PDF was opened from"),
    ("m", "Review mode on (needs a connected session) or off (asks before discarding marks)"),
    ("1-8", "Review mode: mark the selection"),
    ("9", "Review mode: mark the selection with a typed note; Enter records, Esc cancels"),
    ("M", "Review mode: list the marks; Enter jumps, x deletes; p3? is a mark whose text is gone"),
    ("U", "Remove the last review mark"),
    ("x", "Remove the review marks in the selection"),
    ("s", "Send the marks to the agent as one pass; review ends, m starts the next"),
    ("r", "Refresh: reload the file"),
    ("Esc", "Close find or clear the selection"),
    ("?", "Show this help"),
    ("q  Ctrl-C", "Quit"),
  ]

  public func handle(_ event: InputEvent, at now: UInt64) -> [InteractionEffect] {
    if case .mouse(let mouse) = event {
      let point = CGPoint(x: CGFloat(mouse.x), y: CGFloat(mouse.y))
      if helpVisible {
        guard mouse.kind == .press else { return [] }
        helpVisible = false
        return [.redrawAll]
      }
      if agentPicker != nil {
        guard mouse.kind == .press, mouse.button == 0 else { return [] }
        return agentPickerPressed(at: point)
      }
      if confirm != nil || noteField != nil {
        switch mouse.kind {
        case .wheelUp, .wheelDown: return handle(mouse: mouse, at: now)
        case .release:
          press = nil
          autoScrollDeadline = nil
          return []
        default: return []
        }
      }
      if marksList != nil {
        guard mouse.kind == .press, mouse.button == 0 else { return [] }
        return marksListPressed(at: point, at: now)
      }
      return handle(mouse: mouse, at: now)
    }
    switch event {
    case .key(let key): return handle(key: key, at: now)
    case .paste(let text) where noteField != nil:
      noteField?.append(text)
      return [.redrawAll]
    case .paste(let text) where findField != nil:
      findField?.append(text)
      return updateFind(findField ?? "")
    default: return []
    }
  }

  var lineStep: CGFloat { CGFloat(Self.lineRows) * max(geometry.rowHeight, 1) }

  func handle(key: Key, at now: UInt64) -> [InteractionEffect] {
    if confirm != nil { return handleConfirm(key, at: now) }
    if helpVisible {
      helpVisible = false
      return [.redrawAll]
    }
    if agentPicker != nil { return handleAgentPicker(key) }
    if marksList != nil, noteField == nil { return handleMarksList(key, at: now) }
    if noteField != nil { return handleNoteField(key, at: now) }
    if case .modified(let base, _) = key { return handle(key: base, at: now) }
    if findField != nil {
      if key == .command("f") { return [] }
      return handleFindField(key, at: now)
    }
    if let remote, let message = ViewerInteraction.remoteGateMessage(for: key, host: remote.host) {
      return show(message, kind: .info, at: now)
    }
    let view = geometry.contentHeight
    switch key {
    case .char("j"), .down: return scroll(by: lineStep)
    case .char("k"), .up: return scroll(by: -lineStep)
    case .char("d"): return scroll(by: view / 2)
    case .char("u"): return scroll(by: -view / 2)
    case .char(" "), .pageDown: return scroll(by: view)
    case .char("b"), .pageUp: return scroll(by: -view)
    case .char("g"), .home: return setOffset(0)
    case .char("G"), .end: return setOffset(.greatestFiniteMagnitude)
    case .char("]"), .right: return goToPage(min(currentPage + 1, max(pageCount - 1, 0)))
    case .char("["), .left: return goToPage(max(currentPage - 1, 0))
    case .char("r"):
      copyOnSelect = environment.copyOnSelect()
      return [.reload]
    case .escape:
      if findQuery != nil { return closeFind() }
      return setSelection([])
    case .backspace, .char("h"): return goBack(at: now)
    case .char("/"), .command("f"): return openFind()
    case .char("n"): return stepMatch(forward: true, at: now)
    case .char("N"): return stepMatch(forward: false, at: now)
    case .char("?"):
      helpVisible = true
      return [.redrawAll]
    case .char("y"), .command("c"): return copySelection(at: now)
    case .char("p"): return copyFilePath(at: now)
    case .char("q"): return hasUnsentMarks ? confirmDiscard(.discardAndQuit) : [.quit]
    case .ctrl("q"), .ctrl("c"): return [.quit]
    case .char("A"): return [.openAgentPicker]
    case .char("m"): return toggleReview(at: now)
    case .char("M"): return openMarksList(at: now)
    case .char(let digit) where ("1"..."9").contains(digit): return markSelection(digit: digit, at: now)
    case .char("U"): return removeLastMark(at: now)
    case .char("x"): return removeSelectedMarks(at: now)
    case .char("s"): return submitReview(at: now)
    case .char("e"), .char("E"), .char("i"), .char(","), .char("a"), .command("l"), .char("D"):
      return show(Self.readOnlyMessage, kind: .info, at: now)
    default: return []
    }
  }

  func goBack(at now: UInt64) -> [InteractionEffect] {
    guard let returnTo else { return show("No previous page", kind: .info, at: now) }
    return hasUnsentMarks ? confirmDiscard(.discardAndOpen(returnTo)) : [.loadDocument(returnTo)]
  }

  func copySelection(at now: UInt64) -> [InteractionEffect] {
    let text = plainText(selection)
    guard !text.isEmpty else { return show("Nothing selected", kind: .info, at: now) }
    return [.writeClipboard(text, markdown: false)] + show("Copied", kind: .success, at: now)
  }

  func copyFilePath(at now: UInt64) -> [InteractionEffect] {
    if let remote {
      return [.writeClipboard(remote.path, markdown: false)]
        + show("Copied \(remote.host):\(remote.path)", kind: .success, at: now)
    }
    return [.writeClipboard(file.path, markdown: false)] + show("Copied \(file.path)", kind: .success, at: now)
  }

  // MARK: Mouse

  var dragThreshold: CGFloat { max(3 * backingScale, 1) }

  /// A view point (pane pixels, y down) as a page and a PDF point on it, the nearest page when in a gap.
  func pdfLocation(_ pane: CGPoint) -> (page: Int, point: CGPoint)? {
    guard !layout.frames.isEmpty else { return nil }
    let y = min(max(pane.y, 0), max(geometry.contentHeight - 1, 0)) + offset
    let view = CGPoint(x: min(max(pane.x, 0), max(geometry.width - 1, 0)), y: y)
    let page = layout.nearestPage(to: view.y)
    return (page, layout.pdfPoint(page: page, view))
  }

  func handle(mouse: MouseEvent, at now: UInt64) -> [InteractionEffect] {
    let pane = CGPoint(x: CGFloat(mouse.x), y: CGFloat(mouse.y))
    pointer = pane
    switch mouse.kind {
    case .wheelUp, .wheelDown:
      let direction = mouse.kind == .wheelUp ? -1 : 1
      let rows = wheel.multiplier(direction: direction, at: now)
      return scroll(by: CGFloat(direction * rows) * max(geometry.rowHeight, 1))
    case .wheelLeft, .wheelRight:
      return []
    case .press:
      guard mouse.button == 0 else { return [] }
      if pane.y >= geometry.contentHeight { return statusBarPressed(at: pane, now: now) }
      return pressed(at: pane, now: now)
    case .motion:
      if mouse.button == 0, press != nil { return dragged(to: pane, now: now) }
      if mouse.button == 3, press != nil { return released(at: now) }
      return []
    case .release:
      guard press != nil, mouse.button == 0 else { return [] }
      return released(at: now)
    }
  }

  func pressed(at pane: CGPoint, now: UInt64) -> [InteractionEffect] {
    guard let location = pdfLocation(pane), let page = document.page(at: location.page) else { return [] }
    var count = 1
    if let last = clicks, now >= last.time, now - last.time <= timing.multiClickNanoseconds,
      abs(last.point.x - pane.x) <= dragThreshold * 2, abs(last.point.y - pane.y) <= dragThreshold * 2
    {
      count = min(last.count + 1, 3)
    }
    clicks = (now, pane, count)
    press = Press(start: pane, anchor: location, count: count)
    switch count {
    case 2: return setSelection(page.selectionForWord(at: location.point).map(ranges(of:)) ?? [])
    case 3: return setSelection(page.selectionForLine(at: location.point).map(ranges(of:)) ?? [])
    default: return setSelection([])
    }
  }

  func dragged(to pane: CGPoint, now: UInt64) -> [InteractionEffect] {
    guard var current = press else { return [] }
    if !current.moved {
      guard abs(pane.x - current.start.x) > dragThreshold || abs(pane.y - current.start.y) > dragThreshold else {
        return []
      }
      current.moved = true
      press = current
    }
    let effects = extendSelection(to: pane)
    let row = max(geometry.rowHeight, 1)
    let edge = pane.y < row || pane.y > geometry.contentHeight - row
    if edge, autoScrollDeadline == nil {
      autoScrollDeadline = now + timing.autoScrollNanoseconds
    } else if !edge {
      autoScrollDeadline = nil
    }
    return effects
  }

  func extendSelection(to pane: CGPoint) -> [InteractionEffect] {
    guard let current = press, let location = pdfLocation(pane),
      let from = document.page(at: current.anchor.page), let to = document.page(at: location.page)
    else { return [] }
    let picked = document.selection(from: from, at: current.anchor.point, to: to, at: location.point)
    return setSelection(picked.map(ranges(of:)) ?? [])
  }

  func autoScroll(at now: UInt64) -> [InteractionEffect] {
    guard press != nil, let pointer else {
      autoScrollDeadline = nil
      return []
    }
    let row = max(geometry.rowHeight, 1)
    let direction: CGFloat = pointer.y < row ? -1 : (pointer.y > geometry.contentHeight - row ? 1 : 0)
    guard direction != 0 else {
      autoScrollDeadline = nil
      return []
    }
    autoScrollDeadline = now + timing.autoScrollNanoseconds
    let moved = scroll(by: direction * row)
    return moved.isEmpty ? [] : moved + extendSelection(to: pointer)
  }

  func released(at now: UInt64) -> [InteractionEffect] {
    let moved = press?.moved ?? false
    let multi = (press?.count ?? 1) > 1
    press = nil
    autoScrollDeadline = nil
    guard moved || multi, copyOnSelect else { return [] }
    let text = plainText(selection)
    return text.isEmpty ? [] : [.writeClipboard(text, markdown: false)]
  }

  /// A press over a legend key while reviewing marks the selection with that key's hotkey, as in Markdown.
  func statusBarPressed(at pane: CGPoint, now: UInt64) -> [InteractionEffect] {
    guard reviewIsOn, confirm == nil, noteField == nil else { return [] }
    let height = StatusBar.height(cellPixelHeight: geometry.rowHeight, backingScale: backingScale)
    let rect = CGRect(x: 0, y: geometry.contentHeight, width: geometry.width, height: height)
    let bar = StatusBar(palette: .fallback(dark: true), backingScale: backingScale)
    guard let key = bar.legendRects(status, in: rect).first(where: { $0.rect.contains(pane) })?.key,
      let digit = key.first
    else { return [] }
    return markSelection(digit: digit, at: now)
  }

  /// The runs of text a PDFKit selection covers, in page order.
  func ranges(of selection: PDFSelection) -> [PageRange] {
    var runs: [PageRange] = []
    for page in selection.pages {
      let index = document.index(for: page)
      guard index != NSNotFound, index >= 0 else { continue }
      for item in 0..<selection.numberOfTextRanges(on: page) {
        let range = selection.range(at: item, on: page)
        guard range.location != NSNotFound, range.length > 0 else { continue }
        runs.append(PageRange(page: index, range: range.location..<(range.location + range.length)))
      }
    }
    return runs.sorted()
  }

  /// Selects `runs` and redraws the lines that changed.
  @discardableResult
  public func setSelection(_ runs: [PageRange]) -> [InteractionEffect] {
    guard runs != selection else { return [] }
    let old = selection
    selection = runs
    return redraws(old + runs)
  }

  /// Selects the text of `range` on `page` (tests and the marks list).
  public func select(page: Int, range: Range<Int>) -> [InteractionEffect] {
    setSelection([PageRange(page: page, range: range)])
  }

  // MARK: Agent picker

  public func showAgentPicker(_ content: AgentPickerContent) -> [InteractionEffect] {
    agentPicker = content
    helpVisible = false
    return [.redrawAll]
  }

  func handleAgentPicker(_ key: Key) -> [InteractionEffect] {
    guard var picker = agentPicker else { return [] }
    if key == .ctrl("c") || key == .ctrl("q") { return [.quit] }
    let count = picker.rows.count
    guard count > 0 else { return closeAgentPicker() }
    switch key {
    case .char(let digit) where ("1"..."9").contains(digit):
      guard let number = digit.wholeNumberValue, number <= count else { return [] }
      return chooseAgentRow(number - 1)
    case .char("j"), .down, .char("k"), .up:
      let forward = key == .char("j") || key == .down
      picker.selected = cycle(from: picker.selected, count: count, forward: forward) ?? 0
    case .enter:
      return chooseAgentRow(picker.selected)
    case .escape, .char("q"), .char("A"):
      return closeAgentPicker()
    default:
      return []
    }
    agentPicker = picker
    return [.redrawAll]
  }

  func agentPickerPressed(at point: CGPoint) -> [InteractionEffect] {
    guard let picker = agentPicker else { return [] }
    let view = AgentPicker(content: picker, backingScale: backingScale)
    let area = CGRect(x: 0, y: 0, width: geometry.width, height: geometry.contentHeight)
    if let row = view.row(at: point, in: area) { return chooseAgentRow(row) }
    return view.panel(in: area).contains(point) ? [] : closeAgentPicker()
  }

  func chooseAgentRow(_ index: Int) -> [InteractionEffect] {
    guard let picker = agentPicker, picker.rows.indices.contains(index) else { return [] }
    return closeAgentPicker() + [.chooseAgent(picker.rows[index].action)]
  }

  func closeAgentPicker() -> [InteractionEffect] {
    agentPicker = nil
    return [.redrawAll]
  }
}
