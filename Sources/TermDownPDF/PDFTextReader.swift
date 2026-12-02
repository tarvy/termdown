import Foundation
import PDFKit

/// Reads the text of every page of a PDF on a background queue, from a `PDFDocument` of its own, so a long document
/// does not hold up the main thread. Only the latest read reports; an earlier one still running is ignored.
///
/// `read` and the callback run on the main thread.
final class PDFTextReader: @unchecked Sendable {
  private let queue = DispatchQueue(label: "termdown.pdf.text", qos: .userInitiated)
  private var generation = 0

  /// Reads `url` and calls `done` on the main thread with each page's text, or nil when the file cannot be read.
  func read(_ url: URL, done: @escaping @MainActor @Sendable ([String]?) -> Void) {
    generation += 1
    let wanted = generation
    queue.async { [weak self] in
      let pages = autoreleasepool { () -> [String]? in
        guard let document = PDFDocument(url: url), !document.isLocked else { return nil }
        return (0..<document.pageCount).map { document.page(at: $0)?.string ?? "" }
      }
      DispatchQueue.main.async { [weak self] in
        guard let self, self.generation == wanted else { return }
        MainActor.assumeIsolated { done(pages) }
      }
    }
  }

  /// Forgets any read on its way.
  func cancel() {
    generation += 1
  }
}
