# Review Stays On Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A delivered review pass clears the marks and leaves review on, in Markdown (standard and speedy), HTML pages and paged documents, so `m` is the only key that ends review.

**Architecture:** `reviewSubmitted` stops calling `endReview()`. For Markdown it takes the two texts the pass was recorded with and merges them into the hand-edit baseline, the way `reviewMarkSent` already does for one speedy mark. The hosts keep the review lock, store and pinned agent, and only clear the marks. The HTML host clears its own marks file and lets a link be followed when no marks are unsent.

**Tech Stack:** Swift 6, SwiftPM, XCTest.

**Spec:** `docs/superpowers/specs/2026-12-07-review-stays-on-design.md` (read its "Settled after the builder check" section first; this plan follows it).

## Global Constraints

- Public repository: no employer, client or real-machine names or paths in code, fixtures, docs or commit messages. Neutral names only (`/Users/sample`, `my-example-vault`). Before every commit run `git grep -n -i -I -E '/Users/[a-z]+' -- . ':!docs/superpowers'` and read each hit; none may be a real machine path.
- Work on branch `review-stays-on`, cut from `specs/outliner-keys-and-review-stays-on` (or from `main` once that branch is merged). Commit with the configured identity. Never force-push, touch `main` or delete branches. End every commit message with the `Co-Authored-By` line your session's instructions give.
- `.swift-format`: 2-space indent, 120 columns. Match the surrounding code's style and comment voice (doc comments say what a thing is for, in plain sentences).
- No setting brings back "send ends review".
- A pass's contents, delivery and agent prompt do not change. Every pass is still written as `finish`. The edits-file key sets and the submit record's keys do not change.
- An undelivered pass (`.unreachable`, `.busy`, `.notFound`, `.unreadable`, `.noAgent`, a write error) keeps its marks with review on, as today.
- No new em dashes in any string termdown prints.
- No launch record is written when review carries on after a pass. `AppliedChanges.lastSubmit` and `ReviewStore.nextPass` already skip launch records.
- User-visible strings, verbatim:
  - Result messages after a send: unchanged (`Pass N sent to TITLE`, and the rest).
  - `ViewerInteraction.reviewNowSpeedyMessage`: `Review is now speedy: w sends one, s sends all`
  - `NavigationPolicy.leaveReviewMessage`: unchanged (`End review (m) before leaving this page`).

## Review Focus

- A disk change that lands while a pass is in flight is not reported as a hand edit by the next pass. Pinned in Task 1, Step 1 (`testADiskChangeWhileAPassIsInFlightIsNotAHandEditInTheNextPass`).
- The marks list is open when the pass lands: it closes and no stale row is left. Pinned in Task 1, Step 1 (`testAPassLandingClosesTheMarksList`).
- The preview quits right after a delivered pass: the review lock is released and no marks file is left behind. Pinned in Task 2, Step 1.
- A pass comes back after the reviewer pressed `m` or opened another file: nothing changes in the review now shown. Already pinned by `testAStandardPassThatComesBackAfterAnotherFileLoadsDoesNotEndThatFilesReview`; it must keep passing, renamed if its name no longer fits.
- `s` pressed twice in a row with nothing new says `Nothing to send: mark text or edit the draft first` and writes no pass. Pinned in Task 1, Step 1.

---

### Task 1: A delivered Markdown pass leaves review on

**Files:**
- Modify: `Sources/TermDownInteraction/ViewerInteraction+Review.swift` (`reviewSubmitted`, the doc comments on `submitReview` and `changesMarks`, and the comments in `annotate` and near line 547 that say a pass ends review)
- Test: `Tests/TermDownInteractionTests/ReviewStateTests.swift`, `Tests/TermDownInteractionTests/MarksListTests.swift`

**Interfaces:**
- Produces: `public mutating func reviewSubmitted(pass: Int, launchText: String, finalText: String) -> [InteractionEffect]` on `ViewerInteraction`. `launchText` is the text the pass's hand-edit diff started from; `finalText` is the text the pass was sent with. The one-argument form is removed from `ViewerInteraction`. The `DocumentSession` protocol keeps `reviewSubmitted(pass:)` (Task 3).

- [ ] **Step 1: Write the failing tests**

In `ReviewStateTests.swift`, replace the assertion at the end of the existing test that says `a sent pass ends review`, and add the new tests. Use the helpers that file already has (`typed(h)`, `connectAgent`, marking by selecting and pressing a digit).

