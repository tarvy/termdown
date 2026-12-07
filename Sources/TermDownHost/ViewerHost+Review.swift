import Foundation
import TermDownCore
import TermDownDisplay
import TermDownInteraction

extension ViewerHost {
  /// Review mode turned on: log the draft as it stands, so a bad pass can be recovered.
  func launchReview() {
    guard let file = interaction.file else { return }
    let store = ReviewStore(draft: file)
    // One reviewer per draft: the interaction already turned review on, so a refusal turns it back off.
    guard store.acquireLock(pid: getpid()) else {
      perform(interaction.cancelReview(message: Self.reviewLockedMessage, at: Self.now()))
      return
    }
    reviewSession = (store, ReviewMarks())
    reviewGeneration += 1
    perform(interaction.applyReviewStyle(reviewStyleSetting(), at: Self.now()))
    interaction.setReviewPass(store.nextPass() - 1)
    pinReviewAgent()
    if let (marks, unmatched) = savedMarks(in: store) {
      reviewSession?.saved = marks
      perform(interaction.restoreMarks(marks, unmatched: unmatched, at: Self.now()))
    }
    do {
      try store.logLaunch(
        snapshot: interaction.review.snapshot ?? interaction.source, about: store.about(pass: store.nextPass()))
      trace("review launch \(store.logFile.path)")
    } catch {
      perform(interaction.show("Could not write the review log", kind: .error, at: Self.now()))
    }
  }

  static let reviewLockedMessage = "Review is already running for this file in another preview"

  /// The marks an earlier viewer left for this draft, moved from the text they were made on to the text now shown, and
  /// how many could not be found in it. A file with nothing left that fits is removed, and one that lost marks is
  /// written again against the text now shown, so the lost ones are reported only once.
  func savedMarks(in store: ReviewStore) -> (marks: ReviewMarks, unmatched: Int)? {
    guard let saved = store.loadMarks() else { return nil }
    let shown = Array(interaction.source.utf8)
    let restored = ReviewMarks.restore(saved.marks, snapshot: Array(saved.snapshot.utf8), onto: shown)
    if restored.marks.isEmpty {
      store.clearMarks()
    } else if restored.orphaned > 0,
      (try? store.saveMarks(restored.marks.saved(in: shown), snapshot: interaction.source)) == nil
    {
      trace("review marks not saved \(store.marksFile.path)")
    }
    guard !restored.marks.isEmpty || restored.orphaned > 0 else { return nil }
    return (restored.marks, restored.orphaned)
  }

  /// After any batch of effects: write the marks if they changed (and remove the file when none are left, as after a
  /// delivered pass), and let go of the review lock once review is off, whether by stopping, discarding or leaving the
  /// file. A changes pane for a draft no longer shown closes. The checks compare two small arrays and two paths, so
  /// they cost nothing.
  func keepReviewSafe() {
    if let shown = changesPane?.store.draft.path, shown != interaction.file.map({ ReviewStore(draft: $0).draft.path }) {
      closeChanges()
    }
    guard var session = reviewSession else { return }
    let marks = interaction.review.marks
    if marks != session.saved {
      if marks.isEmpty {
        session.store.clearMarks()
        session.saved = marks
      } else if (try? session.store.saveMarks(
        marks.saved(in: Array(interaction.source.utf8)), snapshot: interaction.source)) != nil
      {
        session.saved = marks
      } else {
        trace("review marks not saved \(session.store.marksFile.path)")
      }
    }
    if interaction.review.isOn {
      reviewSession = session
    } else {
      releaseReviewLock()
    }
  }

  func releaseReviewLock() {
    reviewSession?.store.releaseLock()
    reviewSession = nil
    // Mark seqs belong to the review that made them: the next review numbers its marks from 1 again.
    queuedMarkSends.removeAll()
    markInFlight = nil
  }

  /// Whether a send started in review `generation` came back to that review, still on: only then may it change the
  /// marks, end the review or show how it went.
  func isCurrentReview(_ generation: Int) -> Bool {
    reviewSession != nil && reviewGeneration == generation && interaction.review.isOn
  }

  /// How long quitting waits for a send in flight; Rex gives each of its calls 10 seconds.
  static let sendSettleTimeout: TimeInterval = 30

  /// Quitting or restarting while a send is on its way: wait for it here and run what it does on coming back, so a
  /// send that reached the agent is recorded and its marks dropped before the marks file is written for the last time.
  /// Nothing queued behind it starts.
  func finishReviewSends() {
    queuedMarkSends.removeAll()
    guard let editor, editor.isSending else { return }
    trace("review waiting for the send in flight")
    if !editor.finishSends(timeout: Self.sendSettleTimeout) { trace("review send still running at exit") }
  }

