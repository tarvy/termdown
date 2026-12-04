import Foundation

/// One review hotkey. `type` is the published contract: it appears in every edits file termdown writes, so it is never
/// renamed. `apply` is what the agent does with a mark of this type; the viewer never shows it.
public struct ReviewHotkey: Equatable, Sendable, Decodable {
  public let key: String
  public let type: String
  public let label: String
  public let hint: String
  public let color: String
  public let prompt: String?
  public let apply: String?
  /// One short line saying what a mark of this type asks, for speedy review's message; nil when the type's name says it.
  public let speedy: String?
}

/// The review hotkey set, owned by termdown. There is one copy, bundled here, and nothing outside this repository
/// supplies or overrides it.
public enum ReviewHotkeys {
  public static func load() -> [ReviewHotkey] {
    (try? parse(Data(bundled.utf8))) ?? []
  }

  public static func parse(_ data: Data) throws -> [ReviewHotkey] {
    struct File: Decodable { let hotkeys: [ReviewHotkey] }
    return try JSONDecoder().decode(File.self, from: data).hotkeys
  }

  public static let bundled = """
    {
      "hotkeys": [
        {"key": "1", "type": "delete", "label": "Delete", "hint": "cut this entirely", "color": "#ef4444",
         "apply": "Remove the highlighted `text`, or the whole block if the selection is the block."},
        {"key": "2", "type": "awkward", "label": "Awkward", "hint": "reads clunky — take another pass", "color": "#f97316",
         "apply": "The passage reads clunky. Rephrase it. No direction was given, so use your judgment: keep the meaning and make it read cleanly.",
         "speedy": "rephrase it so it reads cleanly, same meaning."},
        {"key": "3", "type": "cringe", "label": "Cringe", "hint": "AI tells: em dashes, emojis, hype", "color": "#eab308",
         "apply": "Strip the AI tells. If the `de-cringe-writing` skill is installed, run it once for the pass, on the cringe passages only. Otherwise remove them yourself: em dashes, emojis, hype, filler, staccato fragments. Either way, change only the highlighted `text`, and make it sound like the user, not a model.",
         "speedy": "strip the AI tells (em dashes, emojis, hype, filler) so it sounds like the user."},
        {"key": "4", "type": "shorten", "label": "Shorten", "hint": "trim ~10-20%", "color": "#a78bfa",
         "apply": "Tighten lightly: trim roughly 10-20%, same meaning and structure.",
         "speedy": "trim it by roughly 10-20%, same meaning."},
        {"key": "5", "type": "mannered", "label": "Mannered", "hint": "AI-mannered prose: say it plainly", "color": "#6d28d9",
         "apply": "Not an outright AI tell, but the passage reads model-written: metaphor where a plain statement belongs, staged openers, not-X-but-Y contrasts, forced triads, one-line closers. If the `humanizer` or the `elements-of-style:writing-clearly-and-concisely` skill is installed, run whichever you have on the passage, both when both are there. Otherwise rewrite it by those rules yourself: say the thing plainly, in the active voice, with concrete words. Read the whole paragraph for voice, but change only the highlighted `text`. Keep the meaning and roughly the length; this key does not ask for a cut.",
         "speedy": "say it plainly, in the active voice, with concrete words; keep the meaning and roughly the length."},
        {"key": "6", "type": "expand", "label": "Add detail", "hint": "thin / vague — expand it", "color": "#16a34a",
         "apply": "The passage is thin or vague. Add the obvious missing specifics or a data point.",
         "speedy": "add the obvious missing specifics or a data point."},
        {"key": "7", "type": "source", "label": "Source?", "hint": "unsupported stat/claim — verify/cite", "color": "#0d9488",
         "apply": "Check the claim before touching it; this key asks for verification, not a marker. Look in the project's own material (transcripts, data, documents already in the repo). If it holds, keep it and make it more specific. If it is contradicted, correct it. Only when there is nothing to check it against, mark it with a backticked `[source?]`; the backticks matter, because a bare [source?] is Markdown link syntax. Say in your summary which claims you verified, which you could not, and where you looked.",
         "speedy": "check the claim against the project's own material; keep, correct or mark it with a backticked `[source?]`, and say which."},
        {"key": "8", "type": "overstated", "label": "Overstated", "hint": "soften / don't overhype / too harsh", "color": "#db2777",
         "apply": "Soften the claim. Dial back overstatement, hype and over-harsh framing so it is accurate and measured.",
         "speedy": "soften it so it is accurate and measured."},
        {"key": "9", "type": "note", "label": "Note...", "hint": "freeform: exact wording, reorder, etc.", "color": "#9ca3af",
         "prompt": "Instruction for this passage:",
         "apply": "Do exactly what `note` says. It is the user's own instruction: exact replacement wording, a reorder, a restructure, a formatting change. A note phrased as a question gets an answer in your summary, and the smallest edit that fits."}
      ]
    }
    """
}