```swift
func testASentPassLeavesReviewOnWithNoMarksAndANewBaseline() {
  // start review on "One two three\n", mark "two" with 1, type "y" in edit mode as the existing test does
  let sent = h.model.source
  _ = h.model.reviewSubmitted(pass: 1, launchText: launch, finalText: sent)
  XCTAssertTrue(h.model.review.isOn)
  XCTAssertTrue(h.model.review.marks.isEmpty)
  XCTAssertEqual(h.model.review.pass, 1)
  XCTAssertEqual(h.model.review.snapshot, sent)
  XCTAssertNil(h.model.review.lastSent)
  XCTAssertEqual(h.model.typedRanges, [])
}

func testSWithNothingNewAfterAPassSaysSo() {
  // after the reviewSubmitted above
  let effects = h.key(.char("s"))
  XCTAssertFalse(effects.contains(.submitReview))
  XCTAssertEqual(h.model.statusMessage?.text, "Nothing to send: mark text or edit the draft first")
}

func testADiskChangeWhileAPassIsInFlightIsNotAHandEditInTheNextPass() {
  // review on "Alpha\n\nBeta\n"; hand edit makes it "Alpha!\n\nBeta\n"; capture launch = snapshot, sent = source
  // the agent writes while the pass is in flight:
  h.run(h.model.fileChanged(source: "Alpha!\n\nBeta gamma\n", at: h.now))
  _ = h.model.reviewSubmitted(pass: 1, launchText: launch, finalText: sent)
  XCTAssertEqual(h.model.review.snapshot, "Alpha!\n\nBeta gamma\n")
  XCTAssertEqual(h.model.typedRanges, [])
}

func testASpeedyBatchLeavesReviewOnInSpeedyStyle() {
  // start review in speedy style, mark, then reviewSubmitted(pass:launchText:finalText:)
  XCTAssertTrue(h.model.review.isOn)
  XCTAssertEqual(h.model.review.style, .speedy)
}
```

In `MarksListTests.swift`, change the test that calls `reviewSubmitted` to the new signature, and add:

```swift
func testAPassLandingClosesTheMarksList() {
  // review on, two marks, open the list with M
  _ = h.model.reviewSubmitted(pass: 1, launchText: h.model.source, finalText: h.model.source)
  XCTAssertNil(h.model.marksList)
  XCTAssertTrue(h.model.review.isOn)
}
```

Use whatever accessor those files already use for the status message text.

- [ ] **Step 2: Run them to see them fail**

Run: `swift test --filter 'ReviewStateTests|MarksListTests'`
Expected: does not compile (`extra arguments at positions #2, #3`).

- [ ] **Step 3: Implement `reviewSubmitted(pass:launchText:finalText:)`**

In `ViewerInteraction+Review.swift`. The baseline is merged, never overwritten:

```swift
let mine = review.lastSent ?? review.snapshot ?? launchText
let merged = LineMerge.merge(base: Array(launchText.utf8), disk: Array(finalText.utf8), mine: Array(mine.utf8))
review.snapshot = String(decoding: merged.text, as: UTF8.self)
review.lastSent = nil
```

Then: set `review.pass`, remove every mark, close the marks list, clear `confirm`, keep `review.isOn` and `review.style`. Return the redraws `endReview()` returns for the removed marks and the list, plus `.redrawStatusBar`. `endReview()` itself is unchanged and is still what `m` uses.

Rewrite the comments named under Files so none says a pass ends review. `changesMarks`'s gate stays; its reason is now "the pass on its way already holds the marks it sends".

- [ ] **Step 4: Run the tests**

Run: `swift test --filter 'ReviewStateTests|MarksListTests|ReviewGatingTests|ReviewKeysTests'`
Expected: PASS. The host target does not build yet (Task 2); that is expected.

- [ ] **Step 5: Commit**

```bash
git add Sources/TermDownInteraction/ViewerInteraction+Review.swift Tests/TermDownInteractionTests
git commit -m "A delivered pass leaves Markdown review on with a merged baseline"
```

### Task 2: The Markdown host keeps the review after a pass

**Files:**
- Modify: `Sources/TermDownHost/ViewerHost+Review.swift` (`submitReview`, `passSent`, `speedySent`, the doc comment on `submitReview`)
- Test: `Tests/TermDownHostTests/ReviewHostTests.swift`

