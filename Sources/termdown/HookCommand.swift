import Foundation
import TermDownCore

/// `termdown hook plan` is what Claude Code runs before it leaves plan mode: it opens the plan for review beside the
/// agent's pane, waits for the verdict, and prints Claude Code's answer. `install`, `remove` and `status` manage that
/// hook in Claude Code's settings.
enum HookCommand {
  static let usage = "usage: termdown hook plan | termdown hook install|remove|status [--settings FILE]"

  static func run(_ arguments: [String]) -> Never {
    guard let action = arguments.first else { fail(usage, status: 64) }
    switch action {
    case "plan":
      plan()
    case "install", "remove", "status":
      var rest = Array(arguments.dropFirst())
      var settings = ClaudePlanHook.settingsFile(
        environment: ProcessInfo.processInfo.environment, home: FileManager.default.homeDirectoryForCurrentUser)
      if rest.count == 2, rest[0] == "--settings" {
        settings = URL(fileURLWithPath: (rest[1] as NSString).expandingTildeInPath)
        rest = []
      }
      guard rest.isEmpty else { fail(usage, status: 64) }
      exit(manage(action, settings: settings))
    default:
      fail(usage, status: 64)
    }
  }

  /// The termdown the hook runs: the configured one when setup recorded it, else this one.
  static var termdown: String {
    (try? ConfigStore.load(currentPaths()))?.termdownPath ?? ownExecutable().path
  }

  static func manage(_ action: String, settings: URL, quiet: Bool = false) -> Int32 {
    let say: (String) -> Void = { if !quiet { print($0) } }
    do {
      switch action {
      case "install":
        let changed = try ClaudePlanHook.install(at: settings, termdown: termdown)
        say(
          changed
            ? "Claude Code plans now open in termdown for review before they run (\(settings.path))."
            : "The plan review hook is already installed in \(settings.path).")
      case "remove":
        let changed = try ClaudePlanHook.remove(at: settings)
        say(
          changed
            ? "Removed the plan review hook from \(settings.path)."
            : "No plan review hook in \(settings.path).")
      default:
        let state = ClaudePlanHook.state(of: try ClaudePlanHook.read(settings), termdown: termdown)
        say("\(state.rawValue) \(settings.path)")
        return state == .outdated ? 1 : 0
      }
    } catch {
      FileHandle.standardError.write(Data("hook \(action) failed: \(error)\n".utf8))
      return 1
    }
    return 0
  }

  /// `termdown setup`: point a hook that runs another termdown at this one, and otherwise only say how to install it,
  /// since it changes what happens every time Claude Code leaves plan mode. Anything else about an installed hook, its
  /// timeout or where it sits, is the user's.
  static func offerInstall() {
    let settings = ClaudePlanHook.settingsFile(
      environment: ProcessInfo.processInfo.environment, home: FileManager.default.homeDirectoryForCurrentUser)
    let text = try? ClaudePlanHook.read(settings)
    if ClaudePlanHook.runsAnotherTermdown(text, termdown: termdown) {
      _ = manage("install", settings: settings)
    } else if ClaudePlanHook.state(of: text, termdown: termdown) == .missing {
      print("To review Claude Code plans in termdown before they run, run: termdown hook install")
    }
  }

  /// `termdown uninstall`: take termdown's hook out of Claude Code's settings, saying so only when it was there.
  static func removeQuietly() {
    let settings = ClaudePlanHook.settingsFile(
      environment: ProcessInfo.processInfo.environment, home: FileManager.default.homeDirectoryForCurrentUser)
    do {
      if try ClaudePlanHook.remove(at: settings) { print("Removed the plan review hook from \(settings.path).") }
    } catch {
      FileHandle.standardError.write(Data("hook remove failed: \(error)\n".utf8))
    }
  }

  // MARK: The hook

  static func note(_ message: String) {
    FileHandle.standardError.write(Data("termdown: \(message)\n".utf8))
  }

  /// Exits with no output, so Claude Code carries on exactly as it would without termdown.
  static func standAside(_ reason: String? = nil) -> Never {
    if let reason { note("\(reason); Claude Code carries on as usual") }
    exit(0)
  }

  static func plan() -> Never {
    let data = FileHandle.standardInput.readDataToEndOfFile()
    guard let input = PlanHookInput.parse(data) else { standAside() }
    let environment = ProcessInfo.processInfo.environment
    guard let session = environment["REX_SESSION"], !session.isEmpty, let rex = OpenCommand.rexExecutable() else {
      standAside()
    }
    guard let block = CallerPane.locate(environment: environment, rex: rex)?.block else {
      standAside("no live Rex pane to open the plan beside")
    }
    let store = PlanHookStore(paths: currentPaths())
    if store.alreadyReviewed(input) { standAside() }
    let plan: URL
    do {
      plan = try store.keep(input)
    } catch {
      standAside("could not keep the plan for review (\(error))")
    }
    let result = store.resultFile()
    let runner = ProcessRunner(timeout: 10)
    // Rex can be slow to make a pane while the app is busy; a run that gives up too soon may still leave one behind.
    let listing = RexEditorPane.blockListArguments(session: session)
    let known = (try? runner.run(rex, listing)).map { PlanReviewPane.panes(blockListJSON: $0.stdout) } ?? []
    let arguments = PlanReviewPane.runArguments(
      session: session, block: block, termdown: ownExecutable().path, plan: plan, result: result, hook: getpid())
    let run = try? runner.run(rex, arguments, timeout: 60)
    guard let run, run.status == 0, let pane = RexEditorPane.blockID(runJSON: run.stdout) else {
      // The pane may exist even though rex did not say so. Its viewer also quits once this hook exits.
      if let after = try? runner.run(rex, listing) {
        for stray in PlanReviewPane.strays(blockListJSON: after.stdout, caller: block, known: known) {
          _ = try? runner.run(rex, RexEditorPane.closeArguments(block: stray, session: session))
        }
      }
      try? FileManager.default.removeItem(at: result)
      standAside("could not open the plan review pane")
    }

    let closePane = { _ = try? runner.run(rex, RexEditorPane.closeArguments(block: pane, session: session)) }
    // Claude Code stops a hook it gives up on, or one the person interrupts: the review pane goes with it.
    var signals: [DispatchSourceSignal] = []
    for number in [SIGTERM, SIGINT, SIGHUP] {
      signal(number, SIG_IGN)
      let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
      source.setEventHandler {
        closePane()
        try? FileManager.default.removeItem(at: result)
        exit(0)
      }
      source.resume()
      signals.append(source)
    }

    var outcome = PlanReviewWaiter.wait(for: result) {
      let inspect = try? runner.run(rex, RexEditorPane.inspectArguments(block: pane, session: session))
      guard let inspect else { return false }
      return RexEditorPane.classifyInspect(block: pane, status: inspect.status, stderr: inspect.stderr) == .notFound
    }
    if outcome == .timedOut { outcome = PlanReviewWaiter.afterTimeout(result, closePane: closePane) }
    var reviewed: String?
    if case .verdict = outcome {
      store.remember(input)
      reviewed = try? String(contentsOf: plan, encoding: .utf8)
    }
    try? FileManager.default.removeItem(at: result)
    withExtendedLifetime(signals) {}
    print(PlanHookResponse.json(outcome, input: input, reviewedPlan: reviewed))
    exit(0)
  }
}
