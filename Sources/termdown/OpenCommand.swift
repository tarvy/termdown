import Foundation
import TermDownCore

struct OpenFailure: Error, CustomStringConvertible {
  let description: String
}

enum OpenCommand {
  static func run(_ arguments: OpenArguments) -> Never {
    do {
      let prepared = try prepare(arguments)
      _ = try OpenLock.holding(prepared.paths.openLock) { try open(prepared, requiresBlock: false) }
      exit(0)
    } catch {
      fail("\(error)", status: 1)
    }
  }

  struct Prepared {
    var arguments: OpenArguments
    var file: URL
    var runner: ProcessRunner
    var paths: SupportPaths
    var config: Config?
    var rex: String
    var termDown: String
    var viewerIsCurrent: Bool
    var target: PaneTarget
  }

  static func prepare(_ arguments: OpenArguments) throws -> Prepared {
    guard let file = validatedMarkdownFile(arguments.file) else {
      throw OpenFailure(description: "not a Markdown, PDF or HTML file: \(arguments.file)")
    }
    let runner = ProcessRunner()
    let paths = currentPaths()
    let config = try? ConfigStore.load(paths)
    guard let rex = config?.rexPath ?? locateExecutable("rex") else { throw OpenFailure(description: "rex not found") }
    let termDown = config?.termdownPath ?? ownExecutable().path
    let viewerIsCurrent = isSameExecutable(termDown, ownExecutable().path)

    let environment = ProcessInfo.processInfo.environment
    let caller = CallerPane.locate(environment: environment, runner: runner, rex: rex)
    let target = try openTarget(
      environment: caller?.environment(environment) ?? environment,
      inspectBlock: { try? rexJSON(runner, rex, ["block", "inspect", $0, "--json"]) },
      focusedTarget: { try focusedTarget(runner, rex) })
    return Prepared(
      arguments: arguments, file: file, runner: runner, paths: paths, config: config, rex: rex, termDown: termDown,
      viewerIsCurrent: viewerIsCurrent, target: target)
  }

  static func open(_ prepared: Prepared, requiresBlock: Bool) throws -> String? {
    let (file, runner, paths, rex, target) = (
      prepared.file, prepared.runner, prepared.paths, prepared.rex, prepared.target
    )
    var previews: [PreviewPane] = []
    if let window = target.window {
      let blocks = try rexJSON(runner, rex, ["block", "ls", "-s", target.session, "--json"])
      previews = reachablePreviews(previewBlocks(blockListJSON: blocks, window: window)) {
        ViewerSocketClient.query(paths.viewerSocket(block: $0))
      }
    }
    let knownPreviews =
      requiresBlock
      ? previewBlockIDs(
        blockListJSON: (try? rexJSON(runner, rex, ["block", "ls", "-s", target.session, "--json"])) ?? Data())
      : []

    let origin =
      prepared.viewerIsCurrent ? ViewerOrigin(themeSourceBlock: target.block, opener: target.block) : ViewerOrigin()
    let outcome = resolveOpen(
      target: target, file: file, previews: previews,
      policy: prepared.arguments.policy(prepared.config?.previewMode ?? .perFile)
    ) { ViewerSocketClient.send(path: $1, to: paths.viewerSocket(block: $0)) }
    var runJSON: Data?
    switch outcome {
    case .reused:
      break
    case .split(let placement):
      runJSON = try rexJSON(
        runner, rex,
        splitArguments(placement: placement, file: file, termDown: prepared.termDown, origin: origin))
    case .newTab(let session):
      runJSON = try rexJSON(
        runner, rex, tabArguments(session: session, file: file, termDown: prepared.termDown, origin: origin))
    }
    guard requiresBlock else { return nil }
    return openedPreviewBlock(outcome: outcome, runJSON: runJSON, knownPreviews: knownPreviews) {
      try? rexJSON(runner, rex, ["block", "ls", "-s", target.session, "--json"])
    }
  }

  /// The rex executable, from the config or the PATH.
  static func rexExecutable() -> String? {
    (try? ConfigStore.load(currentPaths()))?.rexPath ?? locateExecutable("rex")
  }

  /// The previews in the caller's own tab (its live pane's window), or nil when that tab cannot be read. Only this tab
  /// counts: a preview elsewhere is never the one beside the caller.
  static func callerTabPreviews(callerBlock: String?) -> [PreviewPane]? {
    guard let block = callerBlock, !block.isEmpty else { return nil }
    let runner = ProcessRunner()
    let paths = currentPaths()
    guard let rex = rexExecutable(),
      let inspect = try? rexJSON(runner, rex, ["block", "inspect", block, "--json"]),
      let target = callerTarget(blockInspectJSON: inspect), let window = target.window,
      let blocks = try? rexJSON(runner, rex, ["block", "ls", "-s", target.session, "--json"])
    else { return nil }
    return reachablePreviews(previewBlocks(blockListJSON: blocks, window: window)) {
      ViewerSocketClient.query(paths.viewerSocket(block: $0))
    }
  }

  private static func focusedTarget(_ runner: ProcessRunning, _ rex: String) throws -> PaneTarget {
    let clients = try rexJSON(runner, rex, ["client", "ls", "--json"])
    let sessions = try rexJSON(runner, rex, ["ls", "--json"])
    guard
      let session = selectSession(
        lastFocused: readLastFocusedSession(), clientListJSON: clients, sessionListJSON: sessions)
    else { fail("no Rex session found", status: 1) }
    let inspect = try rexJSON(runner, rex, ["session", "inspect", session, "--json"])
    return resolveTarget(sessionInspectJSON: inspect, session: session)
  }

  private static func validatedMarkdownFile(_ argument: String) -> URL? {
    let url = URL(fileURLWithPath: argument).standardizedFileURL
    let shown =
      ["md", "markdown"].contains(url.pathExtension.lowercased()) || [.pdf, .html].contains(DocumentKind(url: url))
    guard shown else {
      return nil
    }
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
      !isDirectory.boolValue
    else { return nil }
    return url
  }

  private struct RexFailure: Error, CustomStringConvertible {
    let description: String
  }

  private static func rexJSON(_ runner: ProcessRunning, _ rex: String, _ arguments: [String]) throws
    -> Data
  {
    let result = try runner.run(rex, arguments)
    guard result.status == 0 else {
      let message = String(decoding: result.stderr, as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      throw RexFailure(description: message.isEmpty ? "rex exited with \(result.status)" : message)
    }
    return result.stdout
  }
}
