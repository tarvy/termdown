import Foundation
import PDFKit

/// Reads the text of every page of a PDF on a background queue, from a `PDFDocument` of its own, so a long document
/// does not hold up the main thread. Only the latest read reports; an earlier one still running is ignored.
///
/// `read` and the callback run on the main thread.
final class PDFTextReader: @unchecked Sendable {
  /// A version of a file on disk, as its size and modification time say.
  struct Stamp: Equatable, Sendable {
    var size: Int
    var modified: Date

    init?(_ url: URL) {
      guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
        let size = (attributes[.size] as? NSNumber)?.intValue, let modified = attributes[.modificationDate] as? Date
      else { return nil }
      self.size = size
      self.modified = modified
    }
  }

  private let queue = DispatchQueue(label: "termdown.pdf.text", qos: .userInitiated)
  private var generation = 0

  /// Reads `url` and calls `done` on the main thread with each page's text. Nil when the file cannot be read, or is
  /// not the version `expecting` names before and after the read (so one version's text is never paired with
  /// another's pages).
  func read(_ url: URL, expecting: Stamp?, done: @escaping @MainActor @Sendable ([String]?) -> Void) {
    generation += 1
    let wanted = generation
    queue.async { [weak self] in
      let pages = autoreleasepool { () -> [String]? in
        guard expecting == nil || Stamp(url) == expecting, let document = PDFDocument(url: url), !document.isLocked
        else { return nil }
        let pages = (0..<document.pageCount).map { document.page(at: $0)?.string ?? "" }
        return expecting == nil || Stamp(url) == expecting ? pages : nil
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