**Interfaces:**
- Consumes: `reviewSubmitted(pass:launchText:finalText:)` from Task 1.
- Produces: `func passSent(_ outcome: Result<ReviewSendResult, any Error>, pass: Int, store: ReviewStore, generation: Int, launchText: String, finalText: String)`.

- [ ] **Step 1: Write the failing tests**

In `ReviewHostTests.swift`, built the way `testTheNextReviewIsPassTwoAndDoesNotCountTheAgentsChangeAsAHandEdit` and `testLiveDraftTwoPasses` are built:

```swift
func testTwoPassesInOneReviewWithoutPressingM() throws {
  // m, mark, s -> pass 1 delivered. Do NOT press m. Mark other text, s -> pass 2 delivered.
  // XCTAssertTrue(host.interaction.review.isOn) after each send
  // pass-2.edits.json holds only the second mark
  // the review lock file for the draft exists after pass 1 and after pass 2
}

func testTheAgentsEditBetweenTwoPassesIsNotAHandEditInTheSecond() throws {
  // pass 1 delivered; write the agent's change to the draft on disk and let the host see it;
  // type one hand edit; s -> pass 2. Its recorded manual edits hold the hand edit only.
}

func testQuittingAfterADeliveredPassLeavesNoLockAndNoMarksFile() throws {
  // pass 1 delivered, then quit the host the way the other quit tests do.
  // XCTAssertFalse(FileManager.default.fileExists(atPath: store.marksFile.path))
  // the lock is free: ReviewStore(draft:).acquireLock(pid: getpid()) succeeds
}
```

Rewrite, to the new behaviour, every existing test in this file that asserts review is off after a delivered pass. At least: `testAPassToAnAgentStillWorkingIsQueuedAndEndsReview` (rename to `...IsQueuedAndKeepsReviewOn`), `testGoWritesBothSidecarsThenPastesOnceAndClearsTheMarks`, `testTheNextReviewIsPassTwoAndDoesNotCountTheAgentsChangeAsAHandEdit` and `testLiveDraftTwoPasses`, which press `m` a second time: with review still on, that `m` would end it, so remove the second `m`. Keep `testSendFailingKeepsTheMarksAndSaysThePassIsSaved` and the refused-pass tests unchanged; they must still pass.

- [ ] **Step 2: Run them to see them fail**

Run: `swift test --filter ReviewHostTests`
Expected: does not compile (missing arguments for `launchText`, `finalText`).

- [ ] **Step 3: Pass the two texts through**

`submitReview` already has `launchText` and `text`; hand both to `passSent` in the completion. `passSent` calls `interaction.reviewSubmitted(pass:launchText:finalText:)` for `.sent` and `.pasted`. `speedySent`'s `.batch` case calls it with `record.launchText` and `record.finalText`. Nothing else in either function changes: `keepReviewSafe` already removes the marks file when no marks are left and keeps `reviewSession` while review is on. Rewrite `submitReview`'s doc comment: it no longer ends review.

- [ ] **Step 4: Run the tests**

Run: `swift test --filter 'ReviewHostTests|ViewerHostTests'`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add Sources/TermDownHost/ViewerHost+Review.swift Tests/TermDownHostTests/ReviewHostTests.swift
git commit -m "The Markdown host keeps the review, its lock and its agent after a pass"
```

### Task 3: Paged documents stay in review after a pass

**Files:**
- Modify: `Sources/TermDownPDF/PDFSession+Review.swift` (`reviewSubmitted`), `Sources/TermDownInteraction/DocumentSession.swift` (the protocol's doc comment, if it says review ends), `Sources/TermDownHost/ViewerHost+Document.swift` (doc comments only)
- Test: `Tests/TermDownPDFTests/PDFSessionTests.swift`, `Tests/TermDownHostTests/DocumentHostTests.swift`

**Interfaces:**
- Produces: `PDFSession.reviewSubmitted(pass:)` with the same signature. It sets `pass`, removes every mark, closes the marks list, clears `confirm`, leaves `reviewIsOn` true, and returns the redraws `endReview()` returns.

- [ ] **Step 1: Write the failing tests**

```swift
// PDFSessionTests: change the existing reviewSubmitted test and add
func testASentPassLeavesPagedReviewOnWithNoMarks() {
  // review on, two marks on different pages, marks list open
  _ = session.reviewSubmitted(pass: 2)
  XCTAssertTrue(session.reviewIsOn)
  XCTAssertTrue(session.savedMarks.isEmpty)
  XCTAssertNil(session.marksList)
}