  /// `D`: what changed since the last pass sent for this draft, written to the review store and shown in a Rex pane to
  /// the right of the preview, with review on or off. Pressing it again rewrites the file, which the pane watches, rather
  /// than opening a second pane. The pane stays until the preview quits or shows another file.
  func showChanges() {
    guard let file = interaction.file else { return }
    let store = reviewSession?.store ?? ReviewStore(draft: file)
    let text = interaction.edit?.source ?? interaction.source
    guard let changes = AppliedChanges.compute(log: store.logFile, current: text) else {
      return perform(interaction.show("No earlier pass to compare against", kind: .info, at: Self.now()))
    }
    let shown = "Changes since pass \(changes.fromPass) shown beside the preview"
    do {
      try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
      try Data(changes.markdown().utf8).write(to: store.changesFile, options: .atomic)
    } catch {
      return perform(interaction.show("Could not write the changes", kind: .error, at: Self.now()))
    }
    if let pane = changesPane?.block, editor?.isClosed(pane) == false {
      trace("review changes refreshed \(store.changesFile.path)")
      return perform(interaction.show(shown, kind: .info, at: Self.now()))
    }
    changesPane = nil
    guard let pane = editor?.openChanges(file: store.changesFile) else {
      try? FileManager.default.removeItem(at: store.changesFile)
      return perform(
        interaction.show("Could not open the changes: not running in a Rex pane", kind: .error, at: Self.now()))
    }
    changesPane = (pane, store)
    trace("review changes \(pane) \(store.changesFile.path)")
    perform(interaction.show(shown, kind: .info, at: Self.now()))
  }

  /// The preview quit or moved to another file: the changes pane, if it is still there, and its file go with it.
  func closeChanges() {
    guard let (pane, store) = changesPane else { return }
    editor?.closePane(pane)
    changesPane = nil
    try? FileManager.default.removeItem(at: store.changesFile)
  }

  /// `s`: once the review agent's own pane is at an idle, empty prompt, write the pass's edits file and log record and
  /// send the handoff with Enter. A delivered pass clears the marks and review stays on, with its lock and agent, for
  /// the next pass. Every pass is written as `finish`: it stands alone, and the agent carries on with the conversation
  /// rather than waiting for another. With no agent in a Rex pane to send to there is no fallback to the opener:
  /// nothing is written or sent. Focus stays here. A refused pass writes nothing and keeps the marks with review on,
  /// and nothing goes to the clipboard while reviewing. A pass that was written but left unsubmitted in the agent's
  /// prompt still counts; one Rex could not deliver keeps the marks for a resend. The send runs on the editor queue;
  /// the bar says sending… until it comes back.
  func submitReview() {
    guard let file = interaction.file else { return }
    if interaction.review.style == .speedy { return sendSpeedy(.batch) }
    flushEdits()
    if interaction.edit?.isDirty == true {
      perform(interaction.show("Save the draft before submitting the review", kind: .error, at: Self.now()))
      return
    }
    guard let editor else {
      return perform(interaction.show(ViewerInteraction.noAgentMessage, kind: .info, at: Self.now()))
    }
    let store = ReviewStore(draft: file)
    let text = interaction.source
    let annotations = interaction.review.marks.annotations(in: Array(text.utf8))
    let launchText = interaction.review.snapshot ?? text
    // The queue is serial and this viewer holds the review lock, so `submit` writes the pass number taken here.
    let pass = store.nextPass()
    let about = store.about(pass: pass)
    let generation = reviewGeneration
    perform(interaction.setReviewSending(.batch))
    editor.sendReview(
      prompt: {
        try store.submit(
          action: .finish, annotations: annotations, launchText: launchText, finalText: text, about: about)
        return AgentPrompt.review(draft: store.draft.path, edits: store.passEditsFile(pass).path, pass: pass)
      }, agent: ide?.reviewAgent,
      completion: { [weak self] outcome in
        self?.passSent(
          outcome, pass: pass, store: store, generation: generation, launchText: launchText, finalText: text)
      })
  }

