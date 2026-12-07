# Outliner Keys Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** In edit mode, Tab and Shift-Tab indent and outdent the list item under the caret, and Option-Up and Option-Down move a list item or a block past its neighbour, each as one undo step that leaves valid Markdown.

**Architecture:** Each key is worked out as one `OutlineEdit`: a single replacement of source bytes plus a map of where the old bytes went. `EditSession` computes it from the parsed `Document` and applies it through its existing `replace`, so undo, re-parse, autosave and layout are reused. The byte map carries the caret, the selection and the review marks through the edit.

**Tech Stack:** Swift 6, SwiftPM, XCTest, Rex CLI (one live key check).

**Spec:** `docs/superpowers/specs/2026-12-07-outliner-keys-design.md` (read its "Settled after the builder check" section first; this plan follows it).

## Global Constraints

- Public repository: no employer, client or real-machine names or paths in code, fixtures, docs or commit messages. Neutral names only (`/Users/sample`, `my-example-vault`). Before every commit run `git grep -n -i -I -E '/Users/[a-z]+' -- . ':!docs/superpowers'` and read each hit; none may be a real machine path.
- Work on branch `outliner-keys`, cut from `specs/outliner-keys-and-review-stays-on` (or from `main` once that branch is merged). Commit with the configured identity. Never force-push, touch `main` or delete branches. End every commit message with the `Co-Authored-By` line your session's instructions give.
- `.swift-format`: 2-space indent, 120 columns. Match the surrounding code's style and comment voice.
- Viewing mode is not changed: there Tab and Shift-Tab still move focus.
- A key that does nothing does nothing quietly: no message, no typed character, no undo step, no save.
- Lines the key did not need to change are byte-for-byte unchanged, line endings included (`\n` or `\r\n` as each line had it).
- Indentation is added and removed as spaces. A tab already in a line's indentation is never rewritten on a line the key did not have to change; when indentation must be removed from a line that starts with a tab, the tab counts as reaching the next multiple of 4 columns and is replaced by the spaces still needed.
- Columns are counted after the line's block quote markers (`LinePrefix.quotes`). Quote markers never move.
- No collapse, zoom, mouse dragging, or moving an item out of its list with the move keys.
- `EditingLatencyTests` and `TypingBenchmarkTests` keep passing without changed thresholds.
- No new em dashes in any string termdown prints.

### Words used in every task

- **Unit:** what a key acts on. With the caret in a list item: that item, from the start of its marker line to the end of its last non-blank line, nested items included. Otherwise: the outermost block of `document.blocks` that contains the caret (a whole block quote, code block, table, paragraph or heading).
- **Marker column:** the column of the item's bullet or first digit. **Content column:** marker column plus the marker's width (`- ` is 2, `1. ` is 3, `10. ` is 4). A task box does not count.
- **Lazy numbering:** an ordered list of two or more items that all carry the same number, judged on the list as it was before the edit. A one-item list is not lazy.

### The three rules every structural edit follows

1. **Shifting an item.** The item's marker line gets its new marker column and, when it joins an existing list, that list's marker. Every other non-blank line of the unit shifts by `new content column - old content column`. Blank lines inside the unit are not touched.
2. **Joining a list.** An item that lands in a list that already has items takes that list's marker column and its marker: its bullet character, or its delimiter and the next number. An item that starts a new nested list keeps its own kind; a numbered one starts at 1.
3. **Renumbering.** After the edit, each ordered list that gained, lost or reordered an item is renumbered from its first item's number, each item keeping its delimiter. A lazily numbered list is left alone. When a number changes width, that item's other lines shift by the difference (rule 1).

## Review Focus

- Hard tabs in existing indentation: `"- a\n\t- b|\n"` outdents to `"- a\n- b|\n"`, and indenting an item never rewrites a tab on its sibling's lines. Pinned in Task 2.
- A file with no final newline: `"- a\n- b|"` indents to `"- a\n  - b|"` and moves up to `"- b|\n- a"`. Pinned in Tasks 1 and 3.
- Multi-byte text keeps the caret on the same character: `"- a\n- é|x\n"` indents to `"- a\n  - é|x\n"`. Pinned in Task 1.
- A paragraph moved to sit directly above a `---` line must not become a heading: `"Intro\n\n---\nPara|\n"`. Pinned in Task 3.
- Typing right after a structural edit starts its own undo step, and undo then redo of the structural edit restores text, caret and selection exactly. Pinned in Task 1.

