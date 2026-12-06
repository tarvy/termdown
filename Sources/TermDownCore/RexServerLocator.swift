import Foundation

public enum RexServerLocatorError: Error, Equatable, CustomStringConvertible {
  /// `after` is the timeout, in whole seconds, the silent servers were given.
  case notFound(noAnswer: [String], after: Int = 3)
  case tooOld(label: String, revision: Int)
  case noAnswer(label: String, after: Int = 3)
  case unknownHost(label: String)
  /// `rex hosts` failed, so no remote server could be asked.
  case hostsUnreadable

  public var description: String {
    switch self {
    case .notFound(let noAnswer, let after):
      if noAnswer.isEmpty { return "termdown: no Rex server this Mac knows holds this pane" }
      return "termdown: could not find the Rex server for this pane. No answer from: "
        + "\(noAnswer.joined(separator: ", ")) (after \(after)s). Check them with rex hosts check."
    case .tooOld(let label, let revision):
      return "termdown: \(label) runs Rex API revision \(revision); previews of its panes need revision "
        + "\(RexServer.minimumAPIRevision) or later. Update Rex on \(label)."
    case .noAnswer(let label, let after):
      return "termdown: \(label) did not answer (after \(after)s)"
    case .unknownHost(let label):
      return "termdown: \(label) is not one of this Mac's Rex hosts. See rex hosts."
    case .hostsUnreadable:
      return "termdown: could not read this Mac's Rex hosts to find the server for this pane. "
        + "Check them with rex hosts."
    }
  }
}

/// Finds the Rex server that holds a pane: this Mac's own first, then the one remembered for the session, then every
/// host `rex hosts` lists, all at once.
public struct RexServerLocator: @unchecked Sendable {
  /// How long one server gets to answer. The runner must be safe to call from several threads.
  public var timeout: TimeInterval = 3

  private let rex: String
  private let runner: ProcessRunning
  private let cache: URL
  private let lock: URL
  private let now: () -> Date

  public init(rex: String, runner: ProcessRunning, cache: URL, lock: URL, now: @escaping () -> Date = Date.init) {
    self.rex = rex
    self.runner = runner
    self.cache = cache
    self.lock = lock
    self.now = now
  }

  // MARK: - Pure helpers

  /// Labels to probe, in `rex hosts` order: not `home`, and not a host whose first endpoint an earlier one has.
  public static func candidateLabels(hostsJSON: Data) -> [String] {
    guard let object = (try? JSONSerialization.jsonObject(with: hostsJSON)) as? [String: Any],
      let hosts = object["hosts"] as? [[String: Any]]
    else { return [] }
    var seen = Set<String>()
    var labels: [String] = []
    for entry in hosts {
      guard let host = entry["host"] as? [String: Any], let label = host["label"] as? String,
        !label.isEmpty, label != "home"
      else { continue }
      if let endpoint = (host["endpoints"] as? [String])?.first, !seen.insert(endpoint).inserted { continue }
      labels.append(label)
    }
    return labels
  }

  /// Every label and endpoint `rex hosts` lists, so a `-S` value can be told apart from a typo. Nil when the answer
  /// cannot be read.
  static func knownNames(hostsJSON: Data) -> Set<String>? {
    guard let object = (try? JSONSerialization.jsonObject(with: hostsJSON)) as? [String: Any],
      let hosts = object["hosts"] as? [[String: Any]]
    else { return nil }
    var names: Set<String> = ["home"]
    for entry in hosts {
      guard let host = entry["host"] as? [String: Any] else { continue }
      if let label = host["label"] as? String, !label.isEmpty { names.insert(label) }
      names.formUnion(host["endpoints"] as? [String] ?? [])
    }
    return names
  }

  /// Whether the first result of `target.resolve` found its target.
  static func resolved(_ targetResolveJSON: Data) -> Bool {
    guard let object = (try? JSONSerialization.jsonObject(with: targetResolveJSON)) as? [String: Any],
      let results = object["results"] as? [[String: Any]]
    else { return false }
    return results.first?["status"] as? String == "resolved"
  }

  // MARK: - Locating

  public func locate(block: String, session: String?) throws -> RexServer {
    if case .resolved = resolve(block: block, label: nil) {
      return try localServer()
    }

    var asked = Set<String>()
    var silent = Set<String>()
    if let session, let remembered = RexServerCache.load(cache).server(session: session), !remembered.isLocal {
      asked.insert(remembered.label)
      switch resolve(block: block, label: remembered.label) {
      case .resolved: return remembered
      case .silent: silent.insert(remembered.label)
      case .missing: break
      }
    }

    let hosts = (try? runner.run(rex, ["hosts", "--json"], timeout: hardLimit))
    let hostsRead = hosts?.status == 0
    let candidates = RexServerLocator.candidateLabels(hostsJSON: hostsRead ? hosts?.stdout ?? Data() : Data())
      .filter { !asked.contains($0) }
    let outcome = probe(block: block, labels: candidates)
    silent.formUnion(outcome.silent)

    guard let label = outcome.winner else {
      if let session { forget(session: session) }
      let ordered = (Array(asked) + candidates).filter { silent.contains($0) }
      if ordered.isEmpty, !hostsRead { throw RexServerLocatorError.hostsUnreadable }
      throw RexServerLocatorError.notFound(noAnswer: ordered, after: Int(timeout))
    }
    return try identify(label: label, remembering: session)
  }

