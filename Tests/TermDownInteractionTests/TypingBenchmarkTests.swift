import CoreGraphics
import Foundation
import TermDownCore
import TermDownLayout
import TermDownRender
import XCTest

@testable import TermDownInteraction

/// Where a keystroke's time goes on a long document, in the order the viewer spends it: the key on the main
/// queue (the edit and its parse), prepare and layout on the layout worker, applying the page on the main queue,
/// and drawing the pane. Scrolling is timed the same way. Skipped unless TERMDOWN_BENCH=1; run it in release:
///
///     TERMDOWN_BENCH=1 swift test -c release -Xswiftc -enable-testing --filter TypingBenchmarkTests
final class TypingBenchmarkTests: XCTestCase {
  static let paneWidth: CGFloat = 1600
  static let paneHeight: CGFloat = 960
  static let retirement = DispatchQueue(label: "termdown.bench.retire", qos: .utility)

  /// A long, varied document: headings, paragraphs with inline markup, lists, tasks, tables, code and quotes.
  static func longDocument(lines target: Int) -> String {
    var lines = ["# Benchmark document", ""]
    var section = 0
    while lines.count < target {
      section += 1
      let marker = section == 60 ? "MIDPOINT " : ""
      lines += [
        "## Section \(section)", "",
        "\(marker)A paragraph in section \(section) with **bold**, *italic*, `code`, ~~strike~~ and a "
          + "[link](https://example.com/\(section)) in it, long enough to wrap across the line at least once more "
          + "when the pane is narrow.",
        "", "- first item with *emphasis*", "- second item", "  - nested item \(section)", "- third item", "",
        "1. ordered one", "2. ordered two", "",
        "- [ ] open task \(section)", "- [x] done task", "",
        "| Name | Value | Note |", "| --- | ---: | :---: |",
        "| alpha | \(section) | first |", "| beta | \(section * 2) | second **bold** |", "",
        "```swift", "func section\(section)() -> Int {", "  let value = \(section)", "  return value * 2", "}", "```",
        "", "> A quoted line in section \(section).", "> Another quoted line.", "",
        "### Detail \(section)", "", "Closing words for section \(section), with a footnote-like aside.", "",
      ]
    }
    return lines.joined(separator: "\n") + "\n"
  }

  struct Samples {
    var values: [String: [Double]] = [:]
    var order: [String] = []

    mutating func add(_ name: String, _ value: Double) {
      if values[name] == nil { order.append(name) }
      values[name, default: []].append(value)
    }

    func line(_ name: String) -> String {
      let sorted = (values[name] ?? []).sorted()
      guard !sorted.isEmpty else { return "" }
      let median = sorted[sorted.count / 2]
      let p95 = sorted[min(sorted.count * 95 / 100, sorted.count - 1)]
      let label = name.padding(toLength: 22, withPad: " ", startingAt: 0)
      return "  \(label)" + String(format: " median %7.2f ms  p95 %7.2f ms  max %7.2f ms", median, p95, sorted.last!)
    }

    var report: String { order.map(line).joined(separator: "\n") }
  }

  static func milliseconds(since start: UInt64) -> Double {
    Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
  }

  static func clock() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

  /// Runs a model's effects like the host, timing each stage; returns the stage times of this round.
  static func run(
    _ effects: [InteractionEffect], model: inout ViewerInteraction, now: UInt64, into times: inout [String: Double]
  ) {
    for effect in effects {
      guard case .requestLayout(let request) = effect else { continue }
      var start = clock()
      let prepared = request.prepare()
      times["prepare", default: 0] += milliseconds(since: start)
      start = clock()
      let page = request.layout(prepared)
      times["layout", default: 0] += milliseconds(since: start)
      start = clock()
      let more = model.apply(page, for: request, at: now)
      times["apply (main)", default: 0] += milliseconds(since: start)
      run(more, model: &model, now: now, into: &times)
    }
  }

  /// Rebuilds the rasterizer when the page changed, like the host's layoutChanged, then draws the whole pane.
  /// Returns the rebuild and draw times.
  static func draw(_ model: ViewerInteraction, palette: RenderPalette, rasterizer: inout Rasterizer?) -> (
    rebuild: Double, draw: Double
  ) {
    var start = clock()
    guard let layout = model.layout else { return (0, 0) }
    if rasterizer?.layout.prepared !== layout.prepared || rasterizer?.layout.height != layout.height {
      // Like the host: the old page is freed off the main queue.
      let retired = rasterizer
      rasterizer = Rasterizer(layout: layout, palette: palette)
      retirement.async { withExtendedLifetime(retired) {} }
    }
    let rebuild = milliseconds(since: start)
    start = clock()
    let bitmap = RasterBitmap(width: Int(paneWidth), height: Int(paneHeight))!
    rasterizer!.draw(
      CGRect(x: 0, y: model.offset, width: paneWidth, height: paneHeight), into: bitmap, overlay: model.overlay)
    return (rebuild, milliseconds(since: start))
  }