---

### Task 1: `OutlineEdit`, and Tab / Shift-Tab on plain bullets

**Files:**
- Create: `Sources/TermDownInteraction/OutlineEdit.swift`
- Modify: `Sources/TermDownInteraction/EditSession.swift` (make `replace` reachable from the new file by dropping its `private`; nothing else)
- Test: Create `Tests/TermDownInteractionTests/OutlineEditTests.swift`

**Interfaces:**
- Produces:

```swift
public enum OutlineCommand: Sendable { case indent, outdent, moveUp, moveDown }

/// One structural edit: a single replacement, and where the old bytes went.
public struct OutlineEdit: Equatable, Sendable {
  public struct Run: Equatable, Sendable {
    public var old: Range<Int>   // bytes of the old source that survive unchanged
    public var new: Int          // where that run starts in the new source
  }
  public var range: Range<Int>        // old bytes replaced
  public var replacement: [UInt8]
  public var runs: [Run]              // ascending by old.lowerBound, covering the whole old source except rewritten bytes
  /// The new offset of an old offset. An offset at the end of a run stays at the end of that run, so a caret at the
  /// end of a line stays there. One that fell in rewritten bytes (indentation, a marker) goes to the start of the
  /// next surviving run.
  public func map(_ offset: Int) -> Int
  /// The new range of an old range: from its first surviving byte to its last. Nil when no byte of it survives, or
  /// when its first and last surviving bytes end up out of order.
  public func map(_ range: Range<Int>) -> Range<Int>?
}

public enum OutlineOutcome: Equatable, Sendable {
  case applied(OutlineEdit)
  case nothing          // the key applies here but has nowhere to go (first item, top level, edge of the list)
  case notApplicable    // not in a list (indent, outdent), or the caret is in a raw block (indent, outdent)
}

extension EditSession {
  /// Works the edit out without applying it.
  func outlineEdit(_ command: OutlineCommand) -> OutlineOutcome
  /// Applies it as one undo step. The caret and the selection anchor go through `OutlineEdit.map`.
  public mutating func applyOutline(_ command: OutlineCommand) -> OutlineOutcome
}
```

- [ ] **Step 1: Write the failing tests**

`OutlineEditTests.swift` gets one helper and table-driven cases. In the strings, `|` is the caret, and `[` … `]` is a selection (anchor at `[`, caret at `]`).

```swift
/// Applies `command` to `before` and returns the source with the caret (and selection) drawn back in,
/// or "nothing" / "notApplicable".
private func outline(_ before: String, _ command: OutlineCommand) -> String

func testIndent() {
  XCTAssertEqual(outline("- a\n- b|\n", .indent), "- a\n  - b|\n")
  XCTAssertEqual(outline("- a|\n- b\n", .indent), "nothing")
  XCTAssertEqual(outline("- a\n- b|\n  - c\n", .indent), "- a\n  - b|\n    - c\n")
  XCTAssertEqual(outline("- a\n- b|\n  more\n", .indent), "- a\n  - b|\n    more\n")
  XCTAssertEqual(outline("- a\n- b|\nlazy\n", .indent), "- a\n  - b|\n  lazy\n")
  XCTAssertEqual(outline("- [ ] a\n- [ ] b|\n", .indent), "- [ ] a\n  - [ ] b|\n")
  XCTAssertEqual(outline("> - a\n> - b|\n", .indent), "> - a\n>   - b|\n")
  XCTAssertEqual(outline("- a\n- b|\n  ```\n  code\n  ```\n", .indent), "- a\n  - b|\n    ```\n    code\n    ```\n")
  XCTAssertEqual(outline("- a\n\n- b|\n", .indent), "- a\n\n  - b|\n")
  XCTAssertEqual(outline("- a\r\n- b|\r\n", .indent), "- a\r\n  - b|\r\n")
  XCTAssertEqual(outline("- a\n- b|", .indent), "- a\n  - b|")
  XCTAssertEqual(outline("- a\n- é|x\n", .indent), "- a\n  - é|x\n")
  XCTAssertEqual(outline("- a\n- |\n", .indent), "- a\n  - |\n")
  XCTAssertEqual(outline("Para|\n", .indent), "notApplicable")
  XCTAssertEqual(outline("- a\n- b\n  ```\n  co|de\n  ```\n", .indent), "notApplicable")
}

func testOutdent() {
  XCTAssertEqual(outline("- a\n  - b|\n", .outdent), "- a\n- b|\n")
  XCTAssertEqual(outline("- a|\n", .outdent), "nothing")
  XCTAssertEqual(outline("- a\n  - b|\n  - c\n", .outdent), "- a\n- b|\n  - c\n")
  XCTAssertEqual(outline("- a\n  - b|\n    - c\n", .outdent), "- a\n- b|\n  - c\n")
  XCTAssertEqual(outline("> - a\n>   - b|\n", .outdent), "> - a\n> - b|\n")
  XCTAssertEqual(outline("Para|\n", .outdent), "notApplicable")
}

func testOneKeyIsOneUndoStepAndTypingAfterIsAnother() {
  var session = EditSession(source: "- a\n- b\n", caret: 7)
  _ = session.applyOutline(.indent)
  session.insert("x")
  session.undo()
  XCTAssertEqual(session.source, "- a\n  - b\n")
  session.undo()
  XCTAssertEqual(session.source, "- a\n- b\n")
  XCTAssertEqual(session.caret, 7)
  session.redo()
  XCTAssertEqual(session.source, "- a\n  - b\n")
  XCTAssertEqual(session.caret, 9)
}

func testAKeyThatDoesNothingLeavesNoUndoStepAndNoRevision() {
  var session = EditSession(source: "- a\n- b\n", caret: 3)
  let revision = session.revision
  XCTAssertEqual(session.applyOutline(.indent), .nothing)
  XCTAssertEqual(session.revision, revision)
  XCTAssertFalse(session.isDirty)
}
```

