import XCTest

@testable import TermDownCore

final class OpenPlanTests: XCTestCase {
  private let caller = PaneTarget(session: "s", window: "w", block: "block:caller")
  private var directory: URL!

  override func setUpWithError() throws {
    directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      .resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: directory)
  }

  private func file(_ name: String) throws -> URL {
    let url = directory.appendingPathComponent(name)
    try Data("# \(name)".utf8).write(to: url)
    return url
  }

  private func preview(_ block: String, showing file: URL?, openedAt: Double, opener: String? = "block:caller")
    -> PreviewPane
  {
    PreviewPane(block: block, state: ViewerState(file: file?.path, openedAt: openedAt, opener: opener))
  }

  private func below(_ block: String) -> OpenOutcome {
    .split(.below(PaneTarget(session: "s", window: "w", block: block)))
  }

  func testFirstPreviewOpensBesideTheCallingPane() throws {
    let a = try file("a.md")
    for policy in [OpenPolicy.perFile, .new, .replace] {
      XCTAssertEqual(planOpen(target: caller, file: a, previews: [], policy: policy), .split(.beside(caller)))
    }
    XCTAssertEqual(
      planOpen(target: PaneTarget(session: "s", window: nil, block: nil), file: a, previews: [], policy: .perFile),
      .newTab(session: "s"))
    XCTAssertEqual(
      planOpen(target: PaneTarget(session: "s", window: "w", block: nil), file: a, previews: [], policy: .perFile),
      .newTab(session: "s"))
  }

  func testThePreviewShowingTheSameFileIsReused() throws {
    let a = try file("a.md")
    let b = try file("b.md")
    let previews = [preview("block:a", showing: a, openedAt: 1), preview("block:b", showing: b, openedAt: 2)]
    XCTAssertEqual(
      planOpen(target: caller, file: a, previews: previews, policy: .perFile),
      .reused(block: "block:a", message: a.path))
  }

  func testTheSameFileMatchesThroughSymlinksAndDotSegments() throws {
    let a = try file("a.md")
    let link = directory.appendingPathComponent("link.md")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: a)
    let previews = [preview("block:a", showing: link, openedAt: 1)]
    XCTAssertEqual(
      planOpen(target: caller, file: a, previews: previews, policy: .perFile),
      .reused(block: "block:a", message: link.path))
    let dotted = URL(fileURLWithPath: directory.path + "/./sub/../a.md")
    XCTAssertEqual(
      planOpen(target: caller, file: dotted, previews: previews, policy: .perFile),
      .reused(block: "block:a", message: link.path))
  }

  func testADifferentFileGetsANewPaneBelowTheNewestPreview() throws {
    let a = try file("a.md")
    let b = try file("b.md")
    let c = try file("c.md")
    let previews = [preview("block:b", showing: b, openedAt: 20), preview("block:a", showing: a, openedAt: 10)]
    XCTAssertEqual(planOpen(target: caller, file: c, previews: previews, policy: .perFile), below("block:b"))
  }

  func testPreviewsThatDoNotAnswerAreOlderThanAnyThatDo() throws {
    let a = try file("a.md")
    let c = try file("c.md")
    let previews = [
      preview("block:a", showing: a, openedAt: 5), PreviewPane(block: "block:old", state: nil),
    ]
    XCTAssertEqual(planOpen(target: caller, file: c, previews: previews, policy: .perFile), below("block:a"))
    let silent = [PreviewPane(block: "block:first", state: nil), PreviewPane(block: "block:second", state: nil)]
    XCTAssertEqual(planOpen(target: caller, file: c, previews: silent, policy: .perFile), below("block:second"))
  }

  func testAFileReachedThroughAnInViewerLinkCountsAsShown() throws {
    let a = try file("a.md")
    let b = try file("b.md")
    let navigated = [preview("block:p", showing: b, openedAt: 1)]
    XCTAssertEqual(
      planOpen(target: caller, file: b, previews: navigated, policy: .perFile),
      .reused(block: "block:p", message: b.path))
    XCTAssertEqual(planOpen(target: caller, file: a, previews: navigated, policy: .perFile), below("block:p"))
  }

  private final class FakeClock {
    var now = Date(timeIntervalSince1970: 1000)
    var slept: TimeInterval = 0

    func sleep(_ seconds: TimeInterval) {
      slept += seconds
      now += seconds
    }

    func previews(_ blocks: [String], probe: (String) -> PreviewProbe) -> [PreviewPane] {
      reachablePreviews(blocks, now: { self.now }, sleep: sleep, probe: probe)
    }
  }

  func testAStartingPreviewIsRetriedUntilItAnswers() throws {
    let a = try file("a.md")
    let state = ViewerState(file: a.path, openedAt: 1, opener: "block:caller")
    let clock = FakeClock()
    var probes: [String: Int] = [:]
    let previews = clock.previews(["block:starting", "block:old"]) { block in
      probes[block, default: 0] += 1
      if block == "block:old" { return .silent }
      return probes[block]! < 4 ? .unreachable : .answered(state)
    }
    XCTAssertEqual(
      previews, [PreviewPane(block: "block:starting", state: state), PreviewPane(block: "block:old", state: nil)])
    XCTAssertEqual(probes, ["block:starting": 4, "block:old": 1])
    XCTAssertEqual(clock.slept, 3 * previewProbeInterval, accuracy: 1e-6)
    XCTAssertEqual(
      planOpen(target: caller, file: a, previews: previews, policy: .perFile),
      .reused(block: "block:starting", message: a.path))
  }

  func testAPreviewThatNeverAnswersBecomesAnAnchorAfterTheStartupWindow() throws {
    let a = try file("a.md")
    let clock = FakeClock()
    var attempts = 0
    let previews = clock.previews(["block:starting"]) { _ in
      attempts += 1
      return .unreachable
    }
    XCTAssertEqual(previews, [PreviewPane(block: "block:starting", state: nil)])
    XCTAssertEqual(clock.slept, previewStartupWindow, accuracy: 1e-6)
    XCTAssertGreaterThan(attempts, 2)
    for policy in [OpenPolicy.perFile, .new] {
      XCTAssertEqual(planOpen(target: caller, file: a, previews: previews, policy: policy), below("block:starting"))
    }
    XCTAssertEqual(
      planOpen(target: caller, file: a, previews: previews, policy: .replace),
      .reused(block: "block:starting", message: a.path))
  }

  func testReplacingIntoAPreviewThatStillCannotTakeMessagesStacksBelowIt() throws {
    let a = try file("a.md")
    let b = try file("b.md")
    var delivered: [String] = []
    let starting = PreviewPane(block: "block:starting", state: nil)
    let outcome = resolveOpen(target: caller, file: a, previews: [starting], policy: .replace) { block, _ in
      delivered.append(block)
      return false
    }
    XCTAssertEqual(delivered, ["block:starting"])
    XCTAssertEqual(outcome, below("block:starting"))
    delivered = []
    let mixed = resolveOpen(
      target: caller, file: a, previews: [preview("block:old", showing: b, openedAt: 1), starting], policy: .replace
    ) { block, _ in
      delivered.append(block)
      return block == "block:old"
    }
    XCTAssertEqual(delivered, ["block:old"])
    XCTAssertEqual(mixed, .reused(block: "block:old", message: a.path))
  }

  /// An HTML page is shown by a viewer of its own: it never replaces the file of a Markdown or PDF preview, which
  /// could not show it, and always gets a pane of its own.
  func testAnHTMLPageNeverReusesAPreview() throws {
    let page = try file("page.html")
    let b = try file("b.md")
    var delivered: [String] = []
    for policy in [OpenPolicy.replace, .perFile] {
      let outcome = resolveOpen(
        target: caller, file: page, previews: [preview("block:old", showing: b, openedAt: 1)], policy: policy
      ) { block, _ in
        delivered.append(block)
        return true
      }
      if case .reused = outcome { XCTFail("reused a preview for \(policy)") }
    }
    XCTAssertEqual(delivered, [])
  }

  /// An HTML pane in the tab answers the probe at once with its page and is never handed a Markdown file, which it
  /// could not show: `open` neither waits for it nor delivers to it.
  func testAnHTMLPaneIsProbedWithoutWaitingAndNeverReused() throws {
    let a = try file("a.md")
    let b = try file("b.md")
    let page = try file("page.html")
    let socketDirectory = URL(fileURLWithPath: "/tmp").appendingPathComponent(String(UUID().uuidString.prefix(8)))
    try FileManager.default.createDirectory(at: socketDirectory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: socketDirectory) }
    let socket = socketDirectory.appendingPathComponent("h.sock")
    let server = try ViewerSocketServer.pageViewer(
      socket: socket, status: ViewerStatus(file: page, opener: "block:caller", openedAt: 5))
    defer { server.close() }

    var slept: TimeInterval = 0
    let probed = reachablePreviews(
      ["block:html"], sleep: { slept += $0 }, probe: { _ in ViewerSocketClient.query(socket) })
    XCTAssertEqual(slept, 0, "an HTML pane answers at once")
    XCTAssertEqual(probed.first?.state?.file, page.path)

    for policy in [OpenPolicy.replace, .perFile] {
      var delivered: [String] = []
      let alone = resolveOpen(target: caller, file: a, previews: probed, policy: policy) { block, _ in
        delivered.append(block)
        return true
      }
      XCTAssertEqual(delivered, [], "\(policy)")
      XCTAssertEqual(alone, below("block:html"), "\(policy)")
    }
    let markdown = preview("block:md", showing: b, openedAt: 1)
    let mixed = resolveOpen(target: caller, file: a, previews: probed + [markdown], policy: .replace) { _, _ in true }
    XCTAssertEqual(mixed, .reused(block: "block:md", message: a.path))
  }

  func testReachablePreviewsAreProbedOnceWithoutWaiting() throws {
    let state = ViewerState(file: "/a.md", openedAt: 1, opener: nil)
    let clock = FakeClock()
    var attempts = 0
    let previews = clock.previews(["block:live", "block:old"]) {
      attempts += 1
      return $0 == "block:live" ? .answered(state) : .silent
    }
    XCTAssertEqual(
      previews, [PreviewPane(block: "block:live", state: state), PreviewPane(block: "block:old", state: nil)])
    XCTAssertEqual(attempts, 2)
    XCTAssertEqual(clock.slept, 0)
    XCTAssertEqual(clock.previews([]) { _ in .unreachable }, [])
  }

  func testTheStartupWindowIsBoundedInRealTime() {
    let started = Date()
    let previews = reachablePreviews(["block:a", "block:b"], startupWindow: 0.2) { _ in .unreachable }
    XCTAssertEqual(previews.map(\.state), [nil, nil])
    XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.2)
    XCTAssertLessThan(Date().timeIntervalSince(started), 1)
  }

  func testPreviewsLeaveRexWhenTheirViewerExits() {
    let placement = SplitPlacement.beside(caller)
    let file = URL(fileURLWithPath: "/a.md")
    for arguments in [
      splitArguments(placement: placement, file: file, termDown: "/bin/termdown"),
      tabArguments(session: "s", file: file, termDown: "/bin/termdown"),
    ] {
      XCTAssertTrue(arguments.contains("--shell=none"))
      XCTAssertFalse(arguments.contains { $0.hasPrefix("--keep-open") })
    }
  }

  func testAFailedDeliveryFallsBackWithoutThatPreview() throws {
    let a = try file("a.md")
    let b = try file("b.md")
    let previews = [preview("block:old", showing: b, openedAt: 1), preview("block:dead", showing: a, openedAt: 2)]
    var delivered: [String] = []
    let outcome = resolveOpen(target: caller, file: a, previews: previews, policy: .perFile) { block, _ in
      delivered.append(block)
      return false
    }
    XCTAssertEqual(delivered, ["block:dead"])
    XCTAssertEqual(outcome, below("block:old"))
    var attempts = 0
    let alone = resolveOpen(
      target: caller, file: a, previews: [preview("block:dead", showing: a, openedAt: 2)], policy: .replace
    ) { _, _ in
      attempts += 1
      return false
    }
    XCTAssertEqual(attempts, 1)
    XCTAssertEqual(alone, .split(.beside(caller)))
  }

  func testASuccessfulDeliveryReusesThePreview() throws {
    let a = try file("a.md")
    var messages: [String] = []
    let outcome = resolveOpen(
      target: caller, file: a, previews: [preview("block:p", showing: a, openedAt: 1)], policy: .perFile
    ) { _, message in
      messages.append(message)
      return true
    }
    XCTAssertEqual(outcome, .reused(block: "block:p", message: a.path))
    XCTAssertEqual(messages, [a.path])
  }

  func testNewAlwaysOpensAPaneEvenWhenTheFileIsShown() throws {
    let a = try file("a.md")
    let previews = [preview("block:a", showing: a, openedAt: 1)]
    XCTAssertEqual(planOpen(target: caller, file: a, previews: previews, policy: .new), below("block:a"))
  }

  func testReplacePrefersThePreviewThisPaneOpenedLast() throws {
    let a = try file("a.md")
    let b = try file("b.md")
    let previews = [
      preview("block:mine-old", showing: a, openedAt: 1),
      preview("block:mine", showing: a, openedAt: 2),
      preview("block:other", showing: a, openedAt: 3, opener: "block:elsewhere"),
    ]
    XCTAssertEqual(
      planOpen(target: caller, file: b, previews: previews, policy: .replace),
      .reused(block: "block:mine", message: b.path))
  }

  func testReplaceFallsBackToTheNewestPreviewInTheTab() throws {
    let b = try file("b.md")
    let previews = [
      preview("block:x", showing: nil, openedAt: 1, opener: "block:elsewhere"),
      preview("block:y", showing: nil, openedAt: 2, opener: nil),
    ]
    XCTAssertEqual(
      planOpen(target: caller, file: b, previews: previews, policy: .replace),
      .reused(block: "block:y", message: b.path))
    let unfocused = PaneTarget(session: "s", window: "w", block: nil)
    XCTAssertEqual(
      planOpen(target: unfocused, file: b, previews: previews, policy: .replace),
      .reused(block: "block:y", message: b.path))
  }

  func testOpenArgumentsParseFlags() {
    XCTAssertEqual(try OpenArguments.parse(["a.md"]).get(), OpenArguments(file: "a.md", choice: .configured))
    XCTAssertEqual(try OpenArguments.parse(["--new", "a.md"]).get(), OpenArguments(file: "a.md", choice: .new))
    XCTAssertEqual(try OpenArguments.parse(["a.md", "--replace"]).get(), OpenArguments(file: "a.md", choice: .replace))
    XCTAssertEqual(
      try OpenArguments.parse(["--new", "--new", "a.md"]).get(), OpenArguments(file: "a.md", choice: .new))
    XCTAssertEqual(try OpenArguments.parse(["--", "--new.md"]).get(), OpenArguments(file: "--new.md"))
  }

  func testOpenArgumentsRejectUnknownConflictingAndMissing() {
    func failure(_ arguments: [String]) -> String? {
      guard case .failure(let error) = OpenArguments.parse(arguments) else { return nil }
      return error.description
    }
    XCTAssertEqual(failure(["--newer", "a.md"]), "unknown option: --newer\n\(openUsage)")
    XCTAssertEqual(failure(["-n", "a.md"]), "unknown option: -n\n\(openUsage)")
    XCTAssertEqual(
      failure(["--new", "--replace", "a.md"]), "--new and --replace cannot be used together\n\(openUsage)")
    XCTAssertEqual(
      failure(["--replace", "a.md", "--new"]), "--new and --replace cannot be used together\n\(openUsage)")
    XCTAssertEqual(failure([]), openUsage)
    XCTAssertEqual(failure(["--new"]), openUsage)
    XCTAssertEqual(failure(["a.md", "b.md"]), openUsage)
  }

  func testFlagsOverrideTheSettingAndClicksFollowIt() {
    let click = OpenArguments(file: "/tmp/a.md")
    XCTAssertEqual(click.policy(.perFile), .perFile)
    XCTAssertEqual(click.policy(.single), .replace)
    for mode in [PreviewMode.perFile, .single] {
      XCTAssertEqual(OpenArguments(file: "a.md", choice: .new).policy(mode), .new)
      XCTAssertEqual(OpenArguments(file: "a.md", choice: .replace).policy(mode), .replace)
    }
  }

  func testSingleModeSwitchesTheTabsPreviewToTheClickedFile() throws {
    let a = try file("a.md")
    let b = try file("b.md")
    let focused = PaneTarget(session: "s", window: "w", block: "block:focused")
    let previews = [preview("block:p", showing: a, openedAt: 1, opener: "block:caller")]
    let policy = OpenArguments(file: b.path).policy(.single)
    XCTAssertEqual(
      planOpen(target: focused, file: b, previews: previews, policy: policy), .reused(block: "block:p", message: b.path)
    )
    XCTAssertEqual(
      planOpen(target: focused, file: b, previews: previews, policy: OpenArguments(file: b.path).policy(.perFile)),
      below("block:p"))
  }

  private let runJSON = Data(#"{"block_ids":["block:new"]}"#.utf8)

  func testAReusedPreviewIsTheBlockItself() {
    let block = openedPreviewBlock(
      outcome: .reused(block: "block:p", message: "/a.md"), runJSON: nil, knownPreviews: []
    ) {
      XCTFail("no block list is needed")
      return nil
    }
    XCTAssertEqual(block, "block:p")
  }

  func testASplitOrNewTabPreviewIsParsedFromTheRunOutput() {
    for outcome in [OpenOutcome.split(.beside(caller)), .newTab(session: "s")] {
      XCTAssertEqual(
        openedPreviewBlock(outcome: outcome, runJSON: runJSON, knownPreviews: []) { nil }, "block:new")
    }
  }

  func testUnparseableRunOutputFallsBackToTheOneNewPreviewBlock() {
    let list = Data(
      """
      {"blocks":[
        {"block_id":"block:old","label":"termdown"},
        {"block_id":"block:new","label":"termdown"},
        {"block_id":"block:editor","label":"termdown-editor"}]}
      """.utf8)
    XCTAssertEqual(previewBlockIDs(blockListJSON: list), ["block:old", "block:new"])
    let block = openedPreviewBlock(
      outcome: .split(.beside(caller)), runJSON: Data("not json".utf8), knownPreviews: ["block:old"]
    ) { list }
    XCTAssertEqual(block, "block:new")
    XCTAssertNil(
      openedPreviewBlock(outcome: .newTab(session: "s"), runJSON: nil, knownPreviews: []) { list })
    XCTAssertNil(openedPreviewBlock(outcome: .newTab(session: "s"), runJSON: nil, knownPreviews: []) { nil })
  }

  func testEditArgumentsParse() throws {
    XCTAssertEqual(try EditArguments.parse(["a.md"]).get(), EditArguments(file: "a.md"))
    XCTAssertEqual(
      try EditArguments.parse(["--here", "--line", "12", "a.md"]).get(),
      EditArguments(file: "a.md", here: true, line: 12))
    XCTAssertEqual(
      try EditArguments.parse(["a.md", "--line", "3"]).get(), EditArguments(file: "a.md", line: 3))
    XCTAssertEqual(try EditArguments.parse(["--", "--here"]).get(), EditArguments(file: "--here"))
  }

  func testEditArgumentsRejectBadInput() {
    for arguments in [
      [], ["--here"], ["a.md", "b.md"], ["--line", "a.md"], ["--line", "0", "a.md"], ["--line", "x", "a.md"],
      ["--bogus", "a.md"], ["a.md", "--line"],
    ] {
      XCTAssertThrowsError(try EditArguments.parse(arguments).get(), "\(arguments)")
    }
  }

  func testReviewArgumentsTakeOneFile() throws {
    XCTAssertEqual(try ReviewArguments.parse(["a.md"]).get(), ReviewArguments(file: "a.md"))
    XCTAssertEqual(try ReviewArguments.parse(["--", "--a.md"]).get(), ReviewArguments(file: "--a.md"))
    for arguments in [[], ["a.md", "b.md"], ["--new", "a.md"], ["--"]] {
      XCTAssertThrowsError(try ReviewArguments.parse(arguments).get(), "\(arguments)")
    }
    XCTAssertEqual(
      reviewUsage,
      "usage: termdown review [--check] [--speedy] [--server HOST (--block BLOCK | --session SESSION)] <file>")
  }

  func testHereSendsTheModeThatIsNotSplit() {
    let plain = EditArguments(file: "a.md")
    let here = EditArguments(file: "a.md", here: true)
    XCTAssertEqual(plain.requestMode(editMode: .split), .configured)
    XCTAssertEqual(plain.requestMode(editMode: .here), .configured)
    XCTAssertEqual(here.requestMode(editMode: .split), .alternate)
    XCTAssertEqual(here.requestMode(editMode: .here), .configured)
  }

  func testDeliveryRetriesEveryProbeIntervalUntilTheWindowEnds() {
    var clock = Date(timeIntervalSince1970: 0)
    var sleeps: [TimeInterval] = []
    var attempts = 0
    let delivered = deliverWithRetry(
      window: 0.12, now: { clock },
      sleep: {
        sleeps.append($0)
        clock = clock.addingTimeInterval($0)
      },
      attempt: {
        attempts += 1
        return false
      })
    XCTAssertFalse(delivered)
    XCTAssertEqual(sleeps.count, 3)
    XCTAssertEqual(sleeps[0], previewProbeInterval, accuracy: 0.0001)
    XCTAssertEqual(sleeps[2], 0.02, accuracy: 0.0001)
    XCTAssertEqual(attempts, 4)
  }

  func testDeliveryStopsAtTheFirstSuccess() {
    var attempts = 0
    let delivered = deliverWithRetry(
      sleep: { _ in },
      attempt: {
        attempts += 1
        return attempts == 3
      })
    XCTAssertTrue(delivered)
    XCTAssertEqual(attempts, 3)
  }

  func testRemoteTargetOptionsTakeOnlyTheirFlags() {
    var options = RemoteTargetOptions()
    XCTAssertNil(try options.take("--server", "build-host", usage: openUsage).get())
    XCTAssertEqual(try options.take("--new", "", usage: openUsage).get(), false)
    var file = "/h/a.md"
    XCTAssertEqual(
      options.resolving(file: &file, knownHosts: [], localFileExists: { _ in false }).targetError?.description
        .hasPrefix("termdown: with --server, name the pane to open beside: --block or --session"), true)
  }

  private func failure(_ arguments: [String], hosts: [String] = ["build-host"]) -> String? {
    guard case .failure(let error) = OpenArguments.parse(arguments, knownHosts: hosts, localFileExists: { _ in false })
    else { return nil }
    return error.description
  }

  private func reviewFailure(_ arguments: [String]) -> String? {
    guard
      case .failure(let error) = ReviewArguments.parse(
        arguments, knownHosts: ["build-host"], localFileExists: { _ in false })
    else { return nil }
    return error.description
  }

  func testRemoteTargetErrorsSayWhatIsMissing() {
    XCTAssertEqual(
      failure(["--block", "block:sample-1", "a.md"]),
      "termdown: --block and --session need --server or a HOST:PATH file\n\(openUsage)")
    XCTAssertEqual(
      failure(["--session", "session:sample-1", "a.md"]),
      "termdown: --block and --session need --server or a HOST:PATH file\n\(openUsage)")
    XCTAssertEqual(
      failure(["--server", "build-host", "/h/a.md"]),
      "termdown: with --server, name the pane to open beside: --block or --session\n\(openUsage)")
    XCTAssertEqual(failure(["a.md", "--block"]), "--block needs a value\n\(openUsage)")
    XCTAssertEqual(reviewFailure(["a.md", "--server"]), "--server needs a value\n\(reviewUsage)")
  }

  /// An empty value, a value that is another flag, or a flag given twice is a usage error, not a silent local open.
  func testRemoteTargetValuesMustBeReal() {
    XCTAssertEqual(
      failure(["--server", "", "--block", "block:sample-1", "a.md"]), "termdown: --server needs a value\n\(openUsage)")
    XCTAssertEqual(
      failure(["--server", "build-host", "--block", "--session", "session:sample-1", "a.md"]),
      "termdown: --block needs a value, not --session\n\(openUsage)")
    XCTAssertEqual(
      failure(["--server", "build-host", "--server", "lab", "--block", "block:sample-1", "a.md"]),
      "termdown: --server is given twice\n\(openUsage)")
    XCTAssertEqual(
      reviewFailure(["--server", "build-host", "--block", "b", "--block", "c", "a.md"]),
      "termdown: --block is given twice\n\(reviewUsage)")
  }

  func testAHostWithNoPathIsAUsageError() {
    XCTAssertEqual(
      failure(["--block", "block:sample-1", "build-host:"]),
      "termdown: name the file on build-host to open\n\(openUsage)")
    XCTAssertEqual(
      reviewFailure(["--block", "block:sample-1", "build-host:"]),
      "termdown: name the file on build-host to open\n\(reviewUsage)")
  }

  /// `--server` and a `HOST:PATH` for another host: the argument stays a path on the named server.
  func testAServerAndADifferentHostPathKeepThePath() throws {
    XCTAssertEqual(
      try OpenArguments.parse(
        ["--server", "build-host", "--block", "block:sample-1", "lab:/h/a.md"], knownHosts: ["build-host", "lab"],
        localFileExists: { _ in false }
      ).get(),
      OpenArguments(file: "lab:/h/a.md", server: "build-host", block: "block:sample-1"))
  }

  func testOpenArgumentsParseRemoteTargets() throws {
    XCTAssertEqual(
      try OpenArguments.parse(["--server", "build-host", "--block", "block:sample-1", "/h/a b.md"]).get(),
      OpenArguments(file: "/h/a b.md", choice: .configured, server: "build-host", block: "block:sample-1"))
    XCTAssertEqual(
      try OpenArguments.parse(
        ["--session", "session:sample-1", "build-host:/h/a.md"], knownHosts: ["build-host"],
        localFileExists: { _ in false }
      ).get(),
      OpenArguments(file: "/h/a.md", choice: .configured, server: "build-host", session: "session:sample-1"))
    XCTAssertEqual(
      try OpenArguments.parse(["build-host:/h/a.md"], knownHosts: ["build-host"], localFileExists: { _ in true }).get(),
      OpenArguments(file: "build-host:/h/a.md"))
    XCTAssertEqual(
      try OpenArguments.parse(["lab:/h/a.md"], knownHosts: ["build-host"], localFileExists: { _ in false }).get(),
      OpenArguments(file: "lab:/h/a.md"))
    guard case .failure(let error) = OpenArguments.parse(["--server", "build-host", "/h/a.md"]) else {
      return XCTFail()
    }
    XCTAssertTrue(
      error.description.hasPrefix("termdown: with --server, name the pane to open beside: --block or --session"))
    guard case .failure = OpenArguments.parse(["--block", "block:sample-1", "a.md"]) else { return XCTFail() }
  }
}
