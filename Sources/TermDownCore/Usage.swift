import Foundation

public let commandUsage = """
  Usage: termdown <command> [arguments]

  Commands:
    view <file>   Render a Markdown or PDF preview in this pane
    open [--new | --replace] <file>
                  Open a Markdown or PDF file in a preview pane. --new always
                  opens a new pane. --replace updates the preview this pane
                  opened last.
    edit [--here] [--line N] <file>
                  Open the file's preview and edit it in your editor. --here
                  edits in the preview's own pane. --line N starts at line N.
    review [--check] [--speedy] <file>
                  Open the file's preview with review on: mark the draft up and
                  send each pass to the connected Claude Code session.
                  --speedy sends the marks themselves instead, one at a time
                  (w) or all at once (s). --check judges only this pane's tab:
                  READY, OPEN, LOCKED, NO_REX or NO_FILE, whether a preview
                  here shows the file, and whether this pane's agent is
                  connected to it. It changes nothing.
    claude [<file>] [-- <agent arguments>]
                  Start Claude Code (the agent setting) in this pane, connected
                  to every preview this pane opens, now or later, with no /ide.
                  With <file>, open its preview first.
    config [get|set|unset <name> [value]]
                  Show or change settings: previews, edit-mode, editor,
                  editor-kind, agent-pairing, agent, review-style,
                  link-schemes
    setup         Install the handler app and register it
    uninstall     Remove the handler app and restore previous handlers
    doctor        Diagnose the installation
    agents <install|status|remove> [claude|codex|cursor ...]
                  Manage the coding-agent skill that opens previews, for every
                  agent found or only the ones named
    agent-guide [review]
                  Print guidance for coding agents; `review` prints how to
                  start a review and apply a pass.
    -v, --version Print the version
    --help        Show this help
  """