- [ ] **Step 2: Run them to see them fail**

Run: `swift test --filter OutlineEditTests`
Expected: does not compile (`cannot find 'OutlineCommand' in scope`).

- [ ] **Step 3: Implement indent and outdent for same-kind bullets**

In `OutlineEdit.swift`. Find the unit by walking `document.blocks` for the innermost `ListItem` whose byte range (`text.byteRange(item.range)`) contains the caret, keeping its `List`, its index in `list.items`, and its parent item if any. A caret whose `block(containing:)` is raw makes indent and outdent `.notApplicable`.

- Indent: needs a sibling above (else `.nothing`). New marker column is that sibling's content column, or, when that sibling already has a nested list as its last block, that list's marker column. Apply rule 1.
- Outdent: needs a parent item (else `.nothing`). New marker column is the parent's marker column. Apply rule 1. The siblings that followed are left as written in this task.

Build one `OutlineEdit` whose `range` runs from the first changed line's start to the last changed line's end, with a `Run` for each stretch of bytes that survives. `applyOutline` calls `replace(edit.range, with:, caretAfter: edit.map(caret), kind: .none)` and then sets the anchor to `edit.map(anchor)` when there was a selection. `moveUp` and `moveDown` return `.notApplicable` until Task 3.

- [ ] **Step 4: Run the tests**

Run: `swift test --filter 'OutlineEditTests|EditSessionTests|RawBlockEditingTests'`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add Sources/TermDownInteraction/OutlineEdit.swift Sources/TermDownInteraction/EditSession.swift Tests/TermDownInteractionTests/OutlineEditTests.swift
git commit -m "Indent and outdent a list item as one structural edit"
```

### Task 2: Joining lists, numbered lists, and siblings after an outdent

**Files:**
- Modify: `Sources/TermDownInteraction/OutlineEdit.swift`
- Test: `Tests/TermDownInteractionTests/OutlineEditTests.swift`

**Interfaces:**
- Consumes: Task 1's types.
- Produces: no new public names. Rules 2 and 3 now hold for indent and outdent, and Task 3 reuses the renumbering for moves through an internal `func renumbered(...)` of the builder's naming.

- [ ] **Step 1: Write the failing tests**

```swift
func testAnItemTakesTheMarkerOfTheListItJoins() {
  XCTAssertEqual(outline("- a\n  * x\n- b|\n", .indent), "- a\n  * x\n  * b|\n")
  XCTAssertEqual(outline("- a\n  1. x\n- b|\n", .indent), "- a\n  1. x\n  2. b|\n")
  XCTAssertEqual(outline("- a\n  1) x\n- b|\n", .indent), "- a\n  1) x\n  2) b|\n")
  XCTAssertEqual(outline("* a\n  - b|\n", .outdent), "* a\n* b|\n")
  XCTAssertEqual(outline("- a\n  - [ ] b|\n", .outdent), "- a\n- [ ] b|\n")
}