// DocumentHostTests, built like its existing pass test
func testTwoPagedPassesInOneReviewWithoutPressingM() throws {
  // m, mark, s (delivered), mark, s (delivered): pass-2 holds only the second mark,
  // the marks file is gone after each send, the lock is held throughout.
}
```

- [ ] **Step 2: Run them to see them fail**

Run: `swift test --filter 'PDFSessionTests|DocumentHostTests'`
Expected: FAIL on `XCTAssertTrue(session.reviewIsOn)`.

- [ ] **Step 3: Implement** `PDFSession.reviewSubmitted` as its Interfaces line says. `submitDocumentReview` and `keepDocumentReviewSafe` need no change beyond comments.

- [ ] **Step 4: Run the tests**

Run: `swift test --filter 'PDFSessionTests|DocumentHostTests'`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add Sources/TermDownPDF Sources/TermDownInteraction/DocumentSession.swift Sources/TermDownHost/ViewerHost+Document.swift Tests
git commit -m "Paged documents stay in review after a pass"
```

### Task 4: HTML pages stay in review after a pass, and links work between passes

**Files:**
- Modify: `Sources/TermDownHost/HTMLViewerHost.swift` (`submitReview`, `page.canLeave`, the navigation callback), `Sources/TermDownWeb/NavigationPolicy.swift` (doc comment on `canLeave` only)
- Test: `Tests/TermDownHostTests/HTMLViewerHostTests.swift`

**Interfaces:**
- Produces: `func passDelivered()` on `HTMLViewerHost`: clears `marks`, removes the marks file through `saveMarks()`, redraws the marks in the page (`pushMarks(reportUnmatched: false)`) and refreshes the status bar. It keeps `reviewStore`, the lock and the pinned agent.

- [ ] **Step 1: Write the failing tests**

Built like the existing review tests in `HTMLViewerHostTests.swift`:

```swift
func testASentPassLeavesHTMLReviewOnWithNoMarksAndNoMarksFile() throws {
  // m, mark, s (delivered)
  // XCTAssertTrue(host.reviewIsOn); XCTAssertTrue(host.marks.isEmpty)
  // XCTAssertFalse(FileManager.default.fileExists(atPath: store.marksFile.path))
  // the draft's lock is still held
}

func testALinkIsFollowedWithReviewOnAndNoMarksAndReviewEndsQuietly() throws {
  // review on, no marks: host.page.canLeave() is true.
  // After the page loads another file in the folder: review is off, the lock is free, no message about marks.
}

func testALinkIsRefusedWhileMarksAreUnsent() throws {
  // review on, one mark: XCTAssertFalse(host.page.canLeave())
}
```

- [ ] **Step 2: Run them to see them fail**

Run: `swift test --filter HTMLViewerHostTests`
Expected: FAIL (`reviewIsOn` false after the pass; `canLeave()` false with no marks).

- [ ] **Step 3: Implement**

- `submitReview`: on `.sent` and `.pasted`, call `passDelivered()` in place of `endReview(discard: true)`. The messages stay.
- `page.canLeave = { [unowned self] in !reviewIsOn || marks.isEmpty }`.
- When the page has moved to a different file while review is on (which now only happens with no marks), call `endReview()` before the new page's own state is set up, so the old draft's lock is released. Do it where the host learns the page changed (`loaded(url)` or the navigation callback, whichever already tracks the current file).
- `NavigationPolicy`: the doc comment reads "`canLeave` is false while review holds marks not yet sent on this page."

- [ ] **Step 4: Run the tests**

