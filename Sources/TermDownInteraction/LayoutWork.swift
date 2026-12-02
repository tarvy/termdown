import CoreGraphics
import Foundation
import TermDownLayout
import TermDownSystem

public struct LayoutRequest: Equatable, @unchecked Sendable {
  public var generation: Int
  public var source: String?
  public var reuse: PreparedDocument?
  public var typography: Typography
  public var width: CGFloat
  public var expandedDetails: Set<BlockID>?
  public var scrollOffsets: [BlockID: CGFloat]
  public var carriedDetails: CarriedDetails?
  /// In-place editing: prepare editable blocks from their source map, revealing syntax at this caret.
  public var editing: EditingOptions?
  /// The editor's parse of `source`, reused instead of parsing again.
  public var editInputs: EditInputs?

  public var preparesAgain: Bool { source != nil || reuse == nil }

  public static func == (lhs: LayoutRequest, rhs: LayoutRequest) -> Bool {
    lhs.generation == rhs.generation && lhs.source == rhs.source && lhs.reuse === rhs.reuse
      && lhs.typography == rhs.typography && lhs.width == rhs.width && lhs.expandedDetails == rhs.expandedDetails
      && lhs.scrollOffsets == rhs.scrollOffsets && lhs.carriedDetails == rhs.carriedDetails
      && lhs.editing == rhs.editing && lhs.editInputs === rhs.editInputs
  }

  public func perform(_ providers: LayoutProviders = LayoutProviders()) -> PageLayout {
    layout(prepare(), providers)
  }

  /// The prepared document this request lays out: the editor's parse, the new source, or the one reused.
  public func prepare() -> PreparedDocument {
    if let inputs = editInputs, let editing, inputs.source == source {
      return PreparedDocument(inputs: inputs, typography: typography, editing: editing)
    } else if let source {
      return PreparedDocument(markdown: source, typography: typography, editing: editing)
    } else if let reuse {
      return reuse
    }
    return PreparedDocument(markdown: "", typography: typography)
  }

  /// Lays out a document `prepare()` returned at this request's width and state.
  public func layout(_ prepared: PreparedDocument, _ providers: LayoutProviders = LayoutProviders()) -> PageLayout {
    prepared.layout(
      LayoutInput(
        width: width,
        expandedDetails: carriedDetails?.resolve(prepared) ?? expandedDetails ?? prepared.initiallyExpandedDetails,
        prefersDark: providers.prefersDark, scrollOffsets: scrollOffsets, imageSize: providers.imageSize,
        diagramSize: providers.diagramSize))
  }
}

public struct LayoutProviders: Sendable {
  public var prefersDark: Bool
  public var imageSize: @Sendable (String) -> CGSize?
  public var diagramSize: @Sendable (String) -> CGSize?

  public init(
    prefersDark: Bool = false, imageSize: @escaping @Sendable (String) -> CGSize? = { _ in nil },
    diagramSize: @escaping @Sendable (String) -> CGSize? = { _ in nil }
  ) {
    self.prefersDark = prefersDark
    self.imageSize = imageSize
    self.diagramSize = diagramSize
  }
}

public final class LayoutWorker: @unchecked Sendable {
  public static var defaultStackSize: Int {
    #if DEBUG
      4 * 1024 * 1024
    #else
      1024 * 1024
    #endif
  }

  private final class JobQueue: @unchecked Sendable {
    let condition = NSCondition()
    var jobs: [() -> Void] = []
    var latest: (generation: Int, job: () -> Void)?
    var newestGeneration = Int.min
    var stopped = false

    func run() {
      while true {
        condition.lock()
        while jobs.isEmpty && latest == nil && !stopped { condition.wait() }
        let job: (() -> Void)?
        if !jobs.isEmpty {
          job = jobs.removeFirst()
        } else if let pending = latest {
          latest = nil
          job = pending.generation >= newestGeneration ? pending.job : {}
        } else {
          job = nil
        }
        condition.unlock()
        guard let job else { return }
        job()
      }
    }

    func enqueue(_ job: @escaping () -> Void) -> Bool {
      condition.lock()
      defer { condition.unlock() }
      guard !stopped else { return false }
      jobs.append(job)
      condition.signal()
      return true
    }

    func replaceLatest(generation: Int, _ job: @escaping () -> Void) {
      condition.lock()
      defer { condition.unlock() }
      guard !stopped, generation >= newestGeneration else { return }
      newestGeneration = generation
      latest = (generation, job)
      condition.signal()
    }

    func isCurrent(_ generation: Int) -> Bool {
      condition.lock()
      defer { condition.unlock() }
      return generation >= newestGeneration
    }

    func stop() {
      condition.lock()
      stopped = true
      latest = nil
      condition.broadcast()
      condition.unlock()
    }
  }

  public let stackSize: Int
  private let queue = JobQueue()

  public init(stackSize: Int = LayoutWorker.defaultStackSize, name: String = "termdown.layout") {
    self.stackSize = max(stackSize, 1024 * 1024)
    let thread = Thread { [queue] in
      mdv_install_alternate_signal_stack()
      queue.run()
    }
    thread.stackSize = self.stackSize
    thread.name = name
    thread.start()
  }

  deinit { queue.stop() }

  public func submit(_ job: @escaping @Sendable () -> Void) {
    _ = queue.enqueue(job)
  }

  public func perform<T>(_ job: @escaping () -> T) -> T {
    let done = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var result: T?
    let accepted = queue.enqueue {
      result = job()
      done.signal()
    }
    guard accepted else { return job() }
    done.wait()
    return result!
  }

  public func layout(
    _ request: LayoutRequest, providers: LayoutProviders, completion: @escaping @Sendable (PageLayout) -> Void
  ) {
    let queue = self.queue
    queue.replaceLatest(generation: request.generation) {
      guard queue.isCurrent(request.generation) else { return }
      let page = request.perform(providers)
      guard queue.isCurrent(request.generation) else { return }
      completion(page)
    }
  }

  public func stop() { queue.stop() }
}
