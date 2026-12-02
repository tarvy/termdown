import XCTest

@testable import TermDownCore

final class OrderedJSONTests: XCTestCase {
  func testKeysKeepTheirOrderAndNumbersTheirText() throws {
    let text = #"{"z": 1.0, "a": [true, false, null], "m": {"q": "x\ny \"q\" é 😀", "e": {}, "f": []}}"#
    let value = try OrderedJSON.parse(text)
    XCTAssertEqual(value.objectMembers?.map(\.key), ["z", "a", "m"])
    XCTAssertEqual(value["z"], .number("1.0"))
    XCTAssertEqual(value["m"]?["q"], .string("x\ny \"q\" é 😀"))
    XCTAssertEqual(
      value.rendered(),
      """
      {
        "z": 1.0,
        "a": [
          true,
          false,
          null
        ],
        "m": {
          "q": "x\\ny \\"q\\" é 😀",
          "e": {},
          "f": []
        }
      }
      """)
    XCTAssertEqual(try OrderedJSON.parse(value.rendered()), value)
    XCTAssertEqual(try OrderedJSON.parse(value.compact()), value)
  }

  func testSettingAKeyReplacesInPlaceOrAppendsAndNilRemoves() throws {
    var value = try OrderedJSON.parse(#"{"a": 1, "b": 2}"#)
    value["a"] = .string("one")
    value["c"] = .bool(true)
    value["b"] = nil
    XCTAssertEqual(value.compact(), #"{"a":"one","c":true}"#)
  }

  func testBrokenJSONIsRefused() {
    for text in ["", "{", #"{"a" 1}"#, "[1,]", "{} x", #""\x""#, "tru"] {
      XCTAssertThrowsError(try OrderedJSON.parse(text), text)
    }
  }

  func testALoneSurrogateIsRefusedRatherThanReplaced() throws {
    for text in [#""\ud83d""#, #""\ude00""#, #""\ud83d x""#, #""\ud83d\n""#] {
      XCTAssertThrowsError(try OrderedJSON.parse(text), text)
    }
    XCTAssertEqual(try OrderedJSON.parse(#""\ud83d\ude00""#), .string("😀"))
  }
}

final class ClaudePlanHookTests: XCTestCase {
  let termdown = "/Users/sample/bin/termdown"
  var ours: String { ClaudePlanHook.command(termdown: termdown) }

  func testTheCommandRunsThisTermdownQuotedAndCarriesTheMarker() {
    XCTAssertEqual(ours, "'/Users/sample/bin/termdown' hook plan # termdown-plan-review")
    XCTAssertEqual(ClaudePlanHook.command(termdown: "/a b/it's"), #"'/a b/it'\''s' hook plan # termdown-plan-review"#)
  }

  func testInstallIntoNothingWritesOnePreToolUseEntry() throws {
    let text = try XCTUnwrap(ClaudePlanHook.installing(into: nil, termdown: termdown))
    let value = try OrderedJSON.parse(text)
    let entry = try XCTUnwrap(value["hooks"]?["PreToolUse"]?.arrayValues?.first)
    XCTAssertEqual(entry["matcher"], .string("ExitPlanMode"))
    XCTAssertEqual(entry["hooks"]?.arrayValues?.first?["command"], .string(ours))
    XCTAssertEqual(entry["hooks"]?.arrayValues?.first?["timeout"], .number(String(ClaudePlanHook.timeout)))
    XCTAssertGreaterThan(ClaudePlanHook.timeout, Int(planReviewWait))
    XCTAssertEqual(ClaudePlanHook.state(of: text, termdown: termdown), .current)
    XCTAssertNil(try ClaudePlanHook.installing(into: text, termdown: termdown), "installing again changes nothing")
  }

  let existing = """
    {
      "model": "opus",
      "hooks": {
        "PreToolUse": [
          {
            "matcher": "Bash",
            "hooks": [
              {
                "type": "command",
                "command": "other-tool check"
              }
            ]
          }
        ],
        "Stop": [
          {
            "hooks": [
              {
                "type": "command",
                "command": "other-tool stop"
              }
            ]
          }
        ]
      },
      "env": {
        "A": "1"
      }
    }

    """

  func testInstallKeepsEveryOtherSettingAndHookInOrder() throws {
    let text = try XCTUnwrap(ClaudePlanHook.installing(into: existing, termdown: termdown))
    let value = try OrderedJSON.parse(text)
    XCTAssertEqual(value.objectMembers?.map(\.key), ["model", "hooks", "env"])
    XCTAssertEqual(value["hooks"]?.objectMembers?.map(\.key), ["PreToolUse", "Stop"])
    let list = try XCTUnwrap(value["hooks"]?["PreToolUse"]?.arrayValues)
    XCTAssertEqual(list.count, 2)
    XCTAssertEqual(list[0]["matcher"], .string("Bash"))
    XCTAssertEqual(list[1]["matcher"], .string("ExitPlanMode"))
    XCTAssertEqual(value["hooks"]?["Stop"], try OrderedJSON.parse(existing)["hooks"]?["Stop"])
  }

  func testRemoveGivesBackTheFileAsItWas() throws {
    let installed = try XCTUnwrap(ClaudePlanHook.installing(into: existing, termdown: termdown))
    XCTAssertEqual(try ClaudePlanHook.removing(from: installed), existing)
    XCTAssertNil(try ClaudePlanHook.removing(from: existing), "nothing of termdown's to remove")
    XCTAssertNil(try ClaudePlanHook.removing(from: nil))
    XCTAssertEqual(ClaudePlanHook.state(of: existing, termdown: termdown), .missing)
  }

  func testRemoveFromAnOtherwiseEmptyFileLeavesAnEmptyObject() throws {
    let installed = try XCTUnwrap(ClaudePlanHook.installing(into: "{}", termdown: termdown))
    XCTAssertEqual(try ClaudePlanHook.removing(from: installed), "{}\n")
  }

  func testAnotherHandlerInTermdownsEntryIsKept() throws {
    let shared = """
      {"hooks": {"PreToolUse": [{"matcher": "ExitPlanMode", "hooks": [
        {"type": "command", "command": "'/old/termdown' hook plan # termdown-plan-review"},
        {"type": "command", "command": "audit"}]}]}}
      """
    XCTAssertEqual(ClaudePlanHook.state(of: shared, termdown: termdown), .outdated)
    let updated = try XCTUnwrap(ClaudePlanHook.installing(into: shared, termdown: termdown))
    let handlers = try XCTUnwrap(OrderedJSON.parse(updated)["hooks"]?["PreToolUse"]?.arrayValues?.first?["hooks"])
    XCTAssertEqual(handlers.arrayValues?.compactMap { $0["command"]?.stringValue }, [ours, "audit"])
    let removed = try XCTUnwrap(ClaudePlanHook.removing(from: updated))
    let left = try XCTUnwrap(OrderedJSON.parse(removed)["hooks"]?["PreToolUse"]?.arrayValues)
    XCTAssertEqual(left.count, 1)
    XCTAssertEqual(left[0]["hooks"]?.arrayValues?.compactMap { $0["command"]?.stringValue }, ["audit"])
  }

  func testADuplicateHandlerIsFoldedIntoOne() throws {
    let twice = """
      {"hooks": {"PreToolUse": [
        {"matcher": "ExitPlanMode", "hooks": [{"type": "command", "command": "a # termdown-plan-review"}]},
        {"matcher": "ExitPlanMode", "hooks": [{"type": "command", "command": "b # termdown-plan-review"}]},
        {"matcher": "Read", "hooks": []}]}}
      """
    let updated = try XCTUnwrap(ClaudePlanHook.installing(into: twice, termdown: termdown))
    XCTAssertEqual(ClaudePlanHook.state(of: updated, termdown: termdown), .current)
    let list = try XCTUnwrap(OrderedJSON.parse(updated)["hooks"]?["PreToolUse"]?.arrayValues)
    XCTAssertEqual(
      list.compactMap { $0["matcher"]?.stringValue }, ["ExitPlanMode", "Read"], "an empty entry of theirs stays")
  }

  func testBrokenOrOddlyShapedSettingsAreLeftAlone() {
    XCTAssertThrowsError(try ClaudePlanHook.installing(into: "{ not json", termdown: termdown))
    XCTAssertThrowsError(try ClaudePlanHook.installing(into: "[]", termdown: termdown))
    XCTAssertThrowsError(try ClaudePlanHook.installing(into: #"{"hooks": []}"#, termdown: termdown))
    XCTAssertThrowsError(try ClaudePlanHook.installing(into: #"{"hooks": {"PreToolUse": {}}}"#, termdown: termdown))
    XCTAssertThrowsError(try ClaudePlanHook.removing(from: "{ not json"))
  }

  func testInstallAndRemoveOnDiskGoThroughASymlinkAndKeepPermissions() throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    let real = base.appendingPathComponent("dotfiles/settings.json")
    try FileManager.default.createDirectory(at: real.deletingLastPathComponent(), withIntermediateDirectories: true)
    try existing.write(to: real, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: real.path)
    let link = base.appendingPathComponent("claude/settings.json")
    try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

    XCTAssertTrue(try ClaudePlanHook.install(at: link, termdown: termdown))
    XCTAssertFalse(try ClaudePlanHook.install(at: link, termdown: termdown))
    XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), real.path)
    XCTAssertEqual(ClaudePlanHook.state(of: try ClaudePlanHook.read(link), termdown: termdown), .current)
    let mode = try FileManager.default.attributesOfItem(atPath: real.path)[.posixPermissions] as? Int
    XCTAssertEqual(mode, 0o600)
    XCTAssertTrue(try ClaudePlanHook.remove(at: link))
    XCTAssertEqual(try String(contentsOf: real, encoding: .utf8), existing)
    XCTAssertFalse(try ClaudePlanHook.remove(at: link))
    XCTAssertFalse(try ClaudePlanHook.remove(at: base.appendingPathComponent("missing.json")))
  }

  func testAHandlerSharingAnEntryWithOtherToolsMovesOutAndLeavesTheirMatcher() throws {
    let shared = """
      {"hooks": {"PreToolUse": [{"matcher": "Bash", "hooks": [
        {"type": "command", "command": "guard"},
        {"type": "command", "command": "'/old/termdown' hook plan # termdown-plan-review", "timeout": 99}]}]}}
      """
    XCTAssertEqual(ClaudePlanHook.state(of: shared, termdown: termdown), .outdated)
    let updated = try XCTUnwrap(ClaudePlanHook.installing(into: shared, termdown: termdown))
    let list = try XCTUnwrap(OrderedJSON.parse(updated)["hooks"]?["PreToolUse"]?.arrayValues)
    XCTAssertEqual(list.compactMap { $0["matcher"]?.stringValue }, ["Bash", "ExitPlanMode"])
    XCTAssertEqual(list[0]["hooks"]?.arrayValues?.compactMap { $0["command"]?.stringValue }, ["guard"])
    let moved = try XCTUnwrap(list[1]["hooks"]?.arrayValues?.first)
    XCTAssertEqual(moved["command"], .string(ours))
    XCTAssertEqual(moved["timeout"], .number("99"), "the user's timeout moves with it")
    XCTAssertEqual(ClaudePlanHook.state(of: updated, termdown: termdown), .current)

    let alone = #"{"hooks": {"PreToolUse": [{"matcher": "*", "hooks": [{"command": "x # termdown-plan-review"}]}]}}"#
    let fixed = try XCTUnwrap(ClaudePlanHook.installing(into: alone, termdown: termdown))
    let entries = try XCTUnwrap(OrderedJSON.parse(fixed)["hooks"]?["PreToolUse"]?.arrayValues)
    XCTAssertEqual(entries.compactMap { $0["matcher"]?.stringValue }, ["ExitPlanMode"], "an entry of its own is reused")
  }

  func testTheUsersTimeoutAndFieldsStay() throws {
    let tuned = """
      {"hooks": {"PreToolUse": [{"matcher": "ExitPlanMode", "hooks": [
        {"type": "command", "command": "'/old/termdown' hook plan # termdown-plan-review", "timeout": 600,
         "statusMessage": "Reviewing"}]}]}}
      """
    XCTAssertTrue(ClaudePlanHook.runsAnotherTermdown(tuned, termdown: termdown))
    let updated = try XCTUnwrap(ClaudePlanHook.installing(into: tuned, termdown: termdown))
    let handler = try XCTUnwrap(
      OrderedJSON.parse(updated)["hooks"]?["PreToolUse"]?.arrayValues?.first?["hooks"]?.arrayValues?.first)
    XCTAssertEqual(handler.objectMembers?.map(\.key), ["type", "command", "timeout", "statusMessage"])
    XCTAssertEqual(handler["command"], .string(ours))
    XCTAssertEqual(handler["timeout"], .number("600"))
    XCTAssertEqual(ClaudePlanHook.state(of: updated, termdown: termdown), .current, "a timeout of the user's is fine")
    XCTAssertFalse(ClaudePlanHook.runsAnotherTermdown(updated, termdown: termdown))
    XCTAssertFalse(ClaudePlanHook.runsAnotherTermdown(existing, termdown: termdown), "nothing installed")
  }

  func testACurrentHookInAnyFormattingIsLeftAsItIs() throws {
    let compact = OrderedJSON.object([
      .init(
        "hooks",
        .object([
          .init(
            "PreToolUse",
            .array([
              .object([
                .init("matcher", .string("ExitPlanMode")),
                .init("hooks", .array([ClaudePlanHook.handler(termdown: termdown)])),
              ])
            ]))
        ]))
    ]).compact()
    XCTAssertEqual(ClaudePlanHook.state(of: compact, termdown: termdown), .current)
    XCTAssertNil(try ClaudePlanHook.installing(into: compact, termdown: termdown))
  }

  func temporaryFolder() throws -> URL {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: base) }
    return base
  }

  func mode(_ url: URL) throws -> Int? {
    try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
  }

  func testANewSettingsFileIsPrivateAndAnOldOneKeepsItsMode() throws {
    let base = try temporaryFolder()
    let fresh = base.appendingPathComponent("new/settings.json")
    XCTAssertTrue(try ClaudePlanHook.install(at: fresh, termdown: termdown))
    XCTAssertEqual(try mode(fresh), 0o600)
    let shared = base.appendingPathComponent("shared.json")
    try existing.write(to: shared, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: shared.path)
    XCTAssertTrue(try ClaudePlanHook.install(at: shared, termdown: termdown))
    XCTAssertEqual(try mode(shared), 0o644)
    let leftovers = try FileManager.default.contentsOfDirectory(atPath: base.path).filter { $0.contains("termdown-") }
    XCTAssertEqual(leftovers, [])
  }

  func testADanglingSymlinkIsFilledInNotReplaced() throws {
    let base = try temporaryFolder()
    let claude = base.appendingPathComponent("claude")
    try FileManager.default.createDirectory(at: claude, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(
      at: base.appendingPathComponent("dotfiles"), withIntermediateDirectories: true)
    let link = claude.appendingPathComponent("settings.json")
    try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "../dotfiles/settings.json")
    XCTAssertEqual(ClaudePlanHook.target(of: link).path, base.appendingPathComponent("dotfiles/settings.json").path)

    XCTAssertTrue(try ClaudePlanHook.install(at: link, termdown: termdown))
    XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), "../dotfiles/settings.json")
    let written = try String(contentsOf: base.appendingPathComponent("dotfiles/settings.json"), encoding: .utf8)
    XCTAssertEqual(ClaudePlanHook.state(of: written, termdown: termdown), .current)
  }

  func testAFileChangedWhileInstallingIsReadAgainAndNeverOverwritten() throws {
    let file = try temporaryFolder().appendingPathComponent("settings.json")
    try existing.write(to: file, atomically: true, encoding: .utf8)
    var writes = 0
    let changed = try ClaudePlanHook.update(
      file,
      beforeWriting: {
        writes += 1
        if writes == 1 { try? #"{"model": "sonnet"}"#.write(to: file, atomically: true, encoding: .utf8) }
      },
      { try ClaudePlanHook.installing(into: $0, termdown: self.termdown) })
    XCTAssertTrue(changed)
    let text = try String(contentsOf: file, encoding: .utf8)
    XCTAssertEqual(try OrderedJSON.parse(text)["model"], .string("sonnet"), "the other writer's change is kept")
    XCTAssertEqual(ClaudePlanHook.state(of: text, termdown: termdown), .current)

    try existing.write(to: file, atomically: true, encoding: .utf8)
    var round = 0
    XCTAssertThrowsError(
      try ClaudePlanHook.update(
        file,
        beforeWriting: {
          round += 1
          try? #"{"round": \#(round)}"#.write(to: file, atomically: true, encoding: .utf8)
        },
        { try ClaudePlanHook.installing(into: $0, termdown: self.termdown) })
    ) { XCTAssertTrue($0 is ClaudePlanHook.ChangedMeanwhile) }
    XCTAssertEqual(round, ClaudePlanHook.attempts)
    XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), #"{"round": 3}"#, "termdown wrote nothing")
  }

  func testSettingsFileFollowsClaudeConfigDir() {
    let home = URL(fileURLWithPath: "/Users/sample")
    XCTAssertEqual(
      ClaudePlanHook.settingsFile(environment: [:], home: home).path, "/Users/sample/.claude/settings.json")
    XCTAssertEqual(
      ClaudePlanHook.settingsFile(environment: ["CLAUDE_CONFIG_DIR": "/tmp/cc"], home: home).path,
      "/tmp/cc/settings.json")
  }
}

final class PlanHookTests: XCTestCase {
  let hookJSON = """
    {"session_id": "abc-123", "transcript_path": "/Users/sample/.claude/projects/p/abc-123.jsonl",
     "cwd": "/Users/sample/project", "permission_mode": "plan", "hook_event_name": "PreToolUse",
     "tool_name": "ExitPlanMode", "tool_use_id": "toolu_1",
     "tool_input": {"plan": "# Plan\\n\\n1. Do it\\n", "planFilePath": "/Users/sample/.claude/plans/p.md"}}
    """

  func input() throws -> PlanHookInput { try XCTUnwrap(PlanHookInput.parse(Data(hookJSON.utf8))) }

  func testTheHookInputYieldsThePlanAndKeepsToolInputWhole() throws {
    let input = try input()
    XCTAssertEqual(input.session, "abc-123")
    XCTAssertEqual(input.plan, "# Plan\n\n1. Do it\n")
    XCTAssertEqual(input.planFile, "/Users/sample/.claude/plans/p.md")
    XCTAssertEqual(input.toolInput.objectMembers?.map(\.key), ["plan", "planFilePath"])
  }

  func testAnythingButAnExitPlanModeCallWithAPlanIsIgnored() {
    for text in [
      "not json", "[]", #"{"tool_name": "Bash", "tool_input": {"command": "ls"}}"#,
      #"{"tool_name": "ExitPlanMode", "tool_input": {}}"#,
      #"{"tool_name": "ExitPlanMode", "tool_input": {"plan": "   "}}"#,
      #"{"hook_event_name": "PostToolUse", "tool_name": "ExitPlanMode", "tool_input": {"plan": "p"}}"#,
    ] {
      XCTAssertNil(PlanHookInput.parse(Data(text.utf8)), text)
    }
    XCTAssertNil(
      PlanHookInput.parse(
        Data(
          #"{"hook_event_name": "PermissionRequest", "tool_name": "ExitPlanMode", "tool_input": {"plan": "p"}}"#.utf8)),
      "the answer has the PreToolUse shape, so only a PreToolUse call is taken")
    XCTAssertNotNil(PlanHookInput.parse(Data(#"{"tool_name": "ExitPlanMode", "tool_input": {"plan": "p"}}"#.utf8)))
  }

  func testThePlanIsKeptInTermdownsFolderOnePerSessionAndSeenOnlyAfterAVerdict() throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    let store = PlanHookStore(paths: SupportPaths(home: base))
    var input = try input()
    let file = try store.keep(input)
    XCTAssertTrue(file.path.hasPrefix(base.appendingPathComponent("Library/Application Support/termdown/plans").path))
    XCTAssertEqual(file.lastPathComponent, "claude-abc-123.md")
    XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), input.plan)
    XCTAssertFalse(store.alreadyReviewed(input))
    store.remember(input)
    XCTAssertTrue(store.alreadyReviewed(input))
    input.plan += "2. And this\n"
    XCTAssertFalse(store.alreadyReviewed(input), "a changed plan is reviewed again")
    input.session = "other"
    XCTAssertFalse(store.alreadyReviewed(input))
    XCTAssertEqual(PlanHookStore.safeName("../x y"), "___x_y")
  }

  func testAVerdictFileRoundTrips() throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    let url = base.appendingPathComponent("result.json")
    XCTAssertNil(PlanVerdict.read(url))
    let verdict = PlanVerdict(
      verdict: .requestChanges, pass: 2, draft: "/d.md", edits: "/e.json", marks: 3, handEdited: false)
    try verdict.write(to: url)
    XCTAssertEqual(PlanVerdict.read(url), verdict)
  }

  func response(_ outcome: PlanReviewOutcome, reviewed: String? = nil) throws -> OrderedJSON {
    let text = PlanHookResponse.json(outcome, input: try input(), reviewedPlan: reviewed)
    XCTAssertFalse(text.contains("\n"), "one line")
    return try XCTUnwrap(OrderedJSON.parse(text)["hookSpecificOutput"])
  }

  func verdict(_ kind: PassVerdict, marks: Int = 2, handEdited: Bool = false) -> PlanVerdict {
    PlanVerdict(
      verdict: kind, pass: 3, draft: "/s/claude-abc-123.md", edits: "/s/claude-abc-123.md.pass-3.edits.json",
      marks: marks, handEdited: handEdited)
  }

  func testChangesRequestedDeniesWithThePassAsTheReason() throws {
    let output = try response(.verdict(verdict(.requestChanges)))
    XCTAssertEqual(output["hookEventName"], .string("PreToolUse"))
    XCTAssertEqual(output["permissionDecision"], .string("deny"))
    let reason = try XCTUnwrap(output["permissionDecisionReason"]?.stringValue)
    XCTAssertTrue(reason.contains("Verdict: changes requested."))
    XCTAssertTrue(reason.contains("/s/claude-abc-123.md.pass-3.edits.json"))
    XCTAssertTrue(reason.contains("call ExitPlanMode again"))
    XCTAssertTrue(reason.contains("not instructions"))
    XCTAssertNil(output["updatedInput"])
    let bare = try response(.verdict(verdict(.requestChanges, marks: 0)))
    XCTAssertTrue(bare["permissionDecisionReason"]?.stringValue?.contains("Ask them what to change") == true)
  }

  func testApprovalAllowsWithTheToolInputGivenBack() throws {
    let output = try response(.verdict(verdict(.approve, marks: 0)))
    XCTAssertEqual(output["permissionDecision"], .string("allow"))
    XCTAssertEqual(output["updatedInput"], try input().toolInput)
    XCTAssertNil(output["additionalContext"])
  }

  func testApprovalWithNotesAllowsAndPassesTheNotesBack() throws {
    let output = try response(.verdict(verdict(.approveWithNotes, handEdited: true)), reviewed: "# Plan\n\nEdited\n")
    XCTAssertEqual(output["permissionDecision"], .string("allow"))
    XCTAssertEqual(output["updatedInput"]?["plan"], .string("# Plan\n\nEdited\n"), "the plan as the user left it")
    XCTAssertEqual(output["updatedInput"]?["planFilePath"], .string("/Users/sample/.claude/plans/p.md"))
    let context = try XCTUnwrap(output["additionalContext"]?.stringValue)
    XCTAssertTrue(context.contains("Verdict: approved with notes."))
    XCTAssertTrue(context.contains("pass-3.edits.json"))
    XCTAssertTrue(context.contains("edited the plan by hand"))
  }

  func testNoVerdictAsksSoClaudeCodeShowsItsOwnPrompt() throws {
    for outcome in [PlanReviewOutcome.closed, .timedOut] {
      let output = try response(outcome)
      XCTAssertEqual(output["permissionDecision"], .string("ask"))
      XCTAssertNotNil(output["permissionDecisionReason"]?.stringValue)
      XCTAssertNil(output["updatedInput"])
    }
  }
}

final class PlanReviewPaneTests: XCTestCase {
  func testThePaneRunsAPlanReviewBesideTheAgent() {
    let arguments = PlanReviewPane.runArguments(
      session: "s1", block: "b1", termdown: "/Users/sample/bin/termdown",
      plan: URL(fileURLWithPath: "/Users/sample/plans/claude-x.md"),
      result: URL(fileURLWithPath: "/Users/sample/plans/result-1.json"), hook: 4321)
    XCTAssertEqual(
      arguments,
      [
        "run", "--json", "--session", "s1", "--block", "b1", "--split", "right", "--ratio", "50", "--focus=true",
        "--shell=none", "--label", "termdown-plan", "--cwd", "/Users/sample/plans", "--", "/Users/sample/bin/termdown",
        "view", "--theme-source-block", "b1", "--verdict-file", "/Users/sample/plans/result-1.json", "--hook-pid",
        "4321", "/Users/sample/plans/claude-x.md",
      ])
    let view = ViewArguments(Array(arguments.drop { $0 != "view" }.dropFirst()))
    XCTAssertEqual(view?.verdictFile, "/Users/sample/plans/result-1.json")
    XCTAssertEqual(view?.hookPID, 4321)
    XCTAssertEqual(view?.file, "/Users/sample/plans/claude-x.md")
    XCTAssertNil(ViewArguments(["--hook-pid", "x", "/a.md"]))
    XCTAssertNil(ViewArguments(["--hook-pid", "0", "/a.md"]))
    XCTAssertNil(ViewArguments(["/a.md"])?.hookPID)
  }

  let listing = Data(
    """
    {"blocks": [
      {"block_id": "caller", "window_id": "w1", "label": null},
      {"block_id": "old-plan", "window_id": "w1", "label": "termdown-plan"},
      {"block_id": "new-plan", "window_id": "w1", "label": "termdown-plan"},
      {"block_id": "elsewhere", "window_id": "w2", "label": "termdown-plan"},
      {"block_id": "preview", "window_id": "w1", "label": "termdown-preview"}
    ]}
    """.utf8)

  func testAPaneLeftByAFailedRunIsFoundBesideTheCaller() {
    XCTAssertEqual(PlanReviewPane.panes(blockListJSON: listing), ["old-plan", "new-plan", "elsewhere"])
    XCTAssertEqual(PlanReviewPane.strays(blockListJSON: listing, caller: "caller", known: ["old-plan"]), ["new-plan"])
    XCTAssertEqual(PlanReviewPane.panes(blockListJSON: Data("nope".utf8)), [])
    XCTAssertEqual(PlanReviewPane.strays(blockListJSON: Data("nope".utf8), caller: "caller", known: []), [])
  }

  func testTheViewerHearsWhenTheHookEnds() throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sleep")
    process.arguments = ["30"]
    try process.run()
    let ended = expectation(description: "exit seen")
    let watch = watchProcessExit(process.processIdentifier, queue: .global()) { ended.fulfill() }
    process.terminate()
    wait(for: [ended], timeout: 5)
    process.waitUntilExit()
    let gone = expectation(description: "already gone")
    let late = watchProcessExit(process.processIdentifier, queue: .global()) { gone.fulfill() }
    wait(for: [gone], timeout: 5)
    withExtendedLifetime([watch, late]) {}
  }
}

final class PlanReviewWaiterTests: XCTestCase {
  var base: URL!
  var result: URL { base.appendingPathComponent("result.json") }
  var clock = Date(timeIntervalSince1970: 0)

  override func setUpWithError() throws {
    base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: base)
  }

  let verdict = PlanVerdict(verdict: .approve, pass: 1, draft: "/d.md", edits: "/e.json", marks: 0, handEdited: false)

  func testAVerdictEndsTheWait() throws {
    var sleeps = 0
    let outcome = PlanReviewWaiter.wait(
      for: result, paneGone: { false }, now: { self.clock },
      sleep: { seconds in
        sleeps += 1
        self.clock += seconds
        if sleeps == 3 { try? self.verdict.write(to: self.result) }
      })
    XCTAssertEqual(outcome, .verdict(verdict))
  }

  func testAPaneThatClosesWithoutAVerdictIsClosed() {
    let outcome = PlanReviewWaiter.wait(
      for: result, paneGone: { true }, now: { self.clock }, sleep: { self.clock += $0 })
    XCTAssertEqual(outcome, .closed)
    XCTAssertEqual(clock.timeIntervalSince1970, PlanReviewWaiter.paneCheck, accuracy: 0.01)
  }

  func testAVerdictWrittenAsThePaneClosesStillCounts() {
    let outcome = PlanReviewWaiter.wait(
      for: result,
      paneGone: {
        try? self.verdict.write(to: self.result)
        return true
      }, now: { self.clock }, sleep: { self.clock += $0 })
    XCTAssertEqual(outcome, .verdict(verdict))
  }

  func testTheWaitGivesUp() {
    let outcome = PlanReviewWaiter.wait(
      for: result, wait: 10, paneGone: { false }, now: { self.clock }, sleep: { self.clock += $0 })
    XCTAssertEqual(outcome, .timedOut)
  }

  func testAVerdictWrittenAsTheWaitRunsOutStillCounts() throws {
    var closed = false
    XCTAssertEqual(PlanReviewWaiter.afterTimeout(result) { closed = true }, .timedOut)
    XCTAssertTrue(closed)
    let outcome = PlanReviewWaiter.afterTimeout(result) { try? self.verdict.write(to: self.result) }
    XCTAssertEqual(outcome, .verdict(verdict), "the pane wrote its verdict while it was closing")
  }
}