Run: `swift test --filter 'HTMLViewerHostTests|TermDownWebTests'`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add Sources/TermDownHost/HTMLViewerHost.swift Sources/TermDownWeb/NavigationPolicy.swift Tests/TermDownHostTests/HTMLViewerHostTests.swift
git commit -m "HTML pages stay in review after a pass; links work when no marks are unsent"
```

### Task 5: `termdown review --speedy` switches an open review

**Files:**
- Modify: `Sources/TermDownInteraction/ViewerInteraction+Review.swift` (`requestReview`), `Sources/TermDownCore/ReviewGuide.swift`, `Sources/TermDownCore/AgentSkill.swift` (stub text and `agentStubVersion`)
- Test: `Tests/TermDownInteractionTests/ReviewStateTests.swift`, `Tests/TermDownCoreTests/AgentSkillTests.swift`

**Interfaces:**
- Produces: `static let reviewNowSpeedyMessage = "Review is now speedy: w sends one, s sends all"` on `ViewerInteraction`.

- [ ] **Step 1: Write the failing tests**

```swift
func testAskingForSpeedyOnAnOpenStandardReviewSwitchesItAndKeepsTheMarks() {
  // standard review on, one mark
  h.run(h.model.openForReview(file, style: .speedy, at: h.now))
  XCTAssertEqual(h.model.review.style, .speedy)
  XCTAssertEqual(h.model.review.marks.count, 1)
  XCTAssertEqual(h.model.statusMessage?.text, ViewerInteraction.reviewNowSpeedyMessage)
}

func testAPlainRequestNeverSwitchesAnOpenReview() {
  // speedy review on
  h.run(h.model.openForReview(file, at: h.now))
  XCTAssertEqual(h.model.review.style, .speedy)
  XCTAssertEqual(h.model.statusMessage?.text, "Review is already on")
}

func testAskingForSpeedyWhileAPassIsOnItsWayWaits() {
  // review.sending == .batch
  // style unchanged, message is ViewerInteraction.sendingMessage
}
```

In `AgentSkillTests.swift`, raise the pinned stub version by one and assert the speedy stub's body says that with `REVIEW: OPEN`, `termdown review --speedy FILE` switches the open review to speedy.

- [ ] **Step 2: Run them to see them fail**

Run: `swift test --filter 'ReviewStateTests|AgentSkillTests'`
Expected: FAIL (style stays `.standard`; stub version mismatch).

- [ ] **Step 3: Implement**

In `requestReview`, inside `if review.isOn`: when `reviewStyleRequest == .speedy`, `review.style != .speedy` and `review.sending == .idle`, set `review.style = .speedy`, clear the request, and return `.redrawStatusBar` plus the message. During a send, show `sendingMessage` and change nothing. Otherwise today's "Review is already on".

`PDFSession.requestReview` is not changed: speedy is for Markdown only.

In `ReviewGuide.swift` and both review stubs in `AgentSkill.swift`: where they say what to do on `REVIEW: OPEN`, say that the review carries on between passes, so `OPEN` is the usual answer after a pass, and that `termdown review --speedy FILE` switches an open standard review to speedy. Bump `agentStubVersion` by one.

- [ ] **Step 4: Run the tests**

Run: `swift test --filter 'ReviewStateTests|AgentSkillTests|ReviewCheckTests'`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add Sources/TermDownInteraction/ViewerInteraction+Review.swift Sources/TermDownCore Tests
git commit -m "termdown review --speedy switches an open review to speedy"
```

### Task 6: README and help say review stays on

**Files:**
- Modify: `README.md` (the Starting, Sending and Speedy review paragraphs; the key table rows for `m`, `w` and `s`; the HTML and PDF sections if they say a pass ends review), `Sources/TermDownRender/HelpOverlay.swift` (the `s` and `m` rows)
- Test: whichever test pins the help overlay's rows, if one does (`grep -rn 'end review' Tests`)

- [ ] **Step 1: Find every place that says a send ends review**

Run: `grep -rn -i -E 'ends? review|end review|and ends|m.? again' README.md Sources`
Expected: a list. Each hit is rewritten or confirmed still true (`m` ending review is still true).

- [ ] **Step 2: Rewrite them**

Facts the text must carry: `s` sends the pass and review stays on with the marks cleared; the next pass holds only what was marked and typed after it; `m` ends review; on an HTML page a link is followed when no marks are unsent, and following it ends review; `termdown review --speedy FILE` switches a review that is already on.

- [ ] **Step 3: Run the whole suite**

Run: `swift build && swift test`
Expected: PASS.

- [ ] **Step 4: Live check**

In a Rex pane with a connected agent: `m`, mark, `s`, wait for the agent's edit to land, mark again, `s`. The badge stays up throughout, pass 2 holds only the second mark, and `D` shows the changes since pass 2. Say in the hand-off what you ran and saw.

- [ ] **Step 5: Commit**

```bash
git add README.md Sources/TermDownRender/HelpOverlay.swift Tests
git commit -m "Say in the README and help that review stays on after a pass"
```
