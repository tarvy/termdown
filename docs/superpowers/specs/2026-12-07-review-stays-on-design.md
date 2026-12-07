# Review stays on after a pass is sent

Approved 2026-12-07. Open points settled after the builder check, at the end.

## Intent

Sending a pass ends review. `s` writes the pass, sends it, clears the marks and turns review off, so the reviewer
presses `m` again before every round. Review is usually several rounds on the same draft: mark, send, read what the
agent did, mark again. Being put out of review after each send makes that loop feel clunky.

The reviewer wants to stay in review until they choose to leave it.

## Goals

- After a pass is delivered, review stays on, with no marks, ready for the next pass.
- The next pass reports only what the reviewer did after the one before: its marks, and the hand edits made since.
- The same in every kind of document that has review: Markdown (standard and speedy style), HTML pages and paged
  documents such as PDF.
- `m` still ends review, and is now the only key that does.

## Non-goals

- A setting that brings back "send ends review".
- Changing what a pass contains, how it is delivered, or what the agent is told. Each pass still stands alone and is
  written as `finish`.
- Changing speedy review's single-mark send (`w`), which already keeps review on.
- Showing the agent's progress or answers in the preview.

## Anti-goals

- A pass that reports hand edits or marks an earlier pass already reported.
- A send that was refused or not delivered losing its marks.
- Thinning the on-disk record: every pass is still written as today (`pass-N.edits.json`, `.edits.json`,
  `.review.jsonl`), and `D` (changes since the last pass) still works.
- A draft left locked for review after its preview quits or moves to another file.

## Constraints

- termdown is a public repository: no employer, client or real-machine names in code, fixtures, docs or commits.
- The edits-file key sets and the submit record's keys are pinned by tests (`ReviewStoreTests.swift`,
  `QuoteMarksTests.swift`). This change adds no keys.
- Installed skill stubs carry `termdown-stub: "N"`; a change to a stub's description or body bumps `agentStubVersion`
  (`AgentSkill.swift`).
- One reviewer per draft: the viewer holds the draft's review lock while review is on (`ReviewStore.acquireLock`).

## Approaches

1. **Stay on in place (picked).** A delivered pass clears the marks, moves the pass number on and resets the baseline
   the next pass is diffed against, without leaving review. One state change, no flicker, and the lock, the pinned
   agent and the review style are simply kept.
2. End review and start it again at once. Reuses `endReview` and `startReview` unchanged, but drops and retakes the
   lock, forgets the style of a `--speedy` review, shows "Review on" again, and can lose the lock to another preview
   in between.
3. Keep today's behaviour and add a setting. The reviewer does not want the old behaviour, so the setting would only
   be a second path to test.

Picked 1 by the designer; the reviewer approved it with the rest of this document.

## Design

### What a delivered pass does

Today `reviewSubmitted(pass:)` sets the pass number and calls `endReview()`
(`ViewerInteraction+Review.swift`). Instead, when a pass counts as delivered (the cases that end review today: `.sent`
and `.pasted`):

- every mark is removed, and the marks list closes if it was open;
- the pass number becomes the pass just sent;
- the baseline for hand edits (`review.snapshot`) moves forward by what that pass reported, and `review.lastSent` is
  cleared (see Settled after the builder check for how);
- review stays on, with the same style (`standard` or `speedy`), the same pinned agent and the same lock.

The marks file is removed since no marks are left: by the existing `keepReviewSafe` for Markdown and
`keepDocumentReviewSafe` for paged documents. The HTML viewer has no such sweep and clears it itself.

### What does not change

- A pass that was not delivered (`.unreachable`, `.busy`, `.notFound`, `.unreadable`, `.noAgent`, a write error)
  keeps its marks with review on, as today.
- While a pass is on its way, the keys that change or send marks still wait and say "Sending…"
  (`changesMarks`). Only the reason changes: the pass in flight holds the marks it sends.
- A pass that comes back after its review ended (the reviewer pressed `m` or left the file meanwhile) changes nothing,
  as today (`isCurrentReview`).
- The agent's edits to the draft, arriving after the send, fold into the baseline through the existing
  `rebaseReviewSnapshot`, so they never show up as the reviewer's hand edits in the next pass.
- `s` pressed again with no new marks and no new hand edits says there is nothing to send, through the existing check
  against the snapshot.

### Each kind of document

- **Markdown, standard style:** `ViewerHost.passSent` calls `reviewSubmitted`; it now leaves review on.
- **Markdown, speedy style:** the batch `s` goes through the same `reviewSubmitted` in `speedySent`, so it also stays
  on. `w` is unchanged.
- **HTML pages:** `HTMLViewerHost.submitReview` calls `endReview(discard: true)` on `.sent` and `.pasted`. It clears
  the marks and stays in review instead.