  /// The identity of the server behind `label`. This Mac's own server, reached by its network address, is local.
  public func identify(label: String) throws -> RexServer {
    try identify(label: label, remembering: nil)
  }

  // MARK: - Internals

  private enum Answer { case resolved, missing, silent }

  /// A little longer than `rex --timeout`, so a wedged process cannot outlive it.
  private var hardLimit: TimeInterval { timeout + 2 }

  private var timeoutArgument: String { "\(Int(timeout))s" }

  private func resolve(block: String, label: String?) -> Answer {
    let query = (try? JSONEncoder.withoutEscapedSlashes.encode(block)).flatMap { String(data: $0, encoding: .utf8) }
    guard let query else { return .silent }
    var arguments = ["--timeout", timeoutArgument, "api", "call", "target.resolve"]
    arguments.append("{\"kinds\":[\"block\"],\"queries\":[\(query)]}")
    if let label { arguments = ["-S", label] + arguments }
    guard let result = try? runner.run(rex, arguments, timeout: hardLimit), result.status == 0 else { return .silent }
    return RexServerLocator.resolved(result.stdout) ? .resolved : .missing
  }

  /// Resolves on every label at once and returns on the first that holds the block, or when all have answered.
  /// Probes that finish later are ignored.
  private func probe(block: String, labels: [String]) -> (winner: String?, silent: Set<String>) {
    guard !labels.isEmpty else { return (nil, []) }
    final class State: @unchecked Sendable {
      let lock = NSLock()
      var winner: String?
      var silent = Set<String>()
      var remaining: Int
      init(_ remaining: Int) { self.remaining = remaining }
    }
    let state = State(labels.count)
    let done = DispatchSemaphore(value: 0)
    let queue = DispatchQueue(label: "termdown.locate", attributes: .concurrent)
    for label in labels {
      queue.async {
        let answer = self.resolve(block: block, label: label)
        let finish = state.lock.withLock { () -> Bool in
          state.remaining -= 1
          if answer == .resolved, state.winner == nil { state.winner = label }
          if answer == .silent { state.silent.insert(label) }
          return state.winner != nil || state.remaining == 0
        }
        if finish { done.signal() }
      }
    }
    done.wait()
    return state.lock.withLock { (state.winner, state.silent) }
  }

  private func whoami(label: String?) -> Data? {
    let arguments = label.map { ["-S", $0, "--timeout", timeoutArgument, "whoami", "--json"] } ?? ["whoami", "--json"]
    guard let result = try? runner.run(rex, arguments, timeout: hardLimit), result.status == 0 else { return nil }
    return result.stdout
  }

  private func localServer() throws -> RexServer {
    guard let data = whoami(label: nil), let server = RexServer.fromWhoami(data, label: "", isLocal: true) else {
      throw RexServerLocatorError.noAnswer(label: "this Mac", after: Int(hardLimit))
    }
    return server
  }

  private func identify(label: String, remembering session: String?) throws -> RexServer {
    guard let data = whoami(label: label), var server = RexServer.fromWhoami(data, label: label, isLocal: false) else {
      if let hosts = try? runner.run(rex, ["hosts", "--json"], timeout: hardLimit), hosts.status == 0,
        let known = RexServerLocator.knownNames(hostsJSON: hosts.stdout), !known.contains(label)
      {
        throw RexServerLocatorError.unknownHost(label: label)
      }
      throw RexServerLocatorError.noAnswer(label: label, after: Int(timeout))
    }
    if let mine = try? localServer(), mine.instanceID == server.instanceID {
      server = mine
    }
    guard server.apiRevision >= RexServer.minimumAPIRevision else {
      throw RexServerLocatorError.tooOld(label: server.isLocal ? "this Mac" : label, revision: server.apiRevision)
    }
    if let session, !server.isLocal { remember(session: session, server: server) }
    return server
  }

  private func remember(session: String, server: RexServer) {
    OpenLock.holding(lock) {
      var stored = RexServerCache.load(cache)
      stored.remember(session: session, server: server, now: now())
      try? stored.save(cache)
    }
  }

  private func forget(session: String) {
    OpenLock.holding(lock) {
      var stored = RexServerCache.load(cache)
      guard stored.sessions[session] != nil else { return }
      stored.forget(session: session)
      try? stored.save(cache)
    }
  }
}

extension JSONEncoder {
  fileprivate static var withoutEscapedSlashes: JSONEncoder {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.withoutEscapingSlashes]
    return encoder
  }
}