func testNumberedListsAreRenumbered() {
  XCTAssertEqual(outline("1. a\n2. b|\n3. c\n", .indent), "1. a\n   1. b|\n2. c\n")
  XCTAssertEqual(outline("10. a\n11. b|\n", .indent), "10. a\n    1. b|\n")
  XCTAssertEqual(outline("1. a\n   1. b|\n   2. c\n2. d\n", .outdent), "1. a\n2. b|\n   1. c\n3. d\n")
  XCTAssertEqual(outline("3. a\n4. b\n5. c|\n", .indent), "3. a\n4. b\n   1. c|\n")
}

func testLazyNumberingIsLeftAlone() {
  XCTAssertEqual(outline("1. a\n1. b|\n1. c\n", .indent), "1. a\n   1. b|\n1. c\n")
  XCTAssertEqual(outline("1. a\n   1. x\n   1. y|\n1. b\n", .outdent), "1. a\n   1. x\n1. y|\n1. b\n")
}

func testSiblingsAfterAnOutdentedItemBecomeItsChildren() {
  XCTAssertEqual(outline("- P\n  1. X|\n  2. Y\n", .outdent), "- P\n- X|\n  1. Y\n")
  XCTAssertEqual(outline("9. P\n   - x|\n   - y\n", .outdent), "9. P\n10. x|\n    - y\n")
  XCTAssertEqual(outline("9. P\n   - x|\n   - y\n     - z\n", .outdent), "9. P\n10. x|\n    - y\n      - z\n")
}

func testANumberThatChangesWidthMovesWhatHangsUnderIt() {
  XCTAssertEqual(
    outline("8. a\n9. b\n   - k\n   - m|\n", .outdent),
    "8. a\n9. b\n   - k\n10. m|\n")
  XCTAssertEqual(
    outline("8. a\n   - x|\n9. b\n   - k\n", .outdent),
    "8. a\n9. x|\n10. b\n    - k\n")
}

func testHardTabsInIndentation() {
  XCTAssertEqual(outline("- a\n\t- b|\n", .outdent), "- a\n- b|\n")
  XCTAssertEqual(outline("- a\n\t- x\n- b|\n", .indent), "- a\n\t- x\n    - b|\n")
}
```

- [ ] **Step 2: Run them to see them fail**

Run: `swift test --filter OutlineEditTests`
Expected: FAIL on the first assertion of each new test.

- [ ] **Step 3: Implement rules 2 and 3**

- Joining (rule 2): on indent, the destination list is the last block of the sibling above when that block is a list; on outdent it is the parent's list. Otherwise the item starts a new list.
- After an outdent, each former sibling that followed the item, with everything nested in it, shifts right by the shortfall when its marker column is left of the item's new content column. They keep their own markers, and as a new list are renumbered from 1 unless lazy.
- Renumbering (rule 3) runs last, over the lists the edit touched, and applies rule 1's shift to the other lines of any item whose number changed width.
- After building the new text, parse it and assert in debug builds that the unit is still one list item in the expected list. The tests above are the real check.

- [ ] **Step 4: Run the tests**

Run: `swift test --filter OutlineEditTests`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add Sources/TermDownInteraction/OutlineEdit.swift Tests/TermDownInteractionTests/OutlineEditTests.swift
git commit -m "Indent and outdent keep lists whole: markers, numbers and nesting"
```

### Task 3: Option-Up and Option-Down move items and blocks

**Files:**
- Modify: `Sources/TermDownInteraction/OutlineEdit.swift`
- Test: `Tests/TermDownInteractionTests/OutlineEditTests.swift`

**Interfaces:**
- Consumes: Tasks 1 and 2.
- Produces: `outlineEdit(.moveUp)` and `outlineEdit(.moveDown)` return `.applied` or `.nothing`, never `.notApplicable`.

- [ ] **Step 1: Write the failing tests**

