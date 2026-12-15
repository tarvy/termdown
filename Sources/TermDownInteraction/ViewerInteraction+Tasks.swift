import Foundation
import TermDownDocument
import TermDownLayout

extension ViewerInteraction {
  public static let taskChangedMessage = "File changed on disk: task left as it is"
  public static let liveSyncTaskMessage = "Ticking tasks is off while an editor syncs this file live"

  /// Whether a click on a task box toggles it in the file: a local file shown from disk, not being edited. A remote
  /// preview shows a mirror copy that the next pull would overwrite, so its boxes stay as they are drawn.
  var canToggleTasks: Bool { file != nil && remote == nil && edit == nil }

  static func taskArea(_ id: BlockID, in page: PageLayout) -> TargetArea? {
    page.targets.first { if case .task(id, _, _) = $0.target { true } else { false } }
  }

  /// A task box's identity across a reload: where it is in the source. A toggle changes one byte, so it stays.
  static func taskKey(_ box: SourcePosition) -> String { "\(box.line):\(box.column)" }

  static func taskBox(_ id: BlockID, in page: PageLayout) -> SourcePosition? {
    guard case .task(_, _, let box)? = taskArea(id, in: page)?.target else { return nil }
    return box
  }

  /// A click on (or Enter at) the task box whose `[` is at `box` in the shown text: ask the host to flip it in the
  /// file. The host re-reads the file first; the file watcher then redraws the page from what was written.
  mutating func toggleTask(_ box: SourcePosition?, at now: UInt64) -> [InteractionEffect] {
    guard let file, edit == nil, let layout else { return [] }
    if let remote { return show(Self.remoteEditMessage(remote.host), kind: .info, at: now) }
    // The agent is about to edit the draft for the pass on its way, so a box waits for it to land, as typing does.
    if review.sending == .batch { return show(Self.sendingMessage, kind: .info, at: now) }
    if let editRefusal { return show(editRefusal, kind: .error, at: now) }
    // The page shows an editor's buffer, not the file, or an editor holds the file open and syncs it.
    if liveBuffer || (editorLink?.syncsLive ?? false) { return show(Self.liveSyncTaskMessage, kind: .error, at: now) }
    let shown = Array(layout.prepared.source.utf8)
    guard let box, let toggle = TaskToggle(source: shown, box: box) else { return [] }
    return [.toggleTask(TaskToggleRequest(file: file, toggle: toggle, shown: shown))]
  }

  /// The host wrote `text` for a task box click. Nothing redraws yet: the file watcher reports the change, and then
  /// it counts as the reader's own edit.
  public mutating func taskToggled(_ text: String) {
    ownTaskWrite = text
  }
}
