import CoreGraphics
import Foundation
import TermDownCore
import TermDownLayout
import XCTest

@testable import TermDownRender

/// Writes speedy review's look for a person to check (TERMDOWN_REVIEW_IMAGES=1): the page with and without the red
/// tint, light and dark, and the badge's flame frame by frame.
final class SpeedyImageTests: XCTestCase {
  func testWriteSpeedyImages() throws {
    try XCTSkipUnless(
      ProcessInfo.processInfo.environment["TERMDOWN_REVIEW_IMAGES"] == "1", "set TERMDOWN_REVIEW_IMAGES=1")
    let out = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .appendingPathComponent("../../.build/review-images/speedy").standardizedFileURL
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    let markdown =
      "# Launch plan\n\nWe ship the **beta** on Friday, after the [checklist](https://example.com) is done.\n\n"
      + "- confirm the rollout window\n- tell support\n\n> Keep the first week quiet.\n"
    for dark in [true, false] {
      let base = RenderPalette.fallback(dark: dark)
      for (name, palette) in [("plain", base), ("speedy", base.speedyTinted())] {
        let prepared = PreparedDocument(
          markdown: markdown, typography: Typography(bodySize: 15, zoom: 1, backingScale: 2))
        let page = prepared.layout(LayoutInput(width: 900, expandedDetails: [], prefersDark: dark))
        let image = try XCTUnwrap(
          Rasterizer(layout: page, palette: palette).render(CGRect(x: 0, y: 0, width: 900, height: page.height)))
        try XCTUnwrap(image.pngData()).write(to: out.appendingPathComponent("\(dark ? "dark" : "light")-\(name).png"))
      }
      for frame in 0..<6 {
        let content = StatusBarContent(
          fileName: "launch-plan.md", folder: "~/drafts", progress: ScrollProgress(start: 0, fraction: 0),
          review: ReviewBarContent(
            legend: ViewerReviewLegend.sample, marks: 2, speedy: true, flame: frame))
        let bitmap = try XCTUnwrap(RasterBitmap(width: 2600, height: 44))
        StatusBar(palette: base, backingScale: 2).draw(
          content, in: CGRect(x: 0, y: 0, width: 2600, height: 44), bitmap: bitmap)
        try XCTUnwrap(bitmap.pngData()).write(
          to: out.appendingPathComponent("\(dark ? "dark" : "light")-bar-\(frame).png"))
      }
    }
  }
}

private enum ViewerReviewLegend {
  static let sample = [
    LegendEntry(key: "1", label: "Delete", short: "Del", color: "#ef4444"),
    LegendEntry(key: "2", label: "Awkward", short: "Awk", color: "#f59e0b"),
  ]
}
