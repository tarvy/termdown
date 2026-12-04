import Foundation

/// Keeps a remote preview's mirror in step with the helper's reports: re-pulls the document when it changes, learns
/// image sizes from `changed`, and pulls the images the document uses. Not thread-safe: the caller runs every method
/// on one serial queue.
public final class RemoteMirrorSync {
  /// What the caller does for the sync: tell the helper what to watch, show or clear the viewer's notice, or call
  /// `pullPending` shortly, once the images reported together have all arrived.
  public enum Effect: Equatable, Sendable {
    case watch([String])
    case notice(String)
    case clearNotice
    case schedulePull
  }

  private struct Stamp: Equatable {
    let size: Int64
    let mtime: Int64
  }

  private let rex: String
  private let server: RexServer
  private let mirror: RemoteMirror
  private let document: String
  private let runner: ProcessRunning
  /// What failed pulls are noted with.
  public var log: (String) -> Void = { _ in }

  /// The remote images the mirrored document uses, at most `RemoteMirror.maxImages`.
  public private(set) var images: [String] = []
  private var documentStamp: Stamp?
  private var documentGone = false
  private var pulled: [String: Stamp] = [:]
  private var pending: [(path: String, stamp: Stamp)] = []

  public init(rex: String, server: RexServer, mirror: RemoteMirror, document: String, runner: ProcessRunning) {
    self.rex = rex
    self.server = server
    self.mirror = mirror
    self.document = document
    self.runner = runner
  }

  /// The paths the helper should watch: the document, then its images.
  public var watchPaths: [String] { [document] + images }

  /// Copies the document into the mirror; returns Rex's message when it could not.
  public func pullDocument() -> String? {
    copy(RemoteMirror.singleCopyArguments(server: server, remotePath: document, mirror: mirror))
  }

  /// Notes the document's state as HELLO reported it, after the first pull, and reads its images.
  public func begin(stamp: RemoteFileState?) {
    if let size = stamp?.size, let mtime = stamp?.mtimeNs { documentStamp = Stamp(size: size, mtime: mtime) }
    images = readImages()
  }

  public func handle(_ control: RelayControl) -> [Effect] {
    switch control {
    case .changed(let path, let size, let mtime) where path == document:
      let stamp = Stamp(size: size, mtime: mtime)
      if !documentGone && documentStamp == stamp { return [] }
      if let message = pullDocument() {
        // Rex's message is flattened and cut so the whole notice stays one line the viewer accepts.
        let detail = ViewerMessage.noticeText(message, limit: 300)
        return [
          .notice(ViewerMessage.noticeText("Could not update from \(server.label): \(detail); showing the last copy"))
        ]
      }
      documentStamp = stamp
      var effects: [Effect] = []
      if documentGone {
        documentGone = false
        effects.append(.clearNotice)
      }
      images = readImages()
      return effects + [.watch(watchPaths)]
    case .changed(let path, let size, let mtime) where images.contains(path):
      let stamp = Stamp(size: size, mtime: mtime)
      guard size <= RemoteMirror.maxImageBytes, pulled[path] != stamp,
        !pending.contains(where: { $0.path == path && $0.stamp == stamp })
      else { return [] }
      let first = pending.isEmpty
      pending.removeAll { $0.path == path }
      pending.append((path, stamp))
      return first ? [.schedulePull] : []
    case .gone(let path) where path == document:
      documentGone = true
      let name = (document as NSString).lastPathComponent
      return [.notice("\(name) was deleted on \(server.label); showing the last copy")]
    case .gone(let path):
      pulled[path] = nil
      return []
    default:
      return []
    }
  }

  /// Copies the images reported since the last call, one `rex cp` per directory. `rex cp` copies nothing when one of
  /// its sources is missing, so a group that fails is retried one file at a time and the files that still fail are
  /// skipped.
  public func pullPending() {
    let batch = pending
    pending = []
    let stamps = Dictionary(batch.map { ($0.path, $0.stamp) }, uniquingKeysWith: { $1 })
    for group in RemoteMirror.copyArguments(server: server, remotePaths: batch.map(\.path), mirror: mirror) {
      let sources = group.filter { $0.hasPrefix(":") }.map { String($0.dropFirst()) }
      if copy(group) == nil {
        for path in sources { pulled[path] = stamps[path] }
        continue
      }
      for path in sources {
        if let message = copy(RemoteMirror.singleCopyArguments(server: server, remotePath: path, mirror: mirror)) {
          log("skipped \(path): \(message)")
        } else {
          pulled[path] = stamps[path]
        }
      }
    }
  }