```swift
func testMovingAListItem() {
  XCTAssertEqual(outline("- a\n- b|\n", .moveUp), "- b|\n- a\n")
  XCTAssertEqual(outline("- a|\n- b\n", .moveDown), "- b\n- a|\n")
  XCTAssertEqual(outline("- a|\n- b\n", .moveUp), "nothing")
  XCTAssertEqual(outline("- a\n- b|\n", .moveDown), "nothing")
  XCTAssertEqual(outline("- a\n- b|\n  - c\n", .moveUp), "- b|\n  - c\n- a\n")
  XCTAssertEqual(outline("- a\n  - x\n- b|\n", .moveUp), "- b|\n- a\n  - x\n")
  XCTAssertEqual(outline("- a\n\n- b|\n", .moveUp), "- b|\n\n- a\n")
  XCTAssertEqual(outline("- a\n- b|", .moveUp), "- b|\n- a")
  XCTAssertEqual(outline("- a\n  - x\n  - y|\n- b\n", .moveDown), "nothing")
  XCTAssertEqual(outline("> - a\n> - b|\n", .moveUp), "> - b|\n> - a\n")
  XCTAssertEqual(outline("- a\n- b\n  ```\n  co|de\n  ```\n", .moveUp), "- b\n  ```\n  co|de\n  ```\n- a\n")
}

func testMovingRenumbers() {
  XCTAssertEqual(outline("1. a\n2. b|\n", .moveUp), "1. b|\n2. a\n")
  XCTAssertEqual(outline("1. a\n1. b|\n", .moveUp), "1. b|\n1. a\n")
  XCTAssertEqual(outline("9. a\n10. b|\n    - k\n", .moveUp), "9. b|\n   - k\n10. a\n")
}

func testMovingABlock() {
  XCTAssertEqual(outline("One\n\nTwo|\n", .moveUp), "Two|\n\nOne\n")
  XCTAssertEqual(outline("One\n\nTwo|", .moveUp), "Two|\n\nOne")
  XCTAssertEqual(outline("One|\n\nTwo\n", .moveUp), "nothing")
  XCTAssertEqual(outline("> q1\n> q2|\n\nPara\n", .moveDown), "Para\n\n> q1\n> q2|\n")
  XCTAssertEqual(outline("# H\n\n```\nco|de\n```\n\nEnd\n", .moveDown), "# H\n\nEnd\n\n```\nco|de\n```\n")
  XCTAssertEqual(outline("Intro\n\n- a\n- b\n\nPara|\n", .moveUp), "Intro\n\nPara|\n\n- a\n- b\n")
  XCTAssertEqual(outline("---\ntitle: x\n---\n\nPara|\n", .moveUp), "nothing")
}

func testAMoveNeverMergesOrRetypesBlocks() {
  XCTAssertEqual(outline("Intro\n\n---\nPara|\n", .moveUp), "Intro\n\nPara|\n\n---\n")
  XCTAssertEqual(outline("# H\nPara|\n\nNext\n", .moveUp), "Para|\n# H\n\nNext\n")
}
```

In the first case of the last test, a plain swap would give `Para` then `---` on the next line, which Markdown reads as a heading. The blank line the expected text shows is what keeps them two blocks.

- [ ] **Step 2: Run them to see them fail**

Run: `swift test --filter OutlineEditTests`
Expected: FAIL (`notApplicable` returned).

- [ ] **Step 3: Implement the move**

The two units swap their own bytes; the bytes between them (the separator) stay where they are. A unit's bytes run from the start of its first line to the end of its last non-blank line, without that line's line ending, so the end of the file keeps its final-newline state. For list items, the neighbour is the previous or next item of the same `List`; for blocks, the previous or next entry of `document.blocks`.

Then, in order: apply rule 3 to a numbered list; parse the result and compare its top-level block kinds (for items: the list's item count and each item's own block kinds) with the original's in swapped order. If they differ, widen the separator between the two units to one blank line and build the edit again. If they still differ, return `.nothing`.

- [ ] **Step 4: Run the tests**

