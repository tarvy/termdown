# Review key 5: "Mannered" replaces "Shorten a lot"

Approved 2026-11-30.

## Intent

Key 5 (`shorten_hard`, "Halve") overlaps key 4 (`shorten`, "Trim"). The reviewer needs a key for prose that reads
AI-mannered without being an outright tell, logged under its own type so those marks can be mined later the way
`cringe` marks fed the de-cringe tells list.

## Goals

- Key 5 records a new type, `mannered`.
- Keys 3 and 5 send the agent to the writing skills when they are installed, and still work when they are not.

## Non-goals

- termdown running any skill itself. It records the mark; the agent acts when the pass arrives.
- A whole-document pass without a selection.
- Mining `mannered` marks into a tells list (a later job, on the skill side).

## Anti-goal

A review that breaks or does nothing for someone who has none of the skills installed.

## Approaches

1. **Name the skills in `apply`, with a built-in fallback (picked).** Real skills when present, working rules when not.
2. Bake distilled rules into `apply`. Self-contained, but drifts from the skills as they improve.
3. A user hotkey override file. Most flexible, largest change, reverses the "one bundled copy" decision.

## Design

Key 5:

- `type`: `mannered`. `label`: "Mannered". `hint`: "AI-mannered prose: say it plainly". Short legend: "Manner".
  Colour: keeps `#6d28d9`.
- `apply`: the passage is not an outright tell but reads model-written (metaphor where a plain statement belongs,
  staged openers, not-X-but-Y, forced triads, one-line closers). If the `humanizer` and
  `elements-of-style:writing-clearly-and-concisely` skills are installed, run both on the passage; otherwise rewrite
  it plainly by those same rules. Read the whole paragraph for voice, change only the highlight, do not shorten for
  its own sake.

Key 3 (`cringe`): type, label, hint and colour unchanged. `apply` gains "if the `de-cringe-writing` skill is
installed, run it on the passage", with today's sentence as the fallback.

`shorten_hard` leaves the hotkey set. Old logs that carry it still render: `AppliedChanges.title` falls back to the
label stored in the mark.

## Touches

- `Sources/TermDownCore/ReviewHotkeys.swift`: the table.
- `Sources/TermDownInteraction/ViewerInteraction.swift`: `legendShort`.
- `Sources/TermDownRender/HelpOverlay.swift`: the 1-8 line.
- `Sources/TermDownCore/ReviewGuide.swift`: the "never depends on a skill" comment, now "works without any".
- Tests and fixtures that name `shorten_hard`, "Halve" or "Shorten a lot"; README if it lists the keys.

## Left to the builder

Exact `apply` wording, within the points above.
