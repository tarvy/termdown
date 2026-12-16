# TermDown

`termdown` lets you preview Markdown files in a dedicated pane in Rex. Click a Markdown path in any Rex pane and a rendered preview opens in a pane beside it. TermDown lays out and draws each page itself, then shows it in the terminal using the kitty graphics protocol. Its colors follow your Rex theme automatically, including when you switch themes or between light and dark.

<p>
  <img src="docs/preview-dark.png" alt="TermDown preview in a dark terminal theme" width="49%">
  <img src="docs/preview-light.png" alt="TermDown preview in a light terminal theme" width="49%">
</p>

## Features

- **Click to preview.** Click any Markdown path in any Rex pane, from `ls`, `git status`, a build log or a coding agent's reply, and the rendered page opens beside it. Click another and it opens in its own pane.
- **Real typography in the terminal.** Proportional fonts, true heading sizes, tables with header rows, syntax-highlighted code, task lists, footnotes, GitHub alerts like `[!NOTE]` and `[!WARNING]`, and frontmatter shown as a compact table.
- **Everything GitHub renders.** GitHub Flavored Markdown, the same safe HTML GitHub allows (centered logos, `<details>` sections, light and dark `<picture>` variants, side-by-side images), Mermaid diagrams, animated GIFs, SVGs and inline images.
- **A document, not a picture.** Select and copy text, copy code blocks with one click, find with `/` or Cmd-F, follow links and anchors with back and forward history, scroll wide code and tables sideways, and zoom.
- **Edit beside the preview.** Press `e` to open the file in your own editor in a pane beside the live preview, or `E` to edit in the preview's own pane. With Neovim the preview follows your cursor and shows unsaved text. TermDown never writes your Markdown file.
- **Matches your Rex theme.** Every color comes from your current Rex theme and updates when you switch themes or between light and dark.
- **Stays in sync.** The preview reloads when the file changes and keeps your place, so you can watch a plan or README update as you or an agent edits it.
- **Works with coding agents.** One command teaches Claude Code, Codex, Pi, OpenCode, the Devin CLI and cursor-agent to open the Markdown they write for you in a preview.
- **PDFs too.** `termdown report.pdf` shows a PDF as designed, page by page, with selection, find and review marks.
- **HTML pages too.** `termdown report.html` shows an HTML report or slide deck as WebKit renders it, with its CSS, images and scripts, and you can scroll it, select text and review it with the same marks and passes. See [HTML pages](#html-pages).
- **Leaves everything else alone.** Markdown files opened from Finder or any other app still open in your usual editor.

## Requirements

- macOS 14 or later
- Rex
- Xcode Command Line Tools with Swift 6.2 or later. The formula builds from source.
- Apple silicon or Intel. Every change is built on both before it is merged.

## Install

```
brew tap tarvy/termdown https://github.com/tarvy/termdown
brew install termdown && termdown setup
```

The formula lives in this repository, in `HomebrewFormula/`, so the tap is the project repo itself and there is no separate tap repository. Tapping with the URL is what makes that work. If you installed an earlier version from `tarvy/tools`, run `brew uninstall termdown && brew untap tarvy/tools` first.

`termdown setup` installs the background handler app and makes it the default handler for Markdown files when you click them in Rex. Clicking a Markdown file in any other app will open it in your normal default Markdown app.

`termdown setup` also adds two bindings to your Rex config (`~/.config/rex/init.lua`, or the file `REX_CONFIG` names). Cmd-F opens TermDown's find in a preview pane and keeps Rex's normal Find everywhere else. Cmd-Shift-R reviews the Markdown file the focused pane is about (see [Review](#review)).

`termdown setup` also saves `$VISUAL` or `$EDITOR` from its environment as the `editor` setting, without asking, when no `editor` setting exists yet and the value names an executable. It prints which editor it saved and how to change it (`termdown config set editor <command>`). If neither is set, the preview asks you to choose an editor the first time you press `e`.

`termdown setup` installs a copy of the handler app, so rerun `termdown setup` after `brew upgrade termdown`.

## How it works

- A click on a Markdown path in a Rex pane opens the preview beside that pane.
- Opens from any other app are forwarded to the Markdown app you used before running `termdown setup`.

## Agents

Coding agents can open Markdown deliverables in a Rex preview pane. Run:

```
termdown agents install
```

This writes three small skills, `termdown`, `termdown-review` and `termdown-speedy-review`, into each supported agent's skills directory, only where that agent is already installed:

| Directory | Agents |
| --- | --- |
| `~/.claude/skills/` | Claude Code |
| `~/.agents/skills/` | Codex, Pi, OpenCode, Devin CLI |
| `~/.cursor/skills/` | cursor-agent |

`termdown` tells the agent to run `termdown open FILE` after it writes or substantially updates a Markdown file for you. The preview opens beside the pane focused in Rex and reuses that tab's preview.

`termdown-review` starts an interactive review of a draft and applies each pass you send. In Claude Code, `/termdown-review path/to/draft.md` starts one directly; asking to review or mark up a draft in TermDown works too. The skill holds the steps to start a review, so it doesn't depend on the agent picking the right guide, and it tells the agent not to open a browser reviewer instead.

`termdown-speedy-review` starts a review in speedy style (below) when you ask for a speedy or quick review.

The skills are personal skills in your home folder, so they work in every project and directory with nothing to add per repository. A new Claude Code session picks them up, or run `/reload-skills` in one that is already open. The detailed guidance ships in the binary (`termdown agent-guide`, `termdown agent-guide review`), so upgrading TermDown updates it without rewriting the skills.

When you ask an agent to change how TermDown edits, it runs `termdown config set editor <command>` or `termdown config set edit-mode split|here` instead of editing `config.json`. Agents do not open editor panes or run `termdown edit` unless you ask. If you save a file an agent is also writing, the agent's next write is refused because the file changed, and it re-reads the file rather than overwriting your saved changes.

### Pairing agents with a preview

Each preview is an IDE that Claude Code can connect to with `/ide`: text you highlight in the preview shows up in the session, and the session can read the open file. Several Claude Code sessions can be connected to one preview, so the preview decides which of them get your highlights.

- **By default, the agent that opened the preview.** When an agent runs `termdown open`, its own session gets that preview's highlights and other sessions don't, once that session is connected. Claude Code connects when a session starts (`termdown claude`) or when you run `/ide`, so a session that was already running when the preview opened needs `/ide` and the termdown preview picked from the list. The agent tells you this next to the file path. A preview you opened yourself, by clicking a file, sends to every connected session. `termdown config set agent-pairing all` sends every preview to every connected session; `ask` asks in the preview when a second session connects.
- **Choose with `A`, or Select agent in Rex's command palette (Cmd-Shift-P).** The preview lists the connected sessions by their pane titles, plus All connected agents and Start a new agent beside this preview. Your choice lasts while the preview is open. `a` (ask the agent) and the review handoff go to the chosen session too.
- **Start a session that never needs `/ide`:** in a Rex pane, run

  ```
  termdown claude
  ```

  It starts Claude Code connected to every preview this pane opens, now or later: the session gets their highlights and can take a review from any of them. `termdown claude notes.md` opens that file's preview first. Arguments after `--` go to Claude Code, and `termdown config set agent <command>` runs something else, such as `claude --model opus`. To make it your usual way in, wrap it in a shell function, for example `cc() { termdown claude -- "$@"; }`.

`termdown claude` starts a small background process for the pane, the pane bridge, and pins Claude Code to it through `CLAUDE_CODE_SSE_PORT`. The bridge shows up in `/ide` as plain `termdown`. It joins each preview the pane opens and introduces the session by its own process ID, so the preview pairs with it exactly as if you had run `/ide`, and it passes the preview's selection on. It ends when Claude Code does. A preview identifies each connected session from the process ID Claude Code reports and the `REX_BLOCK` in that process's environment. A session that was not started this way connects with `/ide`; if its preview closes, the port goes with it, so run `/ide` again.

To teach only some agents, name them: `termdown agents install claude cursor`. The names are `claude`, `codex` and `cursor`; `pi`, `opencode` and `devin` also pick the shared `~/.agents` directory. `remove` and `status` take the same names, and with none they cover every agent.

`termdown agents status` shows each directory as current, outdated, missing, skipped or foreign. `termdown agents remove` deletes only skills that TermDown installed. `termdown setup` lists the agents it found that don't have the current skill yet and asks once, with Enter meaning yes; when every agent it found is current, it asks nothing. `termdown uninstall` removes them.

## Editing

Press `e` in a preview to edit the file it shows, in your own editor, without leaving Rex. TermDown never writes your Markdown file; the editor does.

There are two modes:

- **Split** (the default). The editor opens in a Rex pane on the left of the preview, at 50% width, with focus. The pane is labeled `termdown-editor`.
- **Here.** The editor temporarily takes over the preview's own pane, and the preview comes back when the editor exits.

<p>
  <img src="docs/edit-split.gif" alt="A new list item typed in Neovim beside the TermDown preview appears in the preview as unsaved text while it is typed" width="100%">
</p>

`e` runs the mode set by `edit-mode` (`split` unless you change it). `E` (Shift-E) runs the other mode. The editor opens at the line of the current selection, or at the line at the top of the view. `,` opens a picker listing the editors TermDown finds on your `PATH`. Tab in the picker switches the mode, and choosing an editor saves it as the `editor` setting together with the mode shown.

<p>
  <img src="docs/editor-picker.png" alt="The Choose an editor picker in TermDown, listing Neovim, Vim, nano and VS Code with the edit mode and key hints" width="100%">
</p>

### Choosing the editor

TermDown uses the first of these that names an installed editor:

1. The `editor` setting.
2. `$VISUAL`, then `$EDITOR`, from TermDown's own environment.
3. `$VISUAL`, then `$EDITOR`, from your login shell.

If the `editor` setting names a command that cannot be found, TermDown stops there and shows a message instead of trying the others. If none of the three is set, pressing `e` opens the picker. The setting may include arguments, such as `nvim -u NONE`. TermDown recognizes the editor from the command name; set `editor-kind` to override that. `termdown config` shows which editor is in use and where it came from.

| Editor | Command names | Where it runs | Preview sync |
| --- | --- | --- | --- |
| Neovim | `nvim` | Rex pane | Live |
| Vim | `vim`, `vi`, `view` | Rex pane | Refresh on save |
| Helix | `hx`, `helix` | Rex pane | Refresh on save |
| Emacs | `emacs`, `emacsclient` | Rex pane, in a terminal | Refresh on save |
| nano | `nano` | Rex pane | Refresh on save |
| micro | `micro` | Rex pane | Refresh on save |
| Kakoune | `kak` | Rex pane | Refresh on save |
| Any other terminal editor | anything else | Rex pane | Refresh on save |
| VS Code | `code`, `code-insiders` | Outside Rex | Refresh on save |
| Cursor | `cursor` | Outside Rex | Refresh on save |
| Zed | `zed` | Outside Rex | Refresh on save |
| Sublime Text | `subl` | Outside Rex | Refresh on save |

Every editor opens at the line you were looking at.

### Neovim live sync

Live sync needs Neovim 0.9 or later. With it, the preview and the editor stay linked in both directions:

- The preview follows the editor's cursor.
- The preview shows the editor's unsaved text. If the file also changes on disk while you have unsaved edits, the preview says so and keeps showing your unsaved text.
- Clicking in the preview moves the editor's cursor to that spot.

<p>
  <img src="docs/edit-click-to-jump.gif" alt="Clicking a paragraph in the TermDown preview moves Neovim's cursor line to that paragraph" width="100%">
</p>

TermDown writes the plugin that does this to its own support folder and loads it only into the Neovim it starts, so your own Neovim configuration is not touched. `termdown doctor` checks the installed Neovim version.

### Other editors

Helix and every other terminal editor open at the line and refresh the preview each time you save. VS Code, Cursor, Zed and Sublime Text are launched at the line and never get a pane, and never take over the preview's pane, whichever of `e` and `E` you pressed. The preview stays live and refreshes on save.

### Changes from agents and other tools

If an agent or another program changes the file while you are editing, the preview shows the change as soon as it is on disk. Neovim reloads the buffer on its own when it has no unsaved edits, and asks you what to do when it does. Other editors do their own thing. In Helix run `:reload` (or `:reload-all`) to pick up the change. Vim reloads on focus when `autoread` is set.

### Closing

When the preview closes, the editor pane stays open, because it may hold unsaved work. When the editor exits, the preview stays open, including a preview opened by `termdown edit`.

### Multiple previews

Within one Rex session there is one editor per file. Pressing `e` or `E` in any preview of a file that already has an editor focuses that editor instead of opening a second one. With Neovim, live sync follows the preview where you last pressed `e`.

## Review

Review turns a preview into a markup surface for a draft you are working on with Claude Code. You mark passages, send the marks to the agent as one pass, and the agent revises the file. The preview refreshes when the agent writes.

**Starting.** Press `m` in a preview. Review needs a connected Claude Code session to send to: one that was started with `termdown claude`, or that you connected with `/ide`. When one is connected, the status bar shows a green plug; press `A` to see which session it is. With none connected, `m` says so and review stays off; run `/ide` in the session and pick the termdown preview, or press `A` to start one beside it. A session connected from outside Rex shows the plug, but review needs one in a Rex pane, and `m` says so. With several sessions connected and none chosen, `m` opens the picker (a review goes to exactly one session, so there is no All connected agents row). Review stays on, pass after pass, until you press `m` again to end it.

**From the agent's pane.** Press Cmd-Shift-R in any Rex pane (or run Review Markdown in This Pane from the command palette) to review the Markdown file that pane is about, without asking the agent to open it. TermDown reads the pane's text and its Claude Code session's transcript and lists the files it finds, best guess first: the ones named on screen (the one printed last on top), then the ones the session edited, then the ones it read. A relative path is resolved from the folder the session works in now, and a partial path such as `day-1/thread.md` is matched to the file it ends. One candidate opens straight away. With several, Rex asks which; the second row switches between reviewing the file and only opening its preview. `rex do termdown_review_pane list=true` prints the candidates, `first=true` takes the top one without asking and `open=true` starts in open mode.

**Marking.** While review is on, an `IR` badge leads the status bar, followed by the file's folder and name, and the right side shows a legend of the numbered marks, how many you have made and the review keys. As the pane narrows, the labels shorten (`Del`, `Awk`, `Trim`, `Manner`, `Src?`, ...), then fewer keys show, then only the digits; the folder and file name give way first. Select text, then press `1` to `9`, or click a number in the legend. `9` is a note: a dialog opens over the page, quoting the passage, and you type the instruction for it. The note wraps across lines as you type; Enter adds it and Esc cancels. Clicks do nothing while the dialog is open, and the wheel still scrolls. The mark colors the passage. `U` removes the last mark, and `x` clears the marks inside the selection.

**Typing edits.** Press `i` to edit the draft in place while review is on: what you type is underlined faintly until you send the pass, and `Cmd-B`, `Cmd-I` and `Cmd-K` make the selection, or the word at the caret, bold, italic or a link (`Cmd-K` asks for the URL, adds `https://` when you leave the scheme off, and `Esc` cancels).

**Outlining.** While you edit in place, with review on or off, lists work like an outline. Tab and Shift-Tab indent or outdent the list item under the caret, with everything nested in it; outside a list, and in a code block, Tab still types a tab. Option-Up and Option-Down move the list item past its sibling, or outside a list move the paragraph, heading, quote, code block or table past its neighbour. Enter on an empty nested item steps it out one level. A selection across several items or blocks acts on all of them, and numbered lists are renumbered. Each key is one undo step, and marks move with their text; a mark that cannot is removed, and the bar says so.

**The marks list.** `M` opens a list of every mark with its type and passage.

| Key | Action |
| --- | --- |
| Up, Down, j, k | Move through the marks |
| Enter | Select that passage and scroll to it |
| x | Delete the mark |
| 1-9 | Change the mark's type |
| n | Edit the mark's note |
| w | In speedy review, send the mark now |
| Esc, M | Close the list |

**Sending.** `s` sends the marks, and anything you typed, as one pass. Review stays on with the marks cleared, so you can mark the revision as the next pass without pressing `m`; that pass holds only what you mark and type after this one. Press `m` when you are done to end review. Each pass stands alone: the agent applies it and carries on with the conversation, so you can keep talking to it between passes. Pass numbers carry on for the same draft. TermDown pastes the pass into the agent's prompt and presses Enter, but only when that pane is at an idle, empty prompt. An agent that is still working with an empty prompt gets the pass queued, as Claude Code queues any message. A pass is refused only when the agent's pane shows a dialog or holds text you have started typing there (a link on screen, such as the `[Image #1]` Claude Code shows for a pasted screenshot, does not count): then nothing is written and the bar says `Agent is busy or has unsent text: finish there, then press s again`. Review stays on with your marks, and you press `s` again when the agent is ready. If the paste does not show in the prompt, or a dialog opens just as it arrives, Enter is not pressed and the bar says the pass was written but not submitted. Review never falls back to the clipboard.

**Speedy review.** Press `w` while viewing to turn speedy review on, and `w` again to turn it off. With review off, `w` starts a review in speedy style; in a standard review it switches to speedy and keeps the marks. While it is on, the document's text takes a slight red tint and the `Speedy` badge is a red pill with a flickering flame, so you can tell at a glance. Turning it off leaves review on with its marks, back in standard style; `m` still ends review. `w` toggles only while viewing: while you edit in place it types, as before. `termdown config set review-style speedy`, or `termdown review --speedy FILE` for one review, also starts reviews in speedy style. Speedy review sends the marks themselves instead of a pass file. The agent gets one short message with each mark's type, line, note and quoted passage, and nothing else to read: it answers a question in its reply without editing, and makes only the edits the marks ask for. `w` pressed right after a mark sends that mark, and `w` with a mark in the selection sends the one in the selection; review stays on with the rest, and another `w` while one is on its way waits its turn. Any other `w` turns speedy off. In the note dialog, Ctrl-Enter adds the note and sends it. While you edit in place, a mark leaves the caret beside the marked text rather than selecting it, and `w` or `s` pressed right after the mark sends instead of typing. `s` still sends every mark at once, and review stays on; it sends the marks only, so with no marks it has nothing to send even when you typed edits. Each send is logged as a pass, so `D` and the review log work as before, and a send the agent's pane refuses keeps its marks and writes nothing. The badge reads `Speedy`, and the bar says `sending…` while a send is on its way; the preview keeps scrolling meanwhile. Speedy review is for Markdown drafts; PDFs and HTML pages use passes.

**Changes since the last pass.** `D`, with review on or off, writes what changed in the draft since the last pass you sent, with the mark that asked for each change and the marks that got no change, and shows it in a pane to the right of the preview at 40% width. On a first pass it says `No earlier pass to compare against`. Press `D` again to refresh the pane in place; it closes, and its file is removed, when the preview quits or shows another file.

**Marks you have not sent are kept.** They are saved as you make them. If the preview closes or restarts, they come back the next time review starts on that file. `m`, `q` and opening another file would drop them, so the bar asks `Discard 2 marks? y / n` first. Only one preview at a time can review a given file.

**Copying a draft for email.** `O` copies the selection, or the whole document when nothing is selected, as rich text: formatted HTML next to the plain text, so it pastes into Outlook with its bold, links, lists and tables and without the front matter. A link to another file, a path or a heading keeps its text but loses the link, since it would point nowhere in an email. It works with review on or off.

**From the agent.** Run `/termdown-review FILE` in Claude Code, or ask the agent to review the draft in TermDown. The agent runs `termdown review FILE` to start a review of a draft it wrote. It opens the preview, or reuses the one already showing the file, and turns review on. If no session is connected yet, review starts when one connects. If review is already on for that file, nothing changes and the bar says `Review is already on`, except that `termdown review --speedy FILE` switches a review that is already on to speedy review, keeping its marks, and the bar says `Speedy on: s sends all, w turns speedy off`. A plain `termdown review FILE` never switches it back; `w` in the preview does. If the preview is showing a different file and you have unsent marks, you are asked before it switches.

**Own pane only.** An agent works only in the tab of its own pane (`$REX_BLOCK`, shown by `rex whoami --json`) and runs termdown from its own shell, so the preview opens beside it. `termdown review --check FILE` judges that tab alone and changes nothing. It prints `REVIEW:` (`READY`; `OPEN`, under review in a preview in this tab; `LOCKED`, under review in a preview in another tab or session; `NO_REX`; `NO_FILE`), `PREVIEW:` (`here` when a preview in this tab shows the file, `none`, or `unknown`), `CONNECTED:` (whether this pane's agent is connected to that preview through `/ide`) and the `NEXT:` step. Agents say a draft is open only after it prints `PREVIEW: here`. When `CONNECTED:` is not `yes`, the agent types `/ide` into its own prompt without sending it, so you press Enter and pick the termdown preview.

## Remote hosts

TermDown previews Markdown files that live on another machine, when the pane naming them belongs to a Rex server on a host in `rex hosts`. TermDown runs on this Mac and reads the file over Rex, then draws the page in a pane opened beside yours on that host.

**Starting.** Press Cmd-Shift-R in a pane on the host, as you would in a local pane. TermDown finds the server that holds the pane by itself, lists the files that pane is about, and opens the one you pick. From a shell on this Mac, name the host and the pane to open beside: `termdown open --server build-host --block BLOCK FILE`, or `--session SESSION` for that session's focused pane. `termdown open build-host:/path/plan.md --block BLOCK` is the same thing, written as `rex cp` writes it; TermDown reads it that way only when `build-host` is a label in `rex hosts` and no file of that name exists on this Mac. FILE is a path on the host: absolute, `~/…`, or relative to the pane's working directory. Opening a file that already has a preview in that window shows that preview again, unless you pass `--new`. With `previews` set to `single`, a remote preview does not switch to another file: TermDown opens a new preview and says so.

**What the host needs.** Python 3.8 or later on the login shell's `PATH`, and a Rex server with API revision 23 or later that allows copying files (not started with `--no-fs`). An older server is refused with a message that names its revision. The first time, TermDown copies a small helper to `~/.cache/termdown/` on the host and leaves it there for later previews. `termdown doctor` names the file; remove it by hand if you stop previewing files on that host. If python3 is missing or too old, Cmd-Shift-R says so and opens nothing.

**What works.** Reading, scrolling, find, selection and copy, links to URLs and, with `link-schemes`, to other apps (they open on this Mac), zoom, and images the document references (`png`, `jpg`, `jpeg`, `gif`, `webp` and `svg`, up to 20 MiB each and 100 per document). When the file changes on the host, the preview updates. If the file is deleted, the preview keeps the last copy and says so. Pages cross the network as images, so a large page redraws more slowly than it does locally.

**Not available yet.** For a file on a remote host:
- Editing (`e`, `E`, `,`, `i`) says `Editing files on build-host isn't available yet`. Clicking text does nothing. Clicking a task box says the same and leaves it as it is.
- Review (`m`, `M`, `s`, `w`, `1`–`9`) says `Review isn't available for files on build-host yet`. Cmd-Shift-R in a remote pane and `termdown review --server …` open a plain preview, or show the one already open, and the bar says the same.
- `D` says `Changes since the last pass need review, which isn't available for files on build-host yet`.
- Pairing an agent (`a`, `A`, Cmd-L) says `Agents can't pair with a preview of a file on build-host yet`.
- A link to another Markdown file on the host says to open it with Cmd-Shift-R in a pane that names it.
- HTML pages on the host cannot be previewed.
- Cmd-clicking a path printed in a remote pane does not reach TermDown with its host, so it cannot open the file. Use Cmd-Shift-R in that pane instead.
- Restart TermDown, from the command palette, restarts only this Mac's previews.
- Cmd-F reaches a remote preview only when the host runs Linux. On other hosts it opens Rex's Find; press `/` in the preview instead.

While a remote preview is open, the host has a Rex session named `termdown` that holds its tunnel, and it may show in that host's sidebar. TermDown closes it when the last preview on that host ends.

**Cleaning up.** Pressing `q` in the preview, or closing its pane, ends everything TermDown started for it. If a preview ends without cleaning up (its process was killed, say), `termdown doctor` reports it, and prints the command that closes its tunnel when one is left. Once nothing of the preview is left, doctor removes the record.

## PDFs

`termdown file.pdf`, `termdown view file.pdf` and `termdown open file.pdf` show a PDF, as does a link to one in a Markdown preview. Pages are drawn by Apple's PDFKit, stacked with a small gap and fitted to the pane's width, and they reload when the file changes.

`j`, `k`, the wheel, `d`, `u`, Space and `b` scroll; `]` and `[` (or Right and Left) move a page; `g` and `G` go to the start and end. Drag to select text, double-click for a word, triple-click for a line; `y` or Cmd-C copies. `/` or Cmd-F finds, `n` and `N` step through the matches. `h` or Backspace returns to the Markdown file a link came from.

Review works as it does for Markdown: `m`, then select and press `1` to `9`, `M` for the marks list, `U`, `x` and `s`. A mark remembers its page and the passage, and the pass names each one as `@file page N`. A PDF cannot be edited in place, so the agent is asked to edit the PDF's source. When the PDF changes, each mark is found again by its text, first on its own page and then anywhere; a line break or hyphen added by rewrapping does not stop a match. A mark whose text is gone is kept, shown as `p3?` in the marks list and named on the bar, and comes back if a later version has the text again.

Not yet for PDFs: zoom, links and annotations inside the PDF, typing edits (`i`), asking the agent (`a`), changes since the last pass (`D`), and editing a note or type from the marks list.

## HTML pages

`termdown report.html` (or `termdown view report.html`, or `termdown open report.html`, which always opens a pane of its own) shows a local HTML page in the pane: a report or a slide deck an agent wrote. WebKit renders the page in a window just off the left edge of your displays, where nothing shows, and TermDown captures it and draws it into the pane. Only the parts of the page that change are sent, a scroll moves the picture the terminal already has, and capturing runs fast only after your input, slows for a page that animates by itself, drops to once a second once nothing changes, and stops while the terminal is not taking frames. The page reloads when the file changes and keeps its scroll position.

- `j`, `k`, the arrows, `d`, `u`, Space, `b`, Page Up, Page Down, `g`, `G`, Home and End scroll; the wheel scrolls whatever is under the pointer. Arrows, Space, Page Up, Page Down, Home, End and Enter go to the page first, so a deck can use them, and scroll only when it does not.
- Drag selects text, double-click a word and triple-click a paragraph; `y` copies, Cmd-A selects all, Esc clears.
- A click goes to the page. Web and mail links open in your browser or mail app, links to other HTML files in the same folder open in the pane, and other local files open only when they are safe to open (images, PDFs, plain text). Links to other apps follow the `link-schemes` setting, as in [Links](#links). Only your own click follows a link: a page cannot follow one, redirect itself, open a window or open any other kind of link by itself.
- `r` reloads, `?` lists the keys, `q` quits.

**Review.** `m`, `1` to `9`, `U`, `x` and `s` work as in [Review](#review): marks color the page with the CSS Custom Highlight API, so the page's own HTML is never changed. A mark remembers its passage by the quoted text, up to 32 characters around it and the CSS path of the element holding it, so it is found again after the page reloads; marks whose text is gone are reported in the bar. A pass names the file, and for each mark the quote, its heading and CSS path, and the line where its words first appear in the source; quoted text is labelled as page content, not instructions. `A` picks which connected agent reviews go to. After a pass review stays on with the marks cleared, as for Markdown. With review on, a link to another page in the folder opens only when no marks are unsent, and following it ends review; with unsent marks the bar says `End review (m) before leaving this page`.

Not yet for HTML pages: find, zoom, editing, the marks list, `D`, `termdown review` (open the page and press `m`), a link to a page from a Markdown preview (it opens as any other local file does) and `termdown open` reusing a preview. Pages load from disk only: the page's requests to the network (images, scripts, fetches, sockets, frames) are blocked, WebRTC and DNS prefetching are switched off, and it reads files only from its own folder.

## Commands

### Setup
```
termdown setup
```
macOS may ask you to confirm the change of default app for Markdown files.

### Doctor
```
termdown doctor
```
`termdown doctor` diagnoses the installation: handler app, highlighting and diagram resource bundles, and default handler registration. It also reports the editor TermDown would use, where it came from, its kind and whether it syncs live or refreshes on save, plus the current `edit-mode`. For Neovim it checks the version and reports whether live sync is supported (0.9 or later). If the `editor` setting names a command that cannot be found, doctor reports a failure. For remote hosts it reports each host's helper (current, outdated or not installed) and any preview that ended without cleaning up, with the command that closes a tunnel left open.

The handler log is at `~/Library/Application Support/termdown/handler.log`.

### View Files
```
termdown view <file>
```

### Open Files
```
termdown open <file>
```

### Config
```
termdown config
termdown config get <name>
termdown config set <name> <value>
termdown config unset <name>
```
`termdown config` shows each setting with its effective value and whether it comes from a setting, a default or detection, then how the editor resolves and which editors it found. `get` prints one value, `set` validates and saves it, and `unset` removes it. The names are `previews`, `edit-mode`, `editor`, `editor-kind`, `agent-pairing`, `agent`, `review-style` and `link-schemes`; see [Settings](#settings).

### Edit
```
termdown edit [--here] [--line N] <file>
```
Opens the file's preview, or reuses the one that is already open, then starts editing from it. `--here` runs the mode other than your `edit-mode`, as `E` does. `--line N` starts the editor at line N (the default is 1).

### Review
```
termdown review <file>
```
Opens the file's preview, or reuses the one that is already open, then turns review on there. It exits once the preview has the request. See [Review](#review).

### Uninstall
```
termdown uninstall && brew uninstall termdown
```
`termdown uninstall` removes the handler app, restores the previous Markdown handler and removes its bindings from your Rex config. It also deletes TermDown's support folder, which holds the Neovim plugin, its sockets and sidecars, the editor files and your settings. macOS may ask you to confirm the change of default app for Markdown files.

## Settings

Change settings with `termdown config`, the editor picker (`,`) or `termdown setup`. Editing `~/Library/Application Support/termdown/config.json` by hand also works, but is never required.

| Name | Values | Default | Meaning |
| --- | --- | --- | --- |
| `previews` | `perFile`, `single` | `perFile` | `perFile` gives each file its own preview pane. `single` keeps one preview per tab that switches to each file you open. |
| `edit-mode` | `split`, `here` | `split` | What `e` does: edit beside the preview, or in the preview's pane. `E` does the other. |
| `editor` | a command | none | The editor to use, with any arguments. When unset, TermDown uses `$VISUAL` or `$EDITOR`. |
| `editor-kind` | `neovim`, `vim`, `helix`, `emacs`, `nano`, `micro`, `kakoune`, `vscode`, `cursor`, `zed`, `sublime`, `terminal` | detected | Overrides how TermDown treats the editor, for a wrapper script or an unusual command name. |
| `agent-pairing` | `opener`, `all`, `ask` | `opener` | Which connected Claude Code sessions get a preview's highlights: the one in the pane that opened it (every session when none is), all of them, or ask when a second connects. `A` overrides it for one preview. See [Pairing agents with a preview](#pairing-agents-with-a-preview). |
| `agent` | a command | `claude` | What `termdown claude` and Start a new agent run. |
| `review-style` | `standard`, `speedy` | `standard` | How a review sends: `standard` sends each pass as a file for the agent to read; `speedy` sends the marks themselves in one short message, and `w` sends one mark at a time (see Speedy review). `w` in the preview turns speedy on or off for the review that is on. |
| `link-schemes` | scheme names, comma-separated, or `*` | none | Which links may open another app, beyond web and mail links, when an app on this Mac is registered for them. `*` allows any such scheme except shares and remote logins. See [Links](#links). |

```
termdown config set editor nvim
termdown config set edit-mode here
termdown config unset editor
```

`config set editor` fails if the command cannot be found.

## Mouse

- Wheel scrolls. Shift+wheel or a sideways swipe scrolls a wide code block or table.
- Click follows a link, opens or closes a details section, or copies a code block with its Copy button.
- Click a task list box (`- [ ] thing`) to tick it, and again to clear it. TermDown changes only that box in the file, `[ ]` to `[x]` and back, and the preview redraws from the saved file. It reads the file again first: if the box's line has changed since the preview drew it, for example while you type in an editor beside it, the file is left alone and the bar says `File changed on disk: task left as it is`. Boxes stay as they are while you edit in place (a click there moves the caret), while an editor syncs the file live, and in a preview of a file on another host.
- With Neovim beside the preview, click also moves the editor's cursor to the spot you clicked.
- Drag selects text. Double-click selects a word, and triple-click selects a paragraph, list item or table cell.

<p>
  <img src="docs/copy-code-block.gif" alt="Clicking the Copy button on a code block in TermDown copies the code" width="100%">
</p>

## Links

- Links to other Markdown files and to PDFs open in the preview. Backspace goes back.
- Web and mailto links open in your browser or mail app.
- Links to local files open only when the target is an image, audio or video, or plain text. Scripts, apps, HTML, and SVG are blocked.
- Links that open another app, such as `vscode://`, `obsidian://`, `slack://`, `zoommtg://` or a scheme your own app registers, are off until you name their schemes: `termdown config set link-schemes vscode,obsidian`. Such a link then opens when you click it, if an app on this Mac is registered for the scheme; otherwise the status bar says `No app on this Mac opens myapp: links`. A scheme you have not named says `myapp: links are off` and how to turn it on. `*` allows every scheme an app is registered for, except shares and remote logins (`smb`, `afp`, `nfs`, `ftp`, `sftp`, `ssh`, `telnet`, `vnc` and the like), which open only when named. `javascript:`, `vbscript:`, `data:`, `blob:` and `about:` links never open.

Why off by default: a preview shows Markdown you may not have written, and TermDown opens a link the moment you click it, without asking first as a browser does. A link's text can say anything, so a click could otherwise start a call, join a meeting, mount a share or hand an app a crafted request. Naming the schemes you use keeps that to apps you chose.

## Keys

| Key | Action |
| --- | --- |
| j, Down | Scroll down |
| k, Up | Scroll up |
| d | Scroll down half a page |
| u | Scroll up half a page |
| Space, Page Down | Scroll down a page |
| b, Page Up | Scroll up a page |
| g, Home | Top |
| G, End | Bottom |
| Tab, Shift-Tab | Focus the next or previous link, details section, task box, code block or wide table |
| h, l, Left, Right | Scroll the focused code block or table sideways |
| Enter | Follow the focused link, open or close the focused details section, tick or clear the focused task box, or copy the focused code block |
| c | Copy the focused code block |
| Esc | Close find, then clear the selection, then clear focus |
| Backspace, h | Go back |
| L, Shift-Backspace | Go forward |
| /, Cmd-F | Find (Cmd-F works through the Rex binding that `termdown setup` installs) |
| n, N | Next or previous match |
| y, Cmd-C | Copy the selection as plain text |
| Y | Copy the selection as Markdown |
| O | Copy the selection, or the whole document when nothing is selected, as rich text for pasting into Outlook |
| Cmd-A | Select everything |
| +, -, 0 | Zoom in, zoom out, reset zoom |
| e | Edit the file in the mode set by `edit-mode` (beside the preview by default) |
| E | Edit in the other mode |
| , | Choose the editor |
| Tab, Shift-Tab | While editing: indent or outdent the list item, with everything nested in it |
| Option-Up, Option-Down | While editing: move the list item or block past its neighbour |
| a, Cmd-L | Paste the selection into the paired agent's prompt, unsent |
| A | Choose which agent gets highlights, or start one beside the preview (also Select agent in Rex's palette) |
| m | Start or end review (needs a connected Claude Code session) |
| 1-9 | With review on, mark the selection; 9 asks for a note |
| U | Remove the last mark |
| x | Clear the marks inside the selection |
| M | List the marks: Up and Down (or j and k), Enter, x, 1-9, n, w (speedy), Esc or M |
| w | In speedy review, send one mark now: the one in the selection, or else the last made; review stays on |
| s | Send the marks to the agent as one pass; review stays on for the next pass until `m` ends it; in speedy review, the marks only, not your typed edits |
| D | Show what changed since the last pass sent, in a pane to the right |
| r | Refresh: reload the file and re-read the theme |
| ? | Show all keys and mouse actions |
| q, Ctrl-Q, Ctrl-C | Quit |

## Credits

Vendored libraries and their licenses are listed in `Sources/TermDownRender/Resources/THIRD_PARTY_NOTICES` (highlight.js) and `Sources/TermDownMermaid/Resources/mermaid/THIRD_PARTY_NOTICES` (mermaid).

## Releasing

The formula is `HomebrewFormula/termdown.rb`, in this repository. It pins a tag and the commit that tag points at, so a release takes two commits: the code, then the formula.

1. Set `termDownVersion` in `Sources/TermDownCore/Version.swift` to X.Y.Z and commit it. This is the code commit.
2. Tag that commit: `git tag termdown-vX.Y.Z`.
3. Run `scripts/release.sh X.Y.Z`. It checks that `Version.swift` and the tag agree, then writes `HomebrewFormula/termdown.rb` pinned to the tag and its commit.
4. Commit `HomebrewFormula/termdown.rb`. The tag stays on the code commit from step 1.
5. Push the commits and the tag to `tarvy/termdown`.

To test the formula before tagging, run `scripts/release.sh --local X.Y.Z`. It writes a formula pinned to `HEAD` with a `file://` URL to `$TMPDIR/termdown.rb`. That formula is for local testing only.