Run: `swift test --filter OutlineEditTests`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add Sources/TermDownInteraction/OutlineEdit.swift Tests/TermDownInteractionTests/OutlineEditTests.swift
git commit -m "Move a list item or a block past its neighbour"
```

### Task 4: A selection acts on every unit it touches

**Files:**
- Modify: `Sources/TermDownInteraction/OutlineEdit.swift`
- Test: `Tests/TermDownInteractionTests/OutlineEditTests.swift`

**Interfaces:**
- Consumes: Tasks 1 to 3. No new names.

- [ ] **Step 1: Write the failing tests**

```swift
func testASelectionOfSiblingsActsOnAllOfThem() {
  XCTAssertEqual(outline("- a\n- [b\n- c]\n- d\n", .indent), "- a\n  - [b\n  - c]\n- d\n")
  XCTAssertEqual(outline("- a\n  - [b\n  - c]\n", .outdent), "- a\n- [b\n- c]\n")
  XCTAssertEqual(outline("- a\n- [b\n- c]\n", .moveUp), "- [b\n- c]\n- a\n")
  XCTAssertEqual(outline("- [a\n- b]\n- c\n", .moveDown), "- c\n- [a\n- b]\n")
  XCTAssertEqual(outline("1. a\n2. [b\n3. c]\n4. d\n", .indent), "1. a\n   1. [b\n   2. c]\n2. d\n")
}

func testASelectionAcrossLevelsActsOnTheOutermostItems() {
  XCTAssertEqual(outline("- a\n- [b\n  - c]\n- d\n", .indent), "- a\n  - [b\n    - c]\n- d\n")
  XCTAssertEqual(outline("- a\n- [b\n  - c\n- d]\n", .moveUp), "- [b\n  - c\n- d]\n- a\n")
}

func testASelectionOfBlocksMovesThemTogether() {
  XCTAssertEqual(outline("One\n\n[Two\n\nThree]\n\nFour\n", .moveDown), "One\n\nFour\n\n[Two\n\nThree]\n")
}

func testASelectionThatStartsAtTheFirstItemCannotIndent() {
  XCTAssertEqual(outline("- [a\n- b]\n", .indent), "nothing")
}
```

- [ ] **Step 2: Run them to see them fail**

Run: `swift test --filter OutlineEditTests`
Expected: FAIL: only the caret's item changes.

- [ ] **Step 3: Implement**

With a selection, the unit becomes a run of consecutive siblings: take the item (or top-level block) at each end of the selection, walk the deeper one up to the other's list, and take every sibling between them. Ends in different top-level lists, or one end in a list and the other outside it, fall back to the top-level blocks touched. The run then indents, outdents or moves as one unit: one sibling above for indent, one parent for outdent, one neighbour for a move.

- [ ] **Step 4: Run the tests**

Run: `swift test --filter OutlineEditTests`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add Sources/TermDownInteraction/OutlineEdit.swift Tests/TermDownInteractionTests/OutlineEditTests.swift
git commit -m "Outliner keys act on every item or block a selection touches"
```

### Task 5: The keys, and Enter on an empty nested item

**Files:**
- Modify: `Sources/TermDownInteraction/ViewerInteraction+Editing.swift` (`handleEditingKey`), `Sources/TermDownInteraction/EditSession.swift` (`newParagraph`)
- Test: `Tests/TermDownInteractionTests/EditingInteractionTests.swift`, `Tests/TermDownInteractionTests/EditSessionTests.swift`, `Tests/TermDownCoreTests/InteractionInputTests.swift`

**Interfaces:**
- Consumes: `EditSession.applyOutline(_:) -> OutlineOutcome`.
- Produces: `mutating func applyOutline(_ command: OutlineCommand, at now: UInt64) -> [InteractionEffect]` on `ViewerInteraction`, which Task 6 extends. It returns `[]` for `.nothing`, and for `.applied` the same effects a typed character returns (`editLayout()` plus `.redrawStatusBar`, and the autosave it schedules).

- [ ] **Step 1: Write the failing tests**

In `EditingInteractionTests.swift`, entering edit mode the way that file's other tests do:

