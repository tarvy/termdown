import CoreGraphics
import Foundation
import TermDownCore
import TermDownRender

/// What a document kind other than Markdown shows over its page area: the same pop-ups the Markdown interaction has.
public struct DocumentChrome: Equatable {
  public var helpVisible = false
  public var agentPicker: AgentPickerContent?
  public var marksList: MarksListContent?
  public var noteDialog: NoteDialogContent?

  public init(
    helpVisible: Bool = false, agentPicker: AgentPickerContent? = nil, marksList: MarksListContent? = nil,
    noteDialog: NoteDialogContent? = nil
  ) {
    self.helpVisible = helpVisible
    self.agentPicker = agentPicker
    self.marksList = marksList
    self.noteDialog = noteDialog
  }
}

/// A document kind the viewer shows in place of the Markdown interaction (a PDF). The host routes input, resizes,
/// reloads, theme changes and the review hand-off to it, applies the `InteractionEffect`s it returns the way it applies
/// the Markdown interaction's, and draws its `canvas` under the shared overlays and status bar. The Markdown
/// interaction is left as it was underneath, so going back to it shows it unchanged.
@MainActor
public protocol DocumentSession: AnyObject {
  var kind: DocumentKind { get }
  var file: URL { get }
  /// The Markdown file this document was opened from, which `h` and Backspace go back to.
  var returnTo: URL? { get }
  var canvas: DocumentCanvas { get }
  var offset: CGFloat { get }
  var pageHeight: CGFloat { get }
  var status: StatusBarContent { get }
  var chrome: DocumentChrome { get }
  var nextDeadline: UInt64? { get }
  /// Review is on and there are marks that would be lost by leaving.
  var hasUnsentMarks: Bool { get }
  var reviewIsOn: Bool { get }
  /// The agent review passes go to, as last set by `setReviewAgent`.
  var reviewAgent: ReviewAgentStatus { get }
  /// Called with a page-pixel rect whenever something the session drew later (a page rendered in the background)
  /// is ready to be shown.
  var onRedraw: ((CGRect) -> Void)? { get set }
  /// Called with effects of work the session finished later, on the main thread (marks found again once the text of
  /// a reloaded document has been read in the background).
  var onEffects: (([InteractionEffect]) -> Void)? { get set }

  func handle(_ event: InputEvent, at now: UInt64) -> [InteractionEffect]
  func resize(_ geometry: ViewGeometry, backingScale: CGFloat) -> [InteractionEffect]
  func tick(at now: UInt64) -> [InteractionEffect]
  /// The file changed on disk (or `r`): read it again and keep the reader's place and marks.
  func reload(at now: UInt64) -> [InteractionEffect]
  func setPalette(_ palette: RenderPalette) -> [InteractionEffect]
  func show(_ text: String, kind: StatusMessage.Kind, at now: UInt64) -> [InteractionEffect]
  /// Takes the message back when it still reads `text`; a later message stays.
  func clearMessage(_ text: String) -> [InteractionEffect]
  /// Lets go of what it holds (cached pages, background work) when the viewer leaves it.
  func close()

  // MARK: Review, with the same agent rules as Markdown

  func setReviewAgent(_ status: ReviewAgentStatus, at now: UInt64) -> [InteractionEffect]
  func showAgentPicker(_ content: AgentPickerContent) -> [InteractionEffect]
  func requestReview(at now: UInt64) -> [InteractionEffect]
  func startReview(at now: UInt64) -> [InteractionEffect]
  func awaitReviewAgent()
  func cancelReview(message: String, at now: UInt64) -> [InteractionEffect]
  func setReviewPass(_ pass: Int)
  /// Marks saved by an earlier viewer, found again in the document as it is now.
  func restoreMarks(_ marks: [PageMark], at now: UInt64) -> [InteractionEffect]
  /// The marks to keep between viewer runs; compared by the host to decide when to write them.
  var savedMarks: [PageMark] { get }
  /// The marks of the pass, as the agent reads them; `draft` is the path the agent is given.
  func passAnnotations(draft: String) -> [PageAnnotation]
  /// A pass was delivered: its marks are cleared and review stays on for the next pass.
  func reviewSubmitted(pass: Int) -> [InteractionEffect]
}