  /// A standard pass came back from the agent's pane: the messages and tab reports are the ones the synchronous send
  /// gave. One whose review has ended, or whose file is no longer shown, changes nothing here: its record was written
  /// before the paste. `launchText` and `finalText` are the texts the pass was recorded with; a delivered pass moves
  /// its hand edits into the text the next pass is diffed against.
  func passSent(
    _ outcome: Result<ReviewSendResult, any Error>, pass: Int, store: ReviewStore, generation: Int, launchText: String,
    finalText: String
  ) {
    perform(interaction.setReviewSending(.idle))
    switch outcome {
    case .success(.sent), .success(.pasted), .success(.unreachable):
      trace("review pass \(pass) finish \(store.passEditsFile(pass).path)")
    default: break
    }
    guard isCurrentReview(generation) else {
      sendNextMark()
      return trace("review pass \(pass) came back after its review ended")
    }
    guard case .success(let result) = outcome else {
      return perform(interaction.show("Could not write the review files", kind: .error, at: Self.now()))
    }
    switch result {
    case .sent(let title):
      perform(interaction.reviewSubmitted(pass: pass, launchText: launchText, finalText: finalText))
      let agent = (title ?? interaction.reviewAgent.title).map { " to \($0)" } ?? ""
      perform(interaction.show("Pass \(pass) sent\(agent)", kind: .success, at: Self.now()))
      reportProgramStatus(.idle, "Pass \(pass) sent\(agent)")
    case .pasted(let dialog):
      // Never tell the person to press Enter: the pane may be showing a dialog that Enter would answer.
      perform(interaction.reviewSubmitted(pass: pass, launchText: launchText, finalText: finalText))
      let why = dialog ? "a dialog is open in the agent's pane" : "check the agent's pane"
      perform(interaction.show("Pass \(pass) written but not submitted: \(why)", kind: .info, at: Self.now()))
      reportProgramStatus(.blocked, "Pass \(pass) is in the agent's prompt but not submitted: \(why)")
    case .unreachable:
      perform(
        interaction.show(
          "Could not reach the agent's pane: pass \(pass) is saved, press s to resend", kind: .error, at: Self.now()))
      reportProgramStatus(.error, "Could not reach the agent's pane: pass \(pass) is saved")
    case .busy:
      perform(interaction.show(Self.agentBusyMessage, kind: .error, at: Self.now()))
      reportProgramStatus(.error, "Pass not sent: the agent is busy")
    case .notFound(let miss):
      perform(interaction.show(miss.message, kind: .error, at: Self.now()))
      reportProgramStatus(.error, "Pass not sent: can't find the agent's pane")
    case .unreadable:
      perform(interaction.show(Self.agentUnreadableMessage, kind: .error, at: Self.now()))
      reportProgramStatus(.error, "Pass not sent: could not read the agent's pane")
    case .noAgent:
      perform(interaction.show(ViewerInteraction.noAgentMessage, kind: .info, at: Self.now()))
      // Nothing to report on, so an earlier pass's error does not linger on the tab.
      reportProgramStatus(.clear)
    }
  }

  /// What one speedy send carries: every mark (`s`) or the one with this press order (`w`).
  enum SpeedySend: Equatable, Sendable {
    case batch
    case single(Int)

    var scope: ReviewScope { self == .batch ? .batch : .single }
    /// The key that sends it again.
    var key: String { self == .batch ? "s" : "w" }
  }

  /// What a speedy send writes once its paste lands, and the review it was sent from.
  struct SpeedyRecord: Sendable {
    let store: ReviewStore
    let annotations: [ReviewAnnotation]
    let launchText: String
    let finalText: String
    let about: ReviewAbout
    let generation: Int
    /// The one mark a `w` sent, as it was sent.
    let mark: ReviewMark?
  }

  /// Speedy review's send: the marks go to the agent's pane inline as one message, and the pass files and log record
  /// are written only once the paste has landed, so a refused or undelivered send uses up nothing and keeps its marks.
  func sendSpeedy(_ send: SpeedySend) {
    guard let file = interaction.file else { return }
    flushEdits()
    if interaction.edit?.isDirty == true {
      queuedMarkSends.removeAll()
      return perform(interaction.show("Save the draft before submitting the review", kind: .error, at: Self.now()))
    }
    guard let editor else {
      queuedMarkSends.removeAll()
      return perform(interaction.show(ViewerInteraction.noAgentMessage, kind: .info, at: Self.now()))
    }
    let store = ReviewStore(draft: file)
    let text = interaction.source
    let marks = interaction.review.marks
    let seqs: Set<Int> =
      switch send {
      case .batch: Set(marks.marks.map(\.seq))
      case .single(let seq): [seq]
      }
    let annotations = marks.annotations(in: Array(text.utf8), seqs: seqs)
    guard !annotations.isEmpty else {
      return perform(interaction.show(ViewerInteraction.noMarksToSendMessage, kind: .info, at: Self.now()))
    }
    let pass = store.nextPass()
    let message = AgentPrompt.speedy(
      draft: store.draft.path, edits: store.passEditsFile(pass).path, annotations: annotations,
      hotkeys: interaction.reviewHotkeys)
    // Each send's manual-edits diff starts where the last delivered one ended, so a hand edit is recorded once.
    let launchText = interaction.review.lastSent ?? interaction.review.snapshot ?? text
    var sent: ReviewMark?
    if case .single(let seq) = send { sent = marks.marks.first { $0.seq == seq } }
    let record = SpeedyRecord(
      store: store, annotations: annotations, launchText: launchText, finalText: text, about: store.about(pass: pass),
      generation: reviewGeneration, mark: sent)
    markInFlight = sent
    perform(interaction.setReviewSending(send == .batch ? .batch : .single))
    editor.sendReview(
      prompt: { message }, agent: ide?.reviewAgent,
      completion: { [weak self] outcome in self?.speedySent(outcome, send: send, record: record) })
  }