  static func makeModel(_ markdown: String) -> ViewerInteraction {
    let environment = InteractionEnvironment(
      fileExists: { _ in true }, isSafeToOpenLocally: { _ in true }, openURL: { _ in true }, copyOnSelect: { false })
    var model = ViewerInteraction(
      geometry: ViewGeometry(width: paneWidth, contentHeight: paneHeight, rowHeight: 40),
      typography: Typography(bodySize: 15, zoom: 1, backingScale: 2), environment: environment)
    var times: [String: Double] = [:]
    run(
      model.open(file: URL(fileURLWithPath: "/docs/bench.md"), source: markdown, at: 1), model: &model, now: 1,
      into: &times)
    return model
  }

  func testTypingAndScrollingOnALongDocument() throws {
    try XCTSkipUnless(ProcessInfo.processInfo.environment["TERMDOWN_BENCH"] == "1", "set TERMDOWN_BENCH=1")
    let lines = Int(ProcessInfo.processInfo.environment["TERMDOWN_BENCH_LINES"] ?? "") ?? 4000
    let markdown = Self.longDocument(lines: lines)
    let palette = RenderPalette.fallback(dark: true)
    var model = Self.makeModel(markdown)
    let text = try XCTUnwrap(model.layout?.prepared.text)
    let middle = text.range(of: "MIDPOINT").location
    XCTAssertNotEqual(middle, NSNotFound)
    var now: UInt64 = 10_000_000_000
    var times: [String: Double] = [:]
    Self.run(model.beginEditing(at: now, rendered: middle + 3), model: &model, now: now, into: &times)
    XCTAssertTrue(model.isEditing)
    var rasterizer: Rasterizer?
    _ = Self.draw(model, palette: palette, rasterizer: &rasterizer)

    var typing = Samples()
    let typed = Array("the quick brown fox jumps over the lazy dog ")
    let rounds = Int(ProcessInfo.processInfo.environment["TERMDOWN_BENCH_ROUNDS"] ?? "") ?? 60
    for round in 0..<rounds {
      now += 50_000_000
      times = [:]
      let character = typed[round % typed.count]
      var start = Self.clock()
      var copy = model.edit!
      copy.insert(String(character))
      typing.add("edit+parse (main)", Self.milliseconds(since: start))
      start = Self.clock()
      let effects = model.handle(.key(.char(character)), at: now)
      let key = Self.milliseconds(since: start)
      Self.run(effects, model: &model, now: now, into: &times)
      let raster = Self.draw(model, palette: palette, rasterizer: &rasterizer)
      typing.add("key (main)", key)
      for name in ["prepare", "layout", "apply (main)"] { typing.add(name, times[name] ?? 0) }
      typing.add("rasterizer (main)", raster.rebuild)
      typing.add("draw pane (main)", raster.draw)
      typing.add("total to frame", key + times.values.reduce(0, +) + raster.rebuild + raster.draw)
    }
    XCTAssertTrue(model.edit?.source.contains("MIDthe quick") ?? false)

    // Scrolling in edit mode and in the view, a wheel step at a time, drawing the whole pane each step.
    var scrolling = Samples()
    for mode in ["edit", "view"] {
      if mode == "view" { Self.run(model.endEditing(at: now), model: &model, now: now, into: &times) }
      for round in 0..<60 {
        now += 20_000_000
        let wheel: MouseEvent.Kind = round < 30 ? .wheelDown : .wheelUp
        let start = Self.clock()
        let effects = model.handle(.mouse(MouseEvent(kind: wheel, x: 400, y: 400, button: 0)), at: now)
        let key = Self.milliseconds(since: start)
        times = [:]
        Self.run(effects, model: &model, now: now, into: &times)
        let raster = Self.draw(model, palette: palette, rasterizer: &rasterizer)
        scrolling.add("\(mode) wheel (main)", key + times.values.reduce(0, +))
        scrolling.add("\(mode) draw pane", raster.rebuild + raster.draw)
      }
    }

    print(
      """
      typing benchmark: \(lines) lines, \(markdown.utf8.count) bytes, pane \(Int(Self.paneWidth))x\(Int(Self.paneHeight)) px
      keystroke (\(rounds) samples):
      \(typing.report)
      scroll step (30 down, 30 up):
      \(scrolling.report)
      """)
  }
}