```swift
func testTabIndentsAListItemAndShiftTabOutdentsIt() {
  // "- a\n- b\n", caret in "b"
  h.key(.tab)
  XCTAssertEqual(h.model.edit?.source, "- a\n  - b\n")
  h.key(.backTab)
  XCTAssertEqual(h.model.edit?.source, "- a\n- b\n")
}

func testTabOutsideAListStillTypesATab() {
  // "Para\n", caret at the end
  h.key(.tab)
  XCTAssertEqual(h.model.edit?.source, "Para\t\n")
}

func testTabOnTheFirstItemTypesNothing() {
  // "- a\n- b\n", caret in "a"
  h.key(.tab)
  XCTAssertEqual(h.model.edit?.source, "- a\n- b\n")
  XCTAssertEqual(h.model.edit?.isDirty, false)
}

func testTabInACodeBlockInsideAnItemTypesATab() {
  // "- a\n- b\n  ```\n  code\n  ```\n", caret after "code"
  h.key(.tab)
  XCTAssertEqual(h.model.edit?.source, "- a\n- b\n  ```\n  code\t\n  ```\n")
}

func testShiftTabOutsideAListDoesNothing() { /* "Para\n": source unchanged, not dirty */ }

func testOptionArrowsMoveTheItem() {
  // "- a\n- b\n", caret in "b"
  h.key(.modified(.up, .alt))
  XCTAssertEqual(h.model.edit?.source, "- b\n- a\n")
  h.key(.modified(.down, .alt))
  XCTAssertEqual(h.model.edit?.source, "- a\n- b\n")
}

func testOptionArrowBytesFromTheTerminalMoveTheItem() {
  // same document
  h.bytes("\u{1b}[1;3A")
  XCTAssertEqual(h.model.edit?.source, "- b\n- a\n")
}

func testShiftOptionArrowStillExtendsTheSelection() {
  // .modified(.up, [.alt, .shift]) leaves the source unchanged and makes a selection, as today
}

func testAStructuralEditSavesLikeTyping() {
  // after h.key(.tab) and the autosave delay the Harness's `saves` holds "- a\n  - b\n"
}
```

In `EditSessionTests.swift`:

```swift
func testEnterOnAnEmptyNestedItemOutdentsIt() {
  var session = EditSession(source: "- a\n  - \n", caret: 8)
  session.newParagraph()
  XCTAssertEqual(session.source, "- a\n- \n")
  XCTAssertEqual(session.caret, 6)
}

func testEnterOnAnEmptyTopLevelItemStillEndsTheList() {
  // copy the assertion of the existing test that covers this; it must not change
}
```

In `InteractionInputTests.swift`, if no test already pins it: `InputParser` decodes `ESC [1;3A` as `.key(.modified(.up, .alt))` and `ESC [1;3B` as `.key(.modified(.down, .alt))`.

- [ ] **Step 2: Run them to see them fail**

Run: `swift test --filter 'EditingInteractionTests|EditSessionTests|InteractionInputTests'`
Expected: FAIL (`"- a\n- \tb\n"` or similar for Tab; source unchanged for the arrows).

- [ ] **Step 3: Implement**

In `handleEditingKey`:

- `.tab`: `applyOutline(.indent)`. On `.notApplicable`, `session.insert("\t")` as today.
- `.backTab` (a new case): `applyOutline(.outdent)`. On `.notApplicable`, nothing.
- `.up`, `.down`: when the modifiers are exactly `.alt`, `applyOutline(.moveUp / .moveDown)` and return, before the existing vertical movement.

In `newParagraph`, in the branch for an empty list item (`prefix.markerRange != nil`, `isEmpty`): when the item has a parent item, apply the outdent and return; otherwise today's behaviour.

- [ ] **Step 4: Run the tests**

Run: `swift test --filter 'TermDownInteractionTests|InteractionInputTests'`
Expected: PASS, including `EditingLatencyTests` and `TypingBenchmarkTests`.

- [ ] **Step 5: Check the keys live**