- **Paged documents:** `PDFSession.reviewSubmitted` (and any other `DocumentSession`) clears the marks and stays in
  review instead of ending it.

### What the reviewer sees

- The review badge and legend stay up after a send. The result message is the one shown today ("Pass 3 sent to …").
- `m` ends review. With marks present it asks before discarding them, as today.

### Words that change

- README: the Sending and Speedy review paragraphs and the key table rows for `m` and `s` say that review stays on
  after a send and `m` ends it.
- The help overlay and status hints, wherever they say a send ends review.
- Code comments that say a pass ends review.
- `termdown agent-guide review` and the installed stubs, only where they tell the agent that review ends after a pass
  or that the user presses `m` for the next one. If a stub's text changes, the stub version bumps.

## Touches

- `Sources/TermDownInteraction/ViewerInteraction+Review.swift`: `reviewSubmitted`, comments on the send gate.
- `Sources/TermDownInteraction/DocumentSession.swift`, `Sources/TermDownPDF/PDFSession+Review.swift`: the paged
  `reviewSubmitted`.
- `Sources/TermDownHost/ViewerHost+Review.swift`, `ViewerHost+Document.swift`, `HTMLViewerHost.swift`: what happens
  after a delivered pass.
- `README.md`, help overlay text, `ReviewGuide.swift` and `AgentSkill.swift` if their wording needs it.
- `Sources/TermDownInteraction/ViewerInteraction+Review.swift` `requestReview`, `ReviewCheck.swift`: the `--speedy`
  switch on an open review.
- Tests: `ReviewStateTests`, `MarksListTests`, `ReviewGatingTests`, `PDFSessionTests`, the HTML navigation tests, and
  host tests for the pass flow. Also: a disk change landing while a pass is in flight is not reported as a hand edit. At least: two passes in a row without `m`, the second carrying only its own marks and hand edits; an agent
  edit between the two not reported as a hand edit; an undelivered pass keeping its marks.

## Left to the builder

- Whether the review log gets a new launch record when a pass is delivered and review carries on. Today a launch
  record is written when review turns on, "so a bad pass can be recovered". Whatever is chosen, `D` and
  `AppliedChanges` must read the log correctly across several passes sent in one review.
- Exact wording of README, help and status text.
- Whether the result message should also say that review is still on, if live testing shows the reviewer misses it.

## Settled after the builder check

Read against the code on `main` at 1b29d2f. These are the designer's calls, made to keep the intent: the reviewer
stays in review until they leave it, and no pass repeats what an earlier one reported.

- **The new baseline is merged, not overwritten.** The send comes back from a background queue
  (`EditorCoordinator.sendReview`), and a disk change that arrived meanwhile is already folded into the snapshot by
  `rebaseReviewSnapshot`. Setting the snapshot to the sent text would report that change as a hand edit in the next
  pass. So `reviewSubmitted` takes the text the pass was recorded against and the text it was sent with, and does what
  `reviewMarkSent` does today: `snapshot = LineMerge.merge(base: launchText, disk: finalText, mine: lastSent ??
  snapshot)`, then clears `lastSent`. `passSent` and `speedySent` already hold both texts and pass them through.
- **HTML marks file.** `HTMLViewerHost` clears its marks file only in `endReview(discard:)` and `saveMarks()`. Its
  stay-on path clears the marks and the file itself.
- **Leaving an HTML page with review on.** `page.canLeave` refuses every link while review is on ("End review (m)
  before leaving this page"). With review staying on that would block links after every pass. HTML now does what the
  Markdown viewer does: with no unsent marks a link is followed and review ends quietly; with marks it is refused as
  today.
- **A draft already under review.** `termdown review FILE` for a draft whose review is still on says "Review is
  already on", exits 0 and takes no second lock; `termdown review --check FILE` prints `REVIEW: OPEN`. Both are
  today's behaviour and are kept. `OPEN` becomes the common answer between passes, so the guide and stubs are checked
  for wording that treats it as unusual.
- **Asking for speedy on an open review.** Today the style request is dropped when review is already on. Now an
  explicit `termdown review --speedy FILE` switches an open Markdown review to speedy style, marks kept, and says so.
  A plain `termdown review FILE` never switches the style of an open review. To go back to standard, end review with
  `m` and start it again. Guide and stub text that describe this change with it, and the stub version bumps.
- **The log.** `AppliedChanges.lastSubmit` skips launch records and `ReviewStore.nextPass` counts only pass records,
  so `D` reads correctly across several passes in one review whether or not a launch record is added.

## Building it alongside the outliner keys

This spec and `2026-12-07-outliner-keys-design.md` are independent and can be built at the same time on separate
branches. They share only `README.md` (the key tables) and the help overlay text, so expect a small merge there.
