# Mannered Hotkey Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Review key 5 records a new `mannered` mark instead of `shorten_hard`, and keys 3 and 5 point the agent at the writing skills when they are installed.

**Architecture:** The hotkey set is one bundled JSON string in `ReviewHotkeys.swift`. A key press only records a mark; the agent reads each type's `apply` sentence from `termdown agent-guide review`. So the change is data plus the three places that name the old key.

**Tech Stack:** Swift, SwiftPM, XCTest.

**Spec:** `docs/superpowers/specs/2026-11-30-mannered-hotkey-design.md`

## Global Constraints

- `cringe` keeps its `type`, `label`, `hint` and `color`. Only its `apply` changes.
- Key 5: `type` `mannered`, `label` `Mannered`, `hint` `AI-mannered prose: say it plainly`, `color` `#6d28d9`, short legend `Manner`.
- Every skill reference in an `apply` line is conditional ("if ... is installed") and is followed by rules that work without it.
- Skill names, verbatim: `de-cringe-writing`, `humanizer`, `elements-of-style:writing-clearly-and-concisely`.
- No em dashes in any string termdown prints.
- termdown itself runs no skill and reads no plugin directory.

## Review Focus

- A reviewer with none of the skills installed presses 3 or 5: the `apply` line alone must be enough to act on. Pinned in Task 1, Step 1.
- An old `.review.jsonl` carrying `shorten_hard`: the changes view must still title it from the stored label. Pinned in Task 1, Step 1.
- The narrow status bar: `Manner` must fit where `Halve` did. Covered by the existing tier test once its list is updated.

---

### Task 1: Replace key 5 and point keys 3 and 5 at the skills

**Files:**
- Modify: `Sources/TermDownCore/ReviewHotkeys.swift:34-39`
- Modify: `Sources/TermDownInteraction/ViewerInteraction.swift:244`
- Modify: `Sources/TermDownRender/HelpOverlay.swift:43`
- Modify: `Sources/TermDownRender/StatusBar.swift:199` (comment only)
- Modify: `Sources/TermDownCore/ReviewGuide.swift:3-4` (comment only)
- Test: `Tests/TermDownCoreTests/ReviewHotkeysTests.swift`
- Test: `Tests/TermDownCoreTests/AppliedChangesTests.swift`
- Test: `Tests/TermDownRasterTests/StatusHintsTests.swift:456`

- [ ] **Step 1: Write the failing tests**

In `ReviewHotkeysTests.swift`, change the expected type list to
`["delete", "awkward", "cringe", "shorten", "mannered", "expand", "source", "overstated", "note"]` and add:

```swift
func testKeyFiveMarksManneredProse() throws {
  let hotkey = try XCTUnwrap(ReviewHotkeys.load().first { $0.key == "5" })
  XCTAssertEqual(hotkey.type, "mannered")
  XCTAssertEqual(hotkey.label, "Mannered")
  XCTAssertEqual(hotkey.hint, "AI-mannered prose: say it plainly")
  XCTAssertEqual(hotkey.color, "#6d28d9")
}

func testSkillsAreNamedOnlyAsOptional() throws {
  let hotkeys = ReviewHotkeys.load()
  let cringe = try XCTUnwrap(hotkeys.first { $0.type == "cringe" }?.apply)
  let mannered = try XCTUnwrap(hotkeys.first { $0.type == "mannered" }?.apply)
  XCTAssertTrue(cringe.contains("`de-cringe-writing`"))
  XCTAssertTrue(mannered.contains("`humanizer`"))
  XCTAssertTrue(mannered.contains("`elements-of-style:writing-clearly-and-concisely`"))
  for apply in [cringe, mannered] {
    XCTAssertTrue(apply.contains("is installed") || apply.contains("are installed"))
    XCTAssertTrue(apply.contains("Otherwise"), "works without the skill")
    XCTAssertFalse(apply.contains("\u{2014}"))
  }
  XCTAssertTrue(mannered.contains("change only the highlighted"))
}
```

In `AppliedChangesTests.swift`, add a test beside the existing `title` tests, building the annotation the way they do:
`AppliedChanges.title` of an annotation with `type: "shorten_hard"`, `label: "Shorten a lot"` against
`ReviewHotkeys.load()` returns `"Shorten a lot"`.

In `StatusHintsTests.swift:456`, replace `"Halve"` with `"Manner"`.

- [ ] **Step 2: Run the tests to verify they fail**

Run: `swift test --filter 'ReviewHotkeysTests|AppliedChangesTests'`
Expected: `testTheBundledSetHasNineKeysInOrder`, `testKeyFiveMarksManneredProse` and `testSkillsAreNamedOnlyAsOptional` FAIL. The `shorten_hard` title test passes or fails depending on the old set; it must pass after Step 3.

- [ ] **Step 3: Change the set and its three callers**

`ReviewHotkeys.swift`, the `cringe` and key 5 rows, exact copy:

```
{"key": "3", "type": "cringe", "label": "Cringe", "hint": "AI tells: em dashes, emojis, hype", "color": "#eab308",
 "apply": "Strip the AI tells. If the `de-cringe-writing` skill is installed, run it on the passage. Otherwise remove them yourself: em dashes, emojis, hype, filler, staccato fragments. Either way, make it sound like the user, not a model."},
```

```
{"key": "5", "type": "mannered", "label": "Mannered", "hint": "AI-mannered prose: say it plainly", "color": "#6d28d9",
 "apply": "Not an outright AI tell, but the passage reads model-written: metaphor where a plain statement belongs, staged openers, not-X-but-Y contrasts, forced triads, one-line closers. If the `humanizer` and `elements-of-style:writing-clearly-and-concisely` skills are installed, run both on the passage. Otherwise rewrite it by those rules yourself: say the thing plainly, in the active voice, with concrete words. Read the whole paragraph for voice, but change only the highlighted `text`. Keep the meaning and roughly the length; this key does not ask for a cut."},
```

`ViewerInteraction.swift` `legendShort`: drop `"shorten_hard": "Halve"`, add `"mannered": "Manner"`.

`HelpOverlay.swift:43`: the list reads `(delete, awkward, cringe, shorten, mannered, detail, source, overstated)`.

`StatusBar.swift:199` comment: the labels no longer collide, so give the rule without the old example
(`a label whose short form an earlier one already took gets a +`).

`ReviewGuide.swift:3-4` comment: `so a review works without any skill or plugin from anywhere else; an apply line may name one as optional`.

- [ ] **Step 4: Run the whole suite**

Run: `swift test`
Expected: PASS. If a snapshot or fixture test names `Shorten a lot` or `Halve`, update it to the new copy and say so.

- [ ] **Step 5: Check the printed guide**

Run: `swift run termdown agent-guide review | grep -n 'cringe\|mannered\|shorten'`
Expected: one line each for `cringe` (key 3), `shorten` (key 4) and `mannered` (key 5); no `shorten_hard`.

- [ ] **Step 6: Commit**

```bash
git add Sources Tests docs/superpowers
git commit -m "Review key 5 marks mannered prose; keys 3 and 5 name the writing skills as optional"
```
