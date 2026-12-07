# Outliner keys: indent, outdent and move list items and blocks while editing

Approved 2026-12-07. Open points settled after the builder check, at the end.

## Intent

Taking notes in TermDown's edit mode is hard because lists do not behave like an outline. Tab types a literal tab
character (`ViewerInteraction+Editing.swift`, `case .tab`), Shift-Tab does nothing, and there is no way to move a
bullet or a block quote without cutting and pasting it. Enter continues a list, and that is the only outliner
behaviour there is.

The writer loves how Workflowy handles bullets and wants the same feel for fast note-taking here: nest and un-nest a
thought with one key, and reorder thoughts without leaving the keyboard, with the page keeping up instantly.

## Goals

- Tab and Shift-Tab indent and outdent the list item under the caret, with everything nested in it.
- Option-Up and Option-Down move a list item, with everything nested in it, past its sibling.
- Outside a list, Option-Up and Option-Down move the block under the caret (a paragraph, a heading, a whole block
  quote, a code block, a table) past its neighbour.
- With a selection that covers several items or blocks, the keys act on all of them together.
- The Markdown that results is valid and renders as the structure the writer sees: no item falls out of its list, no
  stray code block appears from over-indentation.
- Each key press is one undo step, and the caret stays on the same character of the same text.

## Non-goals

- Collapsing or expanding items, and zooming into one item. Both need changes to how the page is drawn.
- Dragging items with the mouse.
- Moving an item out of its list into the parent's list with the move keys. A move stops at the edge of its list;
  Shift-Tab changes level.
- Tab changing how deeply a block quote is nested.
- Any change to viewing mode, where Tab and Shift-Tab move focus between links and code blocks.
- Syncing to, or typing into, any outside notes service.

## Anti-goals

- A key press that silently changes the meaning of the Markdown: an item that becomes a code block, a list that
  splits in two, a numbered list that restarts.
- Typing that gets slower. The existing latency tests (`EditingLatencyTests`, `TypingBenchmarkTests`) keep passing,
  and an indent or a move redraws as promptly as a typed character.
- Review marks lost or left pointing at the wrong text after a move, with no word to the reviewer.
- Reformatting lines the key did not need to touch (bullet characters, spacing, blank lines elsewhere in the file).
  Keeping the structure the writer sees comes first: where a line must change to keep an item in its list or under
  its parent, it changes, and nothing else does.

## Constraints

- termdown is a public repository: no employer, client or real-machine names in code, fixtures, docs or commits.
- Edit mode works on the Markdown source. `EditSession` holds the source bytes, re-parses on every change (`load`)
  and takes undo snapshots in its private `replace(_:with:caretAfter:kind:)`.
- `LinePrefix` already reads a line's quote markers, list marker, number, delimiter and task box, and `newParagraph`
  uses it to continue lists.
- Raw blocks (fenced code, tables, reference definitions) are edited as plain text, and their syntax must not be
  broken by a key meant for structure (`joinsRaw`).
- Keys arrive through `TerminalInput`: Tab is `.tab`, Shift-Tab is `.backTab`, and arrows with modifiers are
  `.modified(.up, …)`. In edit mode, Up and Down currently ignore the Option modifier.
- While review is on, text typed in edit mode is reported as hand edits in the next pass, and marks follow edits.

## Approaches

1. **Structural edits on the source, in `EditSession` (picked).** Each key is one text replacement worked out from the
   parsed document: the item's or block's source range, its siblings' ranges, and the indentation to add or remove.
   It reuses the existing undo, re-parse, autosave, review and redraw paths, and can be tested as plain
   string-in, string-out cases.
2. Edit the parsed tree and write Markdown back out. Structure changes become easy, but writing the file back from
   the tree would reformat text the writer never touched, which is an anti-goal.
3. Line-based edits with no parsing: shift the caret's line, swap it with the line above. Small, but wrong as soon as
   an item has wrapped lines, nested items, a code block inside it, or sits in a quote.

Picked 1 by the designer; the writer approved it with the rest of this document.

## Design

### Which unit a key acts on

- Caret inside a list item: that item, meaning its marker line, its continuation lines and everything nested in it.
- Caret outside any list: the outermost block that contains it and is not the document itself. A caret inside a
  block quote means the whole quote.
- A selection: every item touched, when they are siblings in one list; or every top-level block touched. A selection
  that mixes levels acts on the outermost items it touches, and their nested items come along.
- Caret inside a raw block that is inside a list item (a fenced code block in a bullet): Tab types a tab as today;
  Option-Up and Option-Down still move the item.

### Tab: indent

- The item becomes the last child of the sibling just above it. Every line of the item shifts right by the same
  amount, so the item's marker lines up with the first character of that sibling's text after its list marker:
  2 columns under `- `, 3 under `1. `, 4 under `10. `. A task box (`[ ]`) does not add to the indentation.
- The first item of a list has no sibling above, so Tab does nothing there. It does not type a tab.
- Inside a block quote the quote markers stay where they are and the indentation changes after them.
- Outside a list (and not in a raw block) Tab types a tab character, as today. In a raw block it types a tab, as
  today.

### Shift-Tab: outdent

- The item moves up one level, to sit after its former parent as that parent's next sibling. Every line of the item
  shifts left so its marker lines up with the parent's marker.
- Siblings that came after it in the old list become its children, as in Workflowy. Usually they are already
  indented deeper than the item and are left as written; where they would not line up under it, they are re-indented
  (see Settled after the builder check).
- A top-level item does not move, and nothing is typed. Outside a list Shift-Tab does nothing.

### Enter on an empty nested item