  static let markQueuedMessage = "Queued: it goes when the one before it is through"
  static let markOnItsWayMessage = "That mark is already on its way"

  /// `w`: send this mark now, or after the send in flight comes back. A mark is queued once. The mark on its way can be
  /// queued again only once it changed, so the new version follows the one the agent is getting.
  func sendMark(_ seq: Int) {
    let current = interaction.review.marks.marks.first { $0.seq == seq }
    let unchangedInFlight = markInFlight.map { $0.seq == seq && current?.asksTheSame(as: $0) != false } ?? false
    if unchangedInFlight || queuedMarkSends.contains(seq) {
      return perform(interaction.show(Self.markOnItsWayMessage, kind: .info, at: Self.now()))
    }
    queuedMarkSends.append(seq)
    guard interaction.review.sending == .idle else {
      return perform(interaction.show(Self.markQueuedMessage, kind: .info, at: Self.now()))
    }
    sendNextMark()
  }

  /// Starts the oldest queued mark that is still there; one removed while it waited is skipped.
  func sendNextMark() {
    guard interaction.review.sending == .idle else { return }
    while !queuedMarkSends.isEmpty {
      let seq = queuedMarkSends.removeFirst()
      guard interaction.review.isOn, interaction.review.marks.marks.contains(where: { $0.seq == seq }) else { continue }
      sendSpeedy(.single(seq))
      if interaction.review.sending != .idle { return }
    }
  }

  /// A speedy send came back. Delivered (`.sent`, or pasted but not submitted): record it as a pass and drop its marks.
  /// Anything else: record nothing, keep the marks, and stop the queue, since the agent is not ready. A send whose
  /// review has ended, or whose file is no longer shown, is still recorded once delivered, but leaves the review now
  /// shown alone; that review's own queue then goes on.
  func speedySent(_ outcome: Result<ReviewSendResult, any Error>, send: SpeedySend, record: SpeedyRecord) {
    markInFlight = nil
    perform(interaction.setReviewSending(.idle))
    var delivered: (pass: Int, logged: Bool)?
    switch outcome {
    case .success(.sent), .success(.pasted(dialog: false)):
      do {
        let pass = try record.store.submit(
          action: .finish, annotations: record.annotations, launchText: record.launchText,
          finalText: record.finalText, about: record.about, style: .speedy, scope: send.scope)
        trace("review speedy pass \(pass) \(send.scope.rawValue) \(record.store.passEditsFile(pass).path)")
        delivered = (pass, true)
      } catch {
        delivered = (0, false)
      }
    default: break
    }
    guard isCurrentReview(record.generation) else {
      trace("review speedy send came back after its review ended")
      return sendNextMark()
    }
    guard case .success(let result) = outcome else {
      queuedMarkSends.removeAll()
      return
    }
    func refused(_ text: String) {
      queuedMarkSends.removeAll()
      perform(interaction.show(text, kind: .error, at: Self.now()))
      reportProgramStatus(.error, text)
    }
    switch result {
    case .sent, .pasted(dialog: false):
      let (pass, logged) = delivered ?? (0, false)
      var changed = false
      switch send {
      case .batch:
        perform(interaction.reviewSubmitted(pass: pass, launchText: record.launchText, finalText: record.finalText))
      case .single(let seq):
        if let mark = record.mark {
          perform(
            interaction.reviewMarkSent(mark, pass: pass, launchText: record.launchText, finalText: record.finalText))
        }
        // Changed while on its way and not already queued again: the new version waits for another w.
        changed = interaction.review.marks.marks.contains { $0.seq == seq } && !queuedMarkSends.contains(seq)
      }
      if case .sent(let title) = result {
        let agent = (title ?? interaction.reviewAgent.title).map { " to \($0)" } ?? ""
        let text =
          switch send {
          case .batch: "\(Self.marks(record.annotations.count)) sent\(agent)"
          case .single where changed: "Mark sent\(agent) as it was before your change: w sends the new version"
          case .single: "Mark sent\(agent): \(Self.left(interaction.review.marks.count))"
          }
        perform(interaction.show(text, kind: .success, at: Self.now()))
        reportProgramStatus(.idle, text)
      } else {
        let text =
          "\(send == .batch ? "Marks are" : "Mark is") in the agent's prompt but not submitted: check the agent's pane"
        perform(interaction.show(text, kind: .info, at: Self.now()))
        reportProgramStatus(.blocked, text)
      }
      if !logged {
        perform(interaction.show("Sent, but the review log could not be written", kind: .error, at: Self.now()))
      }
      sendNextMark()
    case .pasted(dialog: true):
      refused("A dialog is open in the agent's pane: nothing was sent, press \(send.key) again when it closes")
    case .busy: refused("Agent is busy or has unsent text: finish there, then press \(send.key) again")
    case .unreachable: refused("Could not reach the agent's pane: nothing was sent, press \(send.key) to try again")
    case .notFound(let miss): refused(miss.message)
    case .unreadable: refused("Could not read the agent's pane: nothing was sent, press \(send.key) to try again")
    case .noAgent:
      queuedMarkSends.removeAll()
      perform(interaction.show(ViewerInteraction.noAgentMessage, kind: .info, at: Self.now()))
      reportProgramStatus(.clear)
    }
  }