Build (`swift build`) and open a Markdown file with a nested list in a Rex pane with the built binary. Enter edit mode and press Tab, Shift-Tab, Option-Up and Option-Down with the caret in a list item. Each must act on the item. If Option-Up or Option-Down does not arrive as a modified arrow in Rex, capture what does arrive (run `cat -v` in a pane with kitty keyboard disambiguation on, as the speedy review spec's check did), make `InputParser` decode it to the same key, add that byte sequence as a test beside `testOptionArrowBytesFromTheTerminalMoveTheItem`, and say in the hand-off what you found.

- [ ] **Step 6: Commit**

```bash
git add Sources/TermDownInteraction Sources/TermDownCore/TerminalInput.swift Tests
git commit -m "Tab, Shift-Tab and Option-arrows drive the outline while editing"
```

### Task 6: Review marks move with a structural edit

**Files:**
- Modify: `Sources/TermDownInteraction/ReviewMarks.swift`, `Sources/TermDownInteraction/ViewerInteraction.swift` (the `source` observer), `Sources/TermDownInteraction/ViewerInteraction+Editing.swift` (`applyOutline(_:at:)`)
- Test: `Tests/TermDownInteractionTests/ReviewMarksTests.swift`, `Tests/TermDownInteractionTests/EditingInteractionTests.swift`

**Interfaces:**
- Consumes: `OutlineEdit.map(_ range:)`, `ViewerInteraction.applyOutline(_:at:)` from Task 5.
- Produces: `public mutating func follow(_ edit: OutlineEdit) -> Int` on `ReviewMarks`: moves every mark through the edit and returns how many it dropped.

- [ ] **Step 1: Write the failing tests**

```swift
// ReviewMarksTests
func testMarksFollowASwapOfTwoItems() {
  // source "- alpha\n- beta\n", marks on "alpha" (2..<7) and "beta" (10..<14)
  // edit = the OutlineEdit for moving the second item up
  XCTAssertEqual(marks.follow(edit), 0)
  // new source "- beta\n- alpha\n": the marks cover "alpha" at 9..<14 and "beta" at 2..<6
}

func testAMarkAcrossTwoLinesOfAnIndentedItemKeepsBothEnds() {
  // "- a\n- one\n  two\n", mark from "one" through "two"; indent the second item
  // the mark still starts at "one" and ends after "two" in "- a\n  - one\n    two\n"
}

func testAMarkSpanningBothSwappedItemsIsDroppedAndCounted() {
  // mark from "alpha" through "beta"; move the second item up
  XCTAssertEqual(marks.follow(edit), 1)
  XCTAssertTrue(marks.isEmpty)
}

// EditingInteractionTests, with review on
func testMovingAMarkedItemKeepsItsMarkOnItsText() {
  // review on, mark "beta", edit mode, Option-Up on the second item
  // the mark's range in h.model.source covers exactly "beta"; no status error
}

func testALostMarkIsReportedAtOnce() {
  // mark spanning both items, Option-Up
  XCTAssertEqual(h.model.statusMessage?.text, "Removed 1 mark that no longer matches the text")
}

func testAMoveIsReportedAsAHandEdit() {
  // review on, Option-Up: h.model.typedRanges is not empty
}
```

- [ ] **Step 2: Run them to see them fail**

Run: `swift test --filter 'ReviewMarksTests|EditingInteractionTests'`
Expected: does not compile (`value of type 'ReviewMarks' has no member 'follow'`).

- [ ] **Step 3: Implement**

- `ReviewMarks.follow`: each mark's range becomes `edit.map(range)`; a mark for which that is nil is removed and counted.
- `ViewerInteraction`: the `source` observer runs the general `remap` on every change. A structural edit must not go through it. Add a stored `var structuralEdit: OutlineEdit?`, set by `applyOutline(_:at:)` just before `editLayout()` assigns `source` and cleared just after, in the way `sourceFromDisk` is used; when it is set, the observer calls `review.marks.follow(edit)` in place of `remap` and adds the count to `unmatchedMarks`.
- `applyOutline(_:at:)` appends `unmatchedMarksNotice(at: now)` to its effects, so a dropped mark is reported with the key press that dropped it.

- [ ] **Step 4: Run the tests**

Run: `swift test --filter TermDownInteractionTests`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add Sources/TermDownInteraction Tests/TermDownInteractionTests
git commit -m "Review marks move with an indent or a move, and a lost one is reported at once"
```

### Task 7: Help overlay and README

**Files:**
- Modify: `Sources/TermDownRender/HelpOverlay.swift`, `README.md` (the Keys section and the paragraph on editing in place)
- Test: whichever test pins the help overlay's rows, if one does (`grep -rn HelpOverlay Tests`)

- [ ] **Step 1: Add the rows**

Help overlay and README key table, in the editing group:

| Key | Text |
|-----|------|
| Tab, Shift-Tab | While editing: indent or outdent the list item, with everything nested in it |
| Option-Up, Option-Down | While editing: move the list item or block past its neighbour |

The existing viewing-mode row for Tab and Shift-Tab (focus the next or previous link) stays. In the README's editing paragraph add: Enter on an empty nested item steps it out one level; a selection across several items acts on all of them; numbered lists are renumbered. If Task 5's live check settled on another chord for the move keys, use that chord here.

- [ ] **Step 2: Run the whole suite**

Run: `swift build && swift test`
Expected: PASS.

- [ ] **Step 3: Commit**

```bash
git add Sources/TermDownRender/HelpOverlay.swift README.md Tests
git commit -m "List the outliner keys in help and the README"
```