- Today Enter on an empty item removes the marker and ends the list. For an empty item that is nested, Enter outdents
  it one level instead, so repeated Enter walks back out of the outline. On an empty top-level item it ends the list,
  as today.

### Option-Up and Option-Down: move

- A list item swaps places with its sibling above or below, each bringing its nested items. At the first or last
  place in its list the key does nothing.
- A block outside a list swaps places with the block above or below. At the top or bottom of the document the key
  does nothing. Front matter is not a block that anything moves past.
- What separates the two units stays where it is: a tight list stays tight, a loose list stays loose, and two
  paragraphs keep one blank line between them. Only the units' own text changes places.
- A block that needs a blank line to stay a separate block (a paragraph moved to sit beside another paragraph) keeps
  one.

### Numbered lists

- After an indent, an outdent or a move, the numbered lists that gained, lost or reordered an item are renumbered in
  the source, counting up from the list's first number, with each item keeping its own delimiter (`.` or `)`). No
  other list is touched. An item that joins an existing list takes that list's marker; one that starts a new nested
  list keeps its own kind, and a numbered item starts at 1 (see Settled after the builder check).

### Caret, selection, undo, saving

- The caret stays on the same character it was on, and a selection still covers the same text.
- One key press is one undo step, and Cmd-Z puts the text and the caret back exactly.
- The change saves through the same path as typing.

### Review

- With review on, an indent or a move is a hand edit like any other and is reported in the next pass.
- Marks on text that moved move with it. A mark that cannot be kept is reported to the reviewer at once, never
  dropped silently (see Settled after the builder check).

### Telling the writer

- The keys are listed in the help overlay and in the README's key table for editing.
- A key that does nothing (Tab on a first item, a move at the edge) does nothing quietly, with no error message.

## Touches

- `Sources/TermDownInteraction/EditSession.swift`: `indent`, `outdent`, `move(up:)`, and the Enter change in
  `newParagraph`. Likely a new file beside it for working out the unit, its siblings and the renumbering.
- `Sources/TermDownDocument/LinePrefix.swift`: helpers for a line's marker column and content column, if needed.
- `Sources/TermDownInteraction/ViewerInteraction+Editing.swift`: `.tab`, `.backTab`, and Option with `.up` / `.down`
  in `handleEditingKey`.
- `Sources/TermDownInteraction/ReviewMarks.swift`, `ViewerInteraction.swift`: moving marks through a structural edit
  and reporting a lost one at once.
- `Sources/TermDownCore/TerminalInput.swift`: only if Option-arrows do not already arrive as modified arrows.
- Help overlay text and `README.md`.
- Tests: `EditSessionTests` (source in, source out, caret and undo checked), `EditingInteractionTests` (keys),
  `RawBlockEditingTests` (raw blocks untouched), `InteractionInputTests` (the key decoding). Cases must include:
  wrapped items, nested items, items holding a fenced code block, task items, numbered lists with `.` and `)`,
  two-digit numbers, lists inside block quotes, tight and loose lists, CRLF files, a multi-item selection, the first
  and last item, and a move with review marks on the moved text.

## Left to the builder

- Whether Option-Up and Option-Down reach termdown in a Rex pane as modified arrows. Check live, the way the speedy
  review spec checked Ctrl-Enter. If they do not, pick the nearest workable chord, say so, and document it.
- How existing tab characters in an item's indentation are handled. Add and remove spaces, and never turn the
  writer's tabs into spaces on lines the key did not have to change.
- The exact redraw after a structural edit, as long as the latency tests pass.
- Names and file layout of the new code.

## Settled after the builder check

Read against the code on `main` at 1b29d2f. These are the designer's calls, made to keep the intent: bullets that
behave like an outline, and Markdown that still means what the writer sees.

- **Marks move through the edit itself.** Today marks follow edit-mode changes through `ReviewMarks.remap(...,
  followEdits: true)`, which assumes one changed span with a common prefix and suffix. A swap of two items, or new
  indentation on every line of an item, leaves a mark in the middle empty or on the wrong text, and nothing is said
  until a later disk change. A structural edit knows where every byte went, so it carries the marks through that map
  itself instead of the general remap. A mark it cannot keep (for example one covering a marker that was rewritten)
  is reported at once with the existing "Removed N marks that no longer match the text".
- **An item takes the marker of the list it joins.** The parser (cmark-gfm) starts a new list when the bullet
  character changes, when the number delimiter changes, or when bullets meet numbers. So an item indented or
  outdented into an existing list takes that list's marker: its bullet character, or its numbering and delimiter. A
  task box is kept. An item that starts a new nested list (indented under a sibling with no children) keeps its own
  marker kind.
- **Siblings after an outdented item are re-indented when they must be.** They become its children only if they sit
  at or right of its new content column. Under `- P`, outdenting `1. X` to column 0 as `- X` leaves `2. Y` at column
  2, which lines up; where the columns do not line up, those siblings and everything nested in them shift by the
  difference. They keep their own markers and become a list of their own under the item.
- **A number that changes width re-indents what hangs under it.** Renumbering `9.` to `10.` (or back) moves the
  item's content column, so its continuation lines and nested items shift by one to stay inside it.
- **Lazy numbering is left alone.** A list whose items all carry the same number (`1.` `1.` `1.`) is not renumbered;
  an item joining it takes that number.
- **Option-arrows are already decoded.** `TerminalInput` reads `CSI 1;3A` and `1;3B` as `.modified(.up/.down,
  .alt)`. Only the live check in a Rex pane is left to the builder.

## Building it alongside review-stays-on

This spec and `2026-12-07-review-stays-on-design.md` are independent and can be built at the same time on separate
branches. They share only `README.md` (the key tables) and the help overlay text, so expect a small merge there.