  static func marks(_ count: Int) -> String { count == 1 ? "1 mark" : "\(count) marks" }

  static func left(_ count: Int) -> String {
    count == 0 ? "no marks left" : count == 1 ? "1 mark left" : "\(count) marks left"
  }

  /// Tells Rex, through OSC 7501, how the last pass went: its tab shows the state and message. Only inside Rex, and
  /// only when the report differs from the last one written, so a pass reports once. A report the closed gate drops
  /// (while an editor has the pane) is not counted as written, so the next one still goes out. `bypassingGate` writes
  /// even then: the clear on the way out.
  func reportProgramStatus(_ state: ProgramState, _ message: String = "", bypassingGate: Bool = false) {
    guard editor?.context.session != nil else { return }
    if state == .clear, programStatus == nil { return }
    let report = TerminalSequences.programStatus(state, message: message)
    guard report != programStatus else { return }
    if let gate = services.output as? GatedTerminalOutput {
      if bypassingGate {
        gate.writeBypassingGate(report)
      } else {
        guard gate.isOpen else { return trace("program status \(state.rawValue) dropped: gate closed") }
        gate.write(report)
      }
    } else {
      services.output.write(report)
    }
    programStatus = state == .clear ? nil : report
    trace("program status \(state.rawValue) \(message)")
  }

  /// A signal is ending the viewer: take termdown's record off the tab, even mid-handoff.
  public func clearProgramStatus() {
    reportProgramStatus(.clear, bypassingGate: true)
  }

  static let agentBusyMessage = "Agent is busy or has unsent text: finish there, then press s again"
  static let agentUnreadableMessage = "Could not read the agent's pane: nothing was sent, press s to try again"

  /// The marks as the painter takes them, rebuilt only when the marks or the prepared document change.
  func reviewAnnotations() -> [(rendered: Range<Int>, color: RGB)] {
    let marks = interaction.review.marks
    guard !marks.isEmpty, let prepared = interaction.layout?.prepared else { return [] }
    if let cached = reviewOverlay, cached.marks == marks, cached.prepared === prepared { return cached.annotations }
    let annotations = interaction.renderedReviewMarks.map {
      (rendered: $0.rendered, color: parseHexColor($0.color) ?? RGB(hex: 0x9ca3af))
    }
    reviewOverlay = (marks, prepared, annotations)
    return annotations
  }

  /// The typed edits as rendered ranges, rebuilt only when the draft, its snapshot or the prepared document change.
  func reviewTypedEdits() -> [Range<Int>] {
    guard interaction.review.isOn, let prepared = interaction.layout?.prepared else { return [] }
    let snapshot = interaction.review.snapshot
    let text = interaction.edit?.source ?? interaction.source
    if let cached = typedOverlay, cached.snapshot == snapshot, cached.text == text, cached.prepared === prepared {
      return cached.ranges
    }
    let ranges = interaction.renderedTypedEdits
    typedOverlay = (snapshot, text, prepared, ranges)
    return ranges
  }
}