  /// Runs one `rex cp` into the mirror, creating its local folder first; nil on success, else what Rex said.
  private func copy(_ arguments: [String]) -> String? {
    if let destination = arguments.last {
      try? FileManager.default.createDirectory(atPath: destination, withIntermediateDirectories: true)
    }
    do {
      let result = try runner.run(rex, arguments)
      if result.status == 0 { return nil }
      let said = String(decoding: result.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
      return said.isEmpty ? "rex cp exited with status \(result.status)" : said
    } catch {
      return "\(error)"
    }
  }

  private func readImages() -> [String] {
    guard let text = try? String(contentsOf: mirror.localPath(forRemote: document), encoding: .utf8) else { return [] }
    return RemoteMirror.imageReferences(in: text, documentPath: document)
  }
}

/// The relay pane beside the person's pane on a remote server: whether its helper is still running, the last line it
/// printed, and closing it.
public final class RelayPane: @unchecked Sendable {
  public enum State: Equatable, Sendable { case running, exited, gone }
  public enum WaitEnd: Equatable, Sendable {
    /// The pane closed, or its program exited; `lastLine` is what it printed last, when it could still be read.
    case ended(lastLine: String?)
    /// The caller said to stop watching.
    case done
  }

  private let rex: String
  private let server: RexServer
  private let session: String
  public let block: String
  private let runner: ProcessRunning

  public init(rex: String, server: RexServer, session: String, block: String, runner: ProcessRunning) {
    self.rex = rex
    self.server = server
    self.session = session
    self.block = block
    self.runner = runner
  }

  /// A pane whose helper exited with a non-zero status stays open (U7), so an exited program counts as an end too.
  /// A call that fails counts as running.
  public func state() -> State {
    let query = (try? JSONSerialization.data(withJSONObject: ["kinds": ["block"], "queries": [block]])) ?? Data()
    let arguments = server.rexArguments(["api", "call", "target.resolve", String(decoding: query, as: UTF8.self)])
    guard let resolved = try? runner.run(rex, arguments, timeout: 3), resolved.status == 0 else { return .running }
    guard RexServerLocator.resolved(resolved.stdout) else { return .gone }
    let process = try? runner.run(
      rex, server.rexArguments(["block", "call", "-s", session, "-b", block, "process", "{}"]), timeout: 3)
    let object = process.flatMap { (try? JSONSerialization.jsonObject(with: $0.stdout)) as? [String: Any] }
    return object?["last_exit"] is [String: Any] ? .exited : .running
  }

  /// The last non-empty line on the pane's screen, while the pane is still there.
  public func lastLine() -> String? {
    guard
      let screen = try? runner.run(
        rex, server.rexArguments(["capture", "-b", block, "--trim", "--unwrap"]), timeout: 3),
      screen.status == 0
    else { return nil }
    return RemotePreviewRecord.lastLine(of: String(decoding: screen.stdout, as: UTF8.self))
  }

  /// Checks the pane every `interval` until it ends or `isDone` says to stop; `isDone` is asked every 0.1 s.
  public func waitForEnd(interval: TimeInterval, isDone: () -> Bool) -> WaitEnd {
    while true {
      var waited: TimeInterval = 0
      repeat {
        if isDone() { return .done }
        if waited < interval { Thread.sleep(forTimeInterval: min(0.1, interval - waited)) }
        waited += 0.1
      } while waited < interval
      switch state() {
      case .running: continue
      case .exited: return .ended(lastLine: lastLine())
      case .gone: return .ended(lastLine: nil)
      }
    }
  }

  public func close() {
    _ = try? runner.run(rex, server.rexArguments(["block", "close", block, "-s", session]), timeout: 3)
  }
}
