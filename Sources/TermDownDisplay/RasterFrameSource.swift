import CoreGraphics
import TermDownCore
import TermDownRender

public final class RasterFrameSource: FrameSource {
  public var rasterizer: Rasterizer
  public var overlay: RenderOverlay
  public var status: StatusBarContent?
  public var showsHelp = false
  public var editMode = EditMode.split
  public var editorPicker: EditorPickerContent?
  public var agentPicker: AgentPickerContent?
  public var marksList: MarksListContent?
  public var noteDialog: NoteDialogContent?
  /// Another document kind's page area (a PDF), drawn instead of the rasterizer's Markdown while set.
  public var canvas: DocumentCanvas?

  var palette: RenderPalette { canvas?.palette ?? rasterizer.palette }
  var backingScale: CGFloat { canvas?.backingScale ?? rasterizer.layout.prepared.typography.backingScale }

  /// The help overlay for what is shown: the Markdown keys, or the document kind's own.
  public var helpOverlay: HelpOverlay {
    guard let canvas else { return HelpOverlay(palette: palette, backingScale: backingScale, editMode: editMode) }
    return HelpOverlay(palette: palette, backingScale: backingScale, entries: canvas.helpEntries)
  }

  public init(rasterizer: Rasterizer, overlay: RenderOverlay = RenderOverlay(), status: StatusBarContent? = nil) {
    self.rasterizer = rasterizer
    self.overlay = overlay
    self.status = status
  }

  public func drawFrame(_ viewport: DisplayViewport, into bitmap: RasterBitmap) {
    drawPatch(viewport.frameRect, viewport: viewport, into: bitmap)
  }

  public func drawPatch(_ rect: PixelRect, viewport: DisplayViewport, into bitmap: RasterBitmap) {
    if let content = rect.intersection(viewport.contentRect) {
      if let canvas {
        canvas.draw(
          viewport.pageRect(fromPane: content), into: bitmap, at: CGPoint(x: content.x - rect.x, y: content.y - rect.y))
      } else {
        rasterizer.draw(
          viewport.pageRect(fromPane: content), into: bitmap,
          at: CGPoint(x: content.x - rect.x, y: content.y - rect.y), overlay: overlay)
      }
      let origin = CGPoint(x: rect.x, y: rect.y)
      if showsHelp {
        helpOverlay.draw(
          in: viewport.contentRect.cgRect, clip: content.cgRect, origin: origin, bitmap: bitmap)
      }
      if let editorPicker {
        EditorPicker(content: editorPicker, backingScale: backingScale).draw(
          palette: palette, in: viewport.contentRect.cgRect, clip: content.cgRect, origin: origin,
          bitmap: bitmap)
      }
      if let agentPicker {
        AgentPicker(content: agentPicker, backingScale: backingScale).draw(
          palette: palette, in: viewport.contentRect.cgRect, clip: content.cgRect, origin: origin,
          bitmap: bitmap)
      }
      if let marksList {
        MarksList(content: marksList, backingScale: backingScale).draw(
          palette: palette, in: viewport.contentRect.cgRect, clip: content.cgRect, origin: origin,
          bitmap: bitmap)
      }
      if let noteDialog {
        NoteDialog(content: noteDialog, backingScale: backingScale).draw(
          palette: palette, in: viewport.contentRect.cgRect, clip: content.cgRect, origin: origin,
          bitmap: bitmap)
      }
    }
    guard rect.intersection(viewport.statusBarRect) != nil else { return }
    let bar = viewport.statusBarRect.cgRect.offsetBy(dx: CGFloat(-rect.x), dy: CGFloat(-rect.y))
    guard var status else {
      let context = bitmap.context
      context.setFillColor(palette.statusBarBackground.cgColor)
      context.fill(CGRect(x: bar.minX, y: CGFloat(bitmap.height) - bar.maxY, width: bar.width, height: bar.height))
      return
    }
    let progress = viewport.progress
    status.progress = ScrollProgress(start: progress.start, fraction: progress.fraction)
    StatusBar(palette: palette, backingScale: backingScale).draw(status, in: bar, bitmap: bitmap)
  }
}
