# Remote panes: previews beside panes on other Rex servers

Draft 2026-12-03.

## Intent

The Rex app on this Mac shows panes from several Rex servers: the Mac's own, and the remote hosts that `rex hosts`
lists. termdown only works for panes on the Mac's own server. Cmd-Shift-R ("Review Markdown in This Pane") in a pane on
a remote server fails with `termdown: could not read the pane block:…`, because `termdown pane-files` asks the local
server about a block that lives on another one. The owner wants termdown, installed only on this Mac, to work in any
Rex session whichever server hosts it, the way Rex itself does.

The hard part is that a preview is a terminal program, and a pane's program runs on the pane's server, where termdown
cannot run (it needs WebKit and CoreText). So termdown on the Mac has to draw into a pane that lives on another machine.
This design does that by relaying the pane's terminal through Rex back to a viewer running on the Mac.

## Goals

- Cmd-Shift-R in a pane on any reachable Rex server finds that pane's Markdown file, from the pane's screen and its
  Claude Code session as today, and opens a live preview beside that pane.
- `termdown open` can name a file on a remote server and the pane to open beside.
- The preview follows edits to the remote file, and to the images it shows.
- The preview looks like a local one: this Mac's Rex theme, the pane's size, the remote path and host in its header.
- Every failure the user can hit says what went wrong and what to do, in Rex's action error or in the preview's bar.

## Non-goals (v1)

Each of these gives a clear message instead of failing silently (see [Messages](#messages)).

- Editing a remote file from the preview (`e`, `E`, `,`, `i`).
- Review passes and agent pairing with a remote agent. Cmd-Shift-R on a remote pane opens the preview without review
  and says so. `m`, `M`, `s`, `1` to `9`, `a`, `A`, Cmd-L, `D` and `/ide` are off in a remote preview.
- Clicking a Markdown path in a remote pane. See [Clicked paths](#clicked-paths-in-remote-panes).
- A `termdown` command on remote hosts, so that remote agents could open previews themselves.
- Following a link in a remote document to another remote Markdown file.
- Reusing a remote preview for a different file (`--replace`, `preview-mode single`).

## Anti-goals

- Anything that must be installed or configured by hand on a remote host. The helper is copied on demand.
- A daemon or a launch agent on either side.
- Asking for ssh, Remote Login or keys. Everything goes through the Rex connection the app already has.
- A secret in argv or the environment on the remote, where other users can read `/proc`.
- A local-pane regression. The local path must not get slower or behave differently.
- Real hostnames, tailnet names, user names or home paths in anything committed (fixtures included). Examples use
  `build-host`, `https://build-host.example.net`, `/home/sample` and `/Users/sample`.

## Constraints

What the spike and checks against a real remote server showed. These are facts the design is built on.

- **Where code runs.** An init.lua action runs on this Mac's own server, so `rex.exec` in the Cmd-Shift-R action runs
  termdown on the Mac even when the pane is remote. A `rex do` script runs in the CLI, also on the Mac. Rex has no way to
  run a command on a remote server without a terminal block: anything termdown runs there needs a pane or window.
- **Which server holds a pane.** The action's `ctx` has `session_id`, `block_id`, `client_id` and `origin`, and no
  server. The method that works: ask the local server, then every host from `rex hosts --json` in parallel, with
  `rex -S <label> --timeout 3s api call target.resolve '{"kinds":["block"],"queries":["<block>"]}'`. Resolving the block
  (not the session) also returns its window. A miss returns `status: not_found`; an unreachable host times out.
  `rex hosts --json` lists the same server under several labels (a short label and a DNS-name label with the same
  endpoint), and can list this Mac's own server by its network URL.
- **Server identity.** `rex -S <label> whoami --json` returns in one call the server's `endpoint` URL, `instance_id`,
  `host_id`, `api_revision`, `rex_version`, and the `principal` this Mac's connection has there (for a Tailscale
  connection: `kind`, `transport`, `node`, `login_name`, `remote_addr`, `user_id`).
- **Old servers.** A server at API revision 23 works for everything here: `target.resolve`, the terminal methods
  `format`, `process`, `pwd` and `list_dir`, `rex cp`, `rex run`, and TCP `forward share`. It cannot forward Unix sockets
  (needs 28), sets only `REX_BLOCK` in panes (no `REX_SESSION`, no `REX_SERVER`), and its `block ls` has no `owner`
  field.
- **The relay.** A Mac-side pty bridge, `rex -S HOST forward share --port 0 -s SESSION 127.0.0.1:P` and a Python relay in
  a remote pane carried a working preview end to end: frames, keys, mouse wheel, resize, and `q` (the relay pane closed).
  The forward listens on the remote's 127.0.0.1 only, so any local user on that host can connect to it.
- **Frames.** Every frame crosses the network twice (Mac to server, server to the Mac app). A full page is a large
  image, so a redraw is slower than locally. This is inherent to the design and acceptable.
- **Transport.** shm and file transports fail with EINVAL on a remote terminal. The automatic fallback to direct (`t=d`,
  zlib) works but leaves a "terminal rejected a frame" line in the pane. `TERMDOWN_TRANSPORT=direct` avoids it. Today
  only `SSH_CONNECTION`/`SSH_TTY` select direct automatically (`FrameStaging.transport`).
- **Size.** The remote server sends in-band resize reports (mode 2048) through the relay. The Mac pty needs a non-zero
  size before the viewer starts.
- **Theme.** With `REX_SERVER=<endpoint URL>` (the URL; the label fails TLS there), the remote `REX_SESSION` and the relay
  pane's `REX_BLOCK`, termdown's `rex` calls go to the remote server and it resolves this Mac's Rex theme, which is right
  because this Mac's app draws the pane. `RexPaneDisplayProbe` decides "this Mac's app shows the pane" by
  `transport == "unix"`. On a remote server this Mac's app arrives over `tailscale`, so on a server new enough to report
  `owner` the probe answers `.elsewhere` and the viewer follows the terminal's colours instead. (On revision 23 it answers
  `.local` only because `owner` is missing.)
- **Files.** `rex -S HOST cp :/abs/path dir/` pulls a file atomically and keeps its mtime; a missing file fails with
  `Error: not found: stat …` and exit 1. A server started with `--no-fs` has no `rex cp`. The viewer's own `FileWatcher`
  redraws from a re-pulled copy. Rex has no file-watch API. `com.superlogical.terminal.list_dir` lists a directory on the
  terminal's machine (relative paths resolve from the foreground process's cwd) and works on revision 23.
- **Remote tooling.** python3, perl and stty are present on the tested host; socat and nc are not. python3 was only on
  the login shell's `PATH` (installed by a version manager) and a different, older one was in `/usr/bin`. `rex run`
  without `--shell=none` runs the command through the login shell's environment.
- **Secrets.** `rex run --env` values are "saved with the terminal, not for secrets".
- **Action time.** A config-file action may run for 30 s in total, including waits on other servers. The Cmd-Shift-R
  action's two `rex.exec` calls must fit within it together (see [Deadlines](#deadlines)).
- **Clicked paths.** `rex open FILE` on a remote host downloads the file to the client and opens it with its default app,
  so the handler gets a downloaded copy with no origin. Cmd-clicking a file path printed by a program on a remote host
  does not open it on that host; there is an open Rex feature request for it.

## Approaches

**A. Relay through Rex (chosen).** The viewer runs on the Mac on a pty. A small helper in a pane on the remote server is
that pane's program; it connects back to the Mac through `rex forward share` (a loopback port on the server carried over
the Rex connection to a listener on the Mac) and copies bytes both ways. Needs nothing on the remote but python3, which
termdown copies the helper for. Costs two network crossings per frame.

**B. ssh from the remote back to the Mac.** The remote pane runs `ssh mac termdown view …`. Needs Remote Login on the
Mac and keys on every server, and the Mac must be reachable from them. Rejected.

**C. Show the preview in a session on the Mac's own server.** Mirror the file and open an ordinary local preview, in a
Mac-hosted session. Simple, but the preview is not beside the pane, which is the point. Rejected.

**D. Port the viewer to Linux.** The renderer depends on WebKit and CoreText. Rejected.

## Design

### Overview

```
 this Mac                                                        build-host
 ┌──────────────────────────────────────────────────┐            ┌──────────────────────────────┐
 │ termdown remote-preview (detached, one per view)  │            │ Rex server                   │
 │  ├ listener 127.0.0.1:P (one connection)  ◀───────┼── Rex ─────┼─ forward 127.0.0.1:R         │
 │  ├ rex -S build-host forward share … (child)      │ connection │        ▲                     │
 │  ├ pty ── termdown view (REX_SERVER=endpoint)     │            │        │ TCP                 │
 │  └ mirror ~/Library/Caches/termdown/remote/<id>/  │            │ relay pane: python3 helper   │
 └──────────────────────────────────────────────────┘            │   tty ⇄ framed socket        │
                                                                  └──────────────────────────────┘
```

1. The Cmd-Shift-R action runs `termdown pane-files` as today. It finds that the pane is not on the local server,
   locates the server that holds it, reads the pane through `rex -S`, and runs the helper once on that host (in probe
   mode) to read the Claude Code session and check candidate paths. It prints the candidates and the server.
2. The action passes the server to `termdown open --server …` (or `review`, which opens without review on a remote).
3. `open` checks the host and file, then starts a detached `termdown remote-preview` and waits until it reports ready
   or failed.
4. `remote-preview` listens on the Mac's loopback, starts a `rex forward share` to it, puts a one-time token on the
   remote, splits the pane with the helper in relay mode, accepts the helper's connection, checks the token, mirrors the
   file, and starts `termdown view` on a pty sized to the remote pane. From then on it copies bytes between the pty and
   the connection, re-pulls the file when the helper reports a change, and tears everything down when either side ends.

### Components

New files (names are suggestions; the boundaries are the design):

| Where | Type | Job |
| --- | --- | --- |
| `TermDownCore/RexServer.swift` | `RexServer` | A server termdown talks to: label, endpoint URL, `instance_id`, `host_id`, `api_revision`, and whether it is the local one. `rexArguments` prefixes `-S <label>` for a remote one. |
| `TermDownCore/RexServerLocator.swift` | `RexServerLocator` | Finds the server holding a block: cache, then local, then hosts in parallel. Takes a `ProcessRunning` and a clock, so tests use fake runners. |
| `TermDownCore/RexServerCache.swift` | `RexServerCache` | The per-session cache file, read and written under a lock. |
| `TermDownCore/RemoteHelper.swift` | `RemoteHelper` | The helper script as an embedded string (as `RexFindBinding.lua` and the Neovim plugin are), its content hash, its remote file name, and the install step. |
| `TermDownCore/RelayProtocol.swift` | `RelayFrame`, `RelayControl`, `RelayFrameReader` | Frame encoding and decoding, the control messages as `Codable` enums, the handshake checks. Pure, fully unit-tested. |
| `TermDownCore/RemotePaneFiles.swift` | `RemotePaneFacts` | The probe request built from the pane's text, and the probe answer turned into the `exists`, `resolve` and `search` closures `PaneFiles.rank` already takes. |
| `TermDownCore/RemoteMirror.swift` | `RemoteMirror` | Mirror paths, which images a document references, the `rex cp` calls that pull them. |
| `TermDownCore/RemotePreviewRecord.swift` | `RemotePreviewRecord` | The state file one `remote-preview` keeps, read by `doctor`. |
| `termdown/RemotePreviewCommand.swift` | `RemotePreviewCommand` | The hidden `termdown remote-preview` process: listener, forward child, helper launch, handshake, pty, pump, teardown. |
| `termdown/RelayPump.swift` | `RelayPump` | The byte pump between the pty and the socket, with control-message handling, on one dispatch queue. |

Existing files that change:

| File | Change |
| --- | --- |
| `termdown/PaneFilesCommand.swift` | Resolve the block locally first; if not found, locate the server, run the same three reads with `-S`, run the helper probe, rank with remote facts, add `server` to the JSON. Factor the read-and-rank body so local and remote share it. |
| `termdown/OpenCommand.swift`, `TermDownCore/RexTarget.swift` | `OpenArguments` gains `--server`, `--block`, `--session` and the `HOST:PATH` form. A remote open goes to a new `openRemote` path; the local path is untouched. |
| `termdown/ReviewCommand.swift` | `review --server …` opens without review and passes the notice to the viewer. |
| `termdown/ViewCommand.swift`, `TermDownCore/RexTarget.swift` (`ViewArguments`) | New options `--remote-host <label>` and `--remote-path <path>`, and `--notice <text>`. In remote mode: no IDE bridge, no editor coordinator, no agent pairing; header, title and copied path use the remote path. |
| `TermDownHost/ViewerHost*.swift`, `TermDownInteraction` | A `RemoteOrigin` value on the host turns the out-of-scope keys into notices, and shows `build-host:/path` wherever the file's folder and name show. |
| `TermDownDisplay/FrameStaging.swift` | No change needed: `remote-preview` sets `TERMDOWN_TRANSPORT=direct` for the viewer. (Optionally also treat `TERMDOWN_REMOTE_HOST` as remote.) |
| `TermDownCore/RexPaneDisplay.swift` | Decide by principal identity, not transport. See [Theme](#theme). |
| `TermDownCore/ViewerSocket.swift` | `ViewerState` gains optional `remote_host` and `remote_path`; a new `notice <text>` message lets `remote-preview` show a line in the viewer's bar. |
| `TermDownCore/RexFindBinding.swift` | The Lua changes in [Lua binding](#lua-binding). |
| `TermDownCore/SupportPaths.swift` | `remoteDirectory` (records), `serverCache`, `mirrorRoot`. |
| `termdown/DoctorCommand.swift` | Report leftover remote previews and their forwards. |
| `termdown/main.swift` | Route `remote-preview`. |
| `Package.swift` | `termdown` depends on `TermDownDocument` if `RemoteMirror` uses the real parser to find image references. |
| `README.md` | A "Remote hosts" section: what works, what needs python3, what is not available yet. |

### Server discovery and caching

`RexServerLocator.locate(block:session:)`:

1. **Local.** `rex --timeout 3s api call target.resolve {"kinds":["block"],"queries":[block]}` against the default
   server. Resolved: return `RexServer.local`, and every caller takes today's code path unchanged.
2. **Cache.** If `servers.json` maps the session to a host, ask that host the same question. Resolved: use it. Not found
   or timed out: drop the entry and go on.
3. **Probe.** Read `rex hosts --json`. Drop `home` and hosts with the same endpoint as one already kept (first label
   wins, so `build-host` beats `build-host.example.net`). Ask every remaining label in parallel (one `Process` each,
   `--timeout 3s`). Return as soon as one resolves; kill the rest. If none resolves, wait for all and report which timed
   out or failed.
4. **Identify.** `rex -S <label> whoami --json` on the winner gives the endpoint URL, `instance_id`, `host_id`,
   `api_revision` and our principal. If its `instance_id` equals the local server's (a host entry that is this Mac
   reached over the network), treat the pane as local.
5. Check `api_revision >= 23` (see [Messages](#messages)), write the cache, return.

The cache is `~/Library/Caches/termdown/servers.json`, written atomically under a lock:

```json
{
  "sessions": { "session:…": { "instance": "…", "checked": 1796360000 } },
  "servers": {
    "<instance_id>": {
      "label": "build-host", "endpoint": "https://build-host.example.net",
      "host_id": "…", "api_revision": 23,
      "helper": { "hash": "1a2b3c4d", "python": "3.12.3" }
    }
  }
}
```

It is a hint, never trusted: every use is confirmed by the first real call. Entries for sessions not seen for 30 days are
dropped on write.

**No hint from the action.** `client.action` has `servers` and `server` fields, but whether the app sends them for
Cmd-Shift-R could not be verified (U1: B in [Verified on a real host](#verified-on-a-real-host)). The action passes no
server hint, and `pane-files` discovers the server itself as above. A later owner check could add a hint; discovery does
not depend on one.

### Finding the file in a remote pane

`pane-files` for a remote pane:

1. The same three reads as today, `format`, `process` and `pwd`, with `-S <label>`. `pwd` returns
   `file://<hostname>/path`; take `.path` as today. `process` returns `home`, the remote home, used to expand `~/`.
2. Tokenize the screen text on the Mac (`PaneFiles.tokens`, unchanged).
3. Run the helper in probe mode on that host (see [Running the helper](#running-the-helper)). The request:

   ```json
   {"type":"probe","pids":[4242,4200],"directories":["/home/sample/proj"],"home":"/home/sample",
    "tokens":["docs/plan.md","/home/sample/notes/a.md","day-1/thread.md"],
    "claude_dir":null,"search_time":1.0,"transcript_tail":12000000}
   ```

   The helper, on the remote:
   - finds the Claude Code session from `<claude_dir or $CLAUDE_CONFIG_DIR or ~/.claude>/sessions/<pid>.json` for each
     pid, and reads the transcript's tail exactly as `PaneFiles.session` and `PaneFiles.transcript` do (same keys, same
     tail size, same last-400-lines `cwd` rule);
   - puts the session's directories first, as `PaneFilesCommand` does today;
   - for every token and every directory, computes the candidate path the way `PaneFiles.rank` does, and records
     whether it is an existing regular file and its `realpath`;
   - does the same for every touched path;
   - runs the bounded suffix search (`PaneFiles.search`: same skipped names, same time limit) for tokens that contain a
     `/` and did not resolve, keyed by the suffix `PaneFiles.rank` builds (leading `./`, `../` and `/` stripped), and
     adds each hit to `files` too.

   The answer:

   ```json
   {"type":"probe-result","session":{"id":"…","directory":"/home/sample/proj"},
    "transcript_directory":"/home/sample/proj","touched":[{"path":"…","wrote":true}],
    "directories":["/home/sample/proj"],
    "files":{"/home/sample/proj/docs/plan.md":"/home/sample/proj/docs/plan.md"},
    "search":{"day-1/thread.md":"/home/sample/proj/notes/day-1/thread.md"}}
   ```

   `files` maps every checked path that exists, search hits included, to its real path; a path not in it does not
   exist.
4. `RemotePaneFacts` turns the answer into `exists`, `resolve` and `search` closures and the `touched` and
   `directories` arguments, and calls `PaneFiles.rank` unchanged, with `home` set to the remote home. The ranking stays
   in one place, in Swift.
5. The output adds the server:

   ```json
   {"server":{"label":"build-host","endpoint":"https://build-host.example.net"},
    "files":[{"path":"/home/sample/proj/docs/plan.md","why":"on screen"}]}
   ```

   A local pane's output is unchanged (no `server` key).

The helper's probe logic mirrors `PaneFiles` and must be kept in step with it; the probe tests in
[Testing](#testing) feed the same fixtures to both.

### Running the helper

**One script.** `RemoteHelper.script` is a single Python 3 file using only the standard library (`os`, `sys`,
`socket`, `select`, `struct`, `json`, `termios`, `tty`, `fcntl`, `signal`, `ctypes`, `glob`, `time`, `stat`). It
supports Python 3.8 and later and checks `sys.version_info` first. It has three modes: `check`, `probe` and `relay`. The
file watcher and the existence checks are parts of `relay` and `probe`.

**Install.** The remote file is `~/.cache/termdown/termdown-helper-<hash8>.py`, where `hash8` is the first 8 hex digits
of the SHA-256 of the script, so a new termdown never runs an old helper and old ones are harmless. Before each use,
termdown checks for it with `list_dir` on the pane (`path: "~/.cache/termdown"`, `prefix: "termdown-helper-"`), which
also costs nothing on revision 23. termdown stages what the host lacks in a fresh local directory: the helper, with mode
0644, when it is missing, and the token (below) whenever a preview or probe needs one, even when the helper is already
there. The staging directory holds `.cache/termdown/` laid out as on the host. termdown copies the `termdown` folder
into the host's `~/.cache/` with `rex -S <label> cp -r <staging>/.cache/termdown :~/.cache/`; `rex cp` merges a folder
into one of the same name, expands `:~/`, and keeps permissions, so `run/` arrives as 0700 and the token as 0600. When
the host has no `~/.cache` (the copy fails with "not found" or "is not a directory"), it copies the `.cache` folder into
the home directory instead: `rex -S <label> cp -r <staging>/.cache :~/`. With the helper installed and no token to send,
nothing is copied. Helpers whose hash is not the current one are deleted by the helper itself on start.

**Launching.** Through the login shell, so that a python3 installed by a version manager is found:

```
rex -S build-host run -s <session> [placement] --label termdown --focus=false --json -- \
  sh -c 'command -v python3 >/dev/null 2>&1 || { echo "termdown: python3 was not found on this host" >&2; exit 127; }
         exec python3 "$HOME/.cache/termdown/termdown-helper-1a2b3c4d.py" "$@"' termdown-helper relay \
  --id <id> --port <remote port> --file <remote path>
```

(Written as an argv array in Swift; no part of it is a secret. This is the relay's launch, in a pane beside the user's;
`check` and `probe` use the same `sh -c` command in a detached block, below.) `check` mode prints the Python version
and exits 0, or, on a Python older than 3.8, prints
`termdown: this host has Python 3.6.9; termdown needs Python 3.8 or later` and exits 3. Python compiles the whole file
before running any of it, so the file avoids syntax newer than its oldest supported interpreter can parse (no `:=`, no
positional-only parameters; f-strings are fine); an interpreter too old even to compile it fails with `SyntaxError`,
which termdown also reports as too old. `pane-files` and `open --server` run `check` once per host and helper hash, and
record the result in the server cache, so "python3 missing" and "python3 too old" are reported before any pane is
split. Python 3.8 is the minimum (decision 4 below).

**Reading `check`'s result.** A block that exits 0 closes at once, taking its status and screen with it (U7), so the
`check` block is created with keep-open (`options.exit = {"on_completion": false}`). termdown then reads the status with
`rex -S <label> wait <block> -s <session> --json` (`{"exit_code":N}`), the output with
`rex -S <label> capture -b <block> --trim --unwrap`, and closes the block with `rex -S <label> block close <block> -s <session>`.

**Where the probe runs.** Rex cannot run a command on a server without a block, so `check` and `probe` run in a
session labelled `termdown` on the host, never in the user's session (decision 1 below), and in a detached block, so no
window is made (U4: A). termdown finds the session with `rex -S <label> ls --json` or creates it with
`api call session.create {"label":"termdown"}`, then runs each `check` or `probe` with `api call session.new_block`
(`flavor` `com.superlogical.terminal.shell`, `label` `termdown-helper`, `options.command` the launch command), and keeps
the probe's forward in that session too. The session does not end by itself when its blocks have exited, so termdown
kills it: when a `check` or `probe` finishes, termdown runs `rex -S <label> kill <session>` if no `termdown-helper`
block other than its own (which may still be exiting) and no forward is left in it. A concurrent probe that still uses
it keeps it alive, and the last one out kills it. The host's app attaches the new session at once and may list it in
its sidebar while it exists. A preview's forward lives in this session too (see [The Mac-side process](#the-mac-side-process)),
so the session lasts as long as any preview of that host is open. Relay panes are not in this session: they open beside
the user's pane, as designed.

### Wire protocol

**Transport.** One TCP connection from the helper to `127.0.0.1:<remote port>` on the remote, which `rex forward share`
carries to `127.0.0.1:<P>` on the Mac. `TCP_NODELAY` on both ends.

**Framing.** Every byte on the connection is in a frame, from the first byte on:

```
+--------+----------------+-----------------+
| type 1 | length 4 (BE)  | payload         |
+--------+----------------+-----------------+
```

| Type | Name | Direction | Payload |
| --- | --- | --- | --- |
| `0x01` | HELLO | helper to Mac | JSON, at most 4 KiB |
| `0x02` | WELCOME | Mac to helper | JSON |
| `0x03` | REFUSE | Mac to helper | JSON `{"code","message"}`; the Mac closes after it |
| `0x10` | INPUT | helper to Mac | Raw bytes read from the pane's tty: keys, mouse, terminal replies, in-band resize reports |
| `0x11` | OUTPUT | Mac to helper | Raw bytes from the viewer, to write to the pane's tty |
| `0x20` | CONTROL | both | JSON object with a `type` |

A payload over 1 MiB, an unknown type, or anything other than HELLO first is a protocol error: the receiver closes the
connection. INPUT and OUTPUT are chunked at 64 KiB. Control messages are never mixed into the terminal byte stream, so
the spike's in-band `ESC ] 7798/7799` messages are gone and nothing in the pane's input can be mistaken for one.

**Handshake.**

1. The Mac accepts connections until one passes the handshake or the accept deadline passes (6 s for a probe, 7 s for
   a preview; see [Deadlines](#deadlines)) (decision 2 below). Each connection is handled on its own: one that sends no HELLO within 5 s, sends something else first, or
   sends a wrong token gets REFUSE (or is just closed) and is dropped, and the Mac keeps listening. REFUSE carries a
   `message` the helper prints in its pane: for `protocol` the mismatch text from [Messages](#messages), otherwise
   `this Mac refused the connection`. A slow or hostile
   connection never delays the right one. At most 16 connections are taken; the 17th ends the attempt with the token
   message. Once the right one passes, the listening socket is closed.
2. The helper sends HELLO within 5 s of connecting, or the Mac closes that connection:

   ```json
   {"protocol":1,"role":"relay","id":"<id>","token":"<64 hex>","helper":"1a2b3c4d","python":"3.12.3",
    "rows":48,"cols":120,"xpx":1680,"ypx":1344,"term":"xterm-rex",
    "rex_block":"block:…","home":"/home/sample","file":{"path":"…","exists":true,"size":2048,"mtime_ns":…}}
   ```

   `rex_block` is the relay pane's own block, from its `REX_BLOCK`. The session is the one the Mac launched it in;
   `REX_SESSION` is not relied on (revision 23 does not set it).
3. The Mac compares the token in constant time, and checks `protocol`, `role` and `id`. Then it sends WELCOME
   `{"protocol":1}`, or REFUSE with `code` one of `token`, `protocol`, `role`, `id`, and closes.
4. No frame is sent or accepted between HELLO and WELCOME. A connection that sends anything after its HELLO before the
   Mac's WELCOME has broken the protocol: the Mac closes it, counts it as `late`, and keeps listening. So no bytes are
   carried over from the handshake into the pump.

**Control messages.**

| `type` | From | Fields | Meaning |
| --- | --- | --- | --- |
| `resize` | helper | `rows`, `cols`, `xpx`, `ypx` | The pane's size changed (SIGWINCH). The Mac sets the pty's size with `TIOCSWINSZ`. In-band resize reports still pass through in INPUT; this keeps the pty's own size right for anything that reads it. |
| `watch` | Mac | `paths` | Replace the list of remote paths to watch: the document and the images it references. |
| `changed` | helper | `path`, `size`, `mtime_ns` | A watched path changed and has been stable for one poll. |
| `gone` | helper | `path` | A watched path no longer exists. |
| `ping` / `pong` | both | `seq` | Liveness, every 10 s from each side. |
| `probe` | Mac | as above | Probe role only. |
| `probe-result` | helper | as above | Probe role only. |
| `bye` | both | `reason`, optional `message` | Orderly end. The helper shows `message` in its pane, if any. |

**Versioning.** `protocol` is an integer, 1 for v1. The Mac runs exactly the helper it uploaded (its hash is in the
file name), so a mismatch only happens through a bug or a hand-run helper; the Mac then refuses with `protocol` and the
helper prints the message. A later protocol adds optional JSON fields freely; a change to framing or to the meaning of a
field bumps `protocol`.

**The helper in relay mode**, in order: check the Python version; set its process name to `termdown` with
`prctl(PR_SET_NAME)` through `ctypes` on Linux (ignore failure elsewhere), so Rex's `process` call names it as it would
name the viewer; read and unlink `~/.cache/termdown/run/<id>.token` (refuse it unless it is a regular file owned by the
user with mode 0600); delete tokens older than 60 s and helpers with other hashes; put the tty in raw mode; connect;
send HELLO; wait for WELCOME; then loop on `select` over the tty, the socket and a SIGWINCH self-pipe, polling watched
paths' `stat` every 250 ms. On EOF from either side, or `bye`, restore the tty. If the end was not a clean `bye` from the
Mac, print one line saying why and wait for a key before exiting, so the pane does not vanish with the reason.

The helper waits up to 10 s (`HANDSHAKE_TIMEOUT`) to connect and for WELCOME. In probe mode it sends `probe-result`,
then `bye` with `reason` `done`, and lingers up to 2 s (`LINGER`) for the Mac to close the connection before it exits.
The Mac reads both frames, then closes. The helper uses only the standard library (including `errno` and `hashlib`).

### Command line

```
termdown open [--new | --replace] --server HOST (--block BLOCK | --session SESSION) FILE
termdown open [--new | --replace] [--block BLOCK | --session SESSION] HOST:FILE
termdown review --server HOST (--block BLOCK | --session SESSION) FILE
```

- `--server HOST` names the server by a label from `rex hosts` or by endpoint URL. FILE is a path on that server: absolute,
  `~/…`, or relative to the working directory of the anchor pane. `open` makes it absolute before anything else uses
  it: `~` and `~/` expand to the remote home from the anchor's `process` call, and a relative path is joined to the
  anchor's `pwd` and normalised. `~name/…` is not expanded (neither `rex cp` nor `list_dir` expands it) and counts as
  relative.
- `HOST:FILE` is shorthand for `--server HOST FILE`, as `rex cp` writes it. It applies only when no local file by that
  name exists and HOST is a known label; otherwise the argument is a local file as before.
- `--block BLOCK` opens the preview beside that pane. `--session SESSION` opens beside that session's focused pane.
  With `--server` one of them is required: there is no "focused pane" across servers that termdown can find reliably.
  Without `--server`, both are rejected as before.
- `--new` always opens a new preview. Without it, a remote preview already showing the same remote file in that window
  is focused instead (matched by `remote_host`+`remote_path` in `ViewerState`). `--replace` and `preview-mode single`
  do not replace a remote preview's file in v1: termdown opens a new one and prints
  `termdown: a preview of a file on build-host cannot show another file yet; opened a new one`.
- `review --server` opens without review and the viewer shows the review notice (below), also when it focuses a
  preview that already shows the file: the notice is then sent on that viewer's control socket.
- `--new` is accepted by `open`, which then skips reuse; `remote-preview` itself takes no `--new`.
- Exit status: 0 once the preview reports ready; 1 with a message on any failure; 64 for usage errors.

`termdown remote-preview` is internal and left out of the usage text, like `pane-files` and `bridge`.

`termdown pane-files --block B [--session S]` keeps its command line; only its output gains `server` for a remote
pane.

### Lua binding

In `RexFindBinding.lua`, the `termdown_review_pane` action:

- After decoding, the binding takes `decoded.server` only when it is a table with a non-empty string `label`; anything
  else counts as no server.
- With a server, the picker's toggle row is not shown and the title is `Open in TermDown`. The final command is
  `review` unless `args.open` is set; `review --server` opens without review and shows the review notice, so the user
  is told.
- The final command is `{termdown, command, "--server", server.label, "--block", block, "--session", ctx.session_id, path}`,
  without the `REX_BLOCK`/`REX_SESSION` env (those name a remote block, which `CallerPane` would look up locally). The
  argv is built item by item and `--session` is left out when `ctx.session_id` is nil, so the table has no nil hole.
- `args.list` returns `{ files = files, server = server }`.
- Timeouts: `pane-files` 12 s and `open` 15 s, so both fit within the 30 s an action may run.

`termdown_pane(block)` (used by Cmd-F, restart, copy path, select agent): a relay pane's foreground process is the
helper. On Linux the helper renames itself to `termdown`, so the existing check works. For a local block, also accept a
foreground named `python3` or `python` whose block label is `termdown`.

The action's `rex.block.call` reaches only this Mac's server (U2: B). For a block it does not find, the binding looks
`ctx.session_id` up in termdown's server cache (`~/Library/Caches/termdown/servers.json`) and asks only that server:
`rex.server(label).call("session.attach", {session_id = ctx.session_id})`, then
`rex.server(label).block.call("com.superlogical.terminal", "process", {block_id, session_id})`. A session the cache does
not know is not a termdown pane, because `pane-files` or `open` writes the entry before any relay pane exists, so Cmd-F
there opens Rex's Find without asking any other server. Each call is made under `pcall` (`rex.server` raises for a label
Rex no longer knows), and both report failure as a second return value, which the binding checks. A remote block counts as a
termdown pane only when its foreground is named `termdown`; the binding then sends its `write` (Cmd-F, copy path, select
agent) through that same server. On a host where the rename does not take, Cmd-F in a remote preview opens Rex's Find,
which is acceptable for v1 and is in the manual checklist. Restart lists only this Mac's session, as today.

### The Mac-side process

`termdown open --server` (short-lived) does the checks that can fail fast, then hands over:

1. Locate the server (cached), check the API revision.
2. Resolve the anchor pane: `--block` via `target.resolve` on that server, `--session` via `session inspect`.
3. Make FILE absolute ([Command line](#command-line)). Ensure the helper is installed and `check` has passed for this
   hash, running the `check` block (in the host's `termdown` session) only when the cache has no entry for it.
4. Spawn `termdown remote-preview` detached (`POSIX_SPAWN_SETSID`, stdio to `/dev/null`, as `BridgeCommand.spawn`
   does), passing a pipe on fd 3 and `--deadline` from its clock ([Deadlines](#deadlines)). Wait on it for one line,
   `ready` or `error <message>`, until the clock ends. Print the error and exit 1, or exit 0.

`termdown remote-preview --id <id> --server <label> --endpoint <url> --session <s> --anchor <block> --file <remote path>
[--notice <text>] [--deadline <uptime>]`:

1. Write its record (below), create the mirror directory.
2. Bind `127.0.0.1:0`, listen with backlog 16.
3. Start `rex -S <label> forward share --port 0 -s <termdown session> 127.0.0.1:<P>` as a child; read its first stdout
   line, `localhost:<R>`, within 4 s. Failure: `error` with Rex's message. Find the forward's id with
   `rex -S <label> forward ls -s <termdown session> --json` (the one listening on `<R>`) and add it to the record. The
   child's pid, its session and `<P>` are recorded as soon as it is spawned, before the port arrives, so `doctor` can
   find the forward by the port it connects to if this process dies first.
   The forward lives in the host's `termdown` session (found or created as for a probe), not in the user's session, so
   no tunnel block appears among the user's panes. That session therefore exists for as long as any remote preview of
   that host is open, and may show in the host's sidebar; the last preview or probe to finish kills it.
4. Generate the token (32 bytes from `SecRandomCopyBytes`, hex). Write it to a staging directory as `run/<id>.token`,
   mode 0600 in a 0700 directory, and `rex cp` it up (with the helper if it is missing). Delete the local copy.
5. Split: `rex -S <label> run -s <session> -b <anchor> --split right --ratio 45 --label termdown --focus=false --json --`
   the launch command above, in relay mode. Record the new block.
6. Accept until a connection passes the handshake (rules in [Handshake](#wire-protocol)) or 7 s pass, polling
   `target.resolve` on the new block every 2 s; if the block is gone first, the helper failed in its pane, so use its
   last screen line (read with `rex capture -b <block> --trim --unwrap` while it can be) for the message.
7. A connection with a wrong token is refused and dropped while the listener keeps waiting. Only the deadline, or the
   16-connection cap, ends the attempt with `error`.
8. Mirror the file (below). If it does not exist, `error`.
9. Open a pty (`openpty`), set its size from HELLO, and spawn `termdown view` on it. The pty is not the viewer's
   controlling terminal, so `TIOCSWINSZ` alone sends it no signal: after every size change (this one and each `resize`)
   `remote-preview` also sends the viewer `SIGWINCH` with `kill`. The viewer gets:
   - the environment of this process minus every `REX_*` and `SSH_*`, plus `REX_SERVER=<endpoint URL>`,
     `REX_SESSION=<session>`, `REX_BLOCK=<relay block>`, `TERM=<HELLO.term>`, `TERMDOWN_TRANSPORT=direct`;
   - arguments `view --theme-source-block <anchor> --opener-block <anchor> --remote-host <label>
     --remote-path <remote path> [--notice <text>] <mirror path>`.
10. Write `ready` to fd 3 and close it.
11. Pump with `RelayPump` until an end condition, then tear down.

#### Deadlines

Budgeted from the outside in, so that every failure reaches the user as termdown's message, not as Rex's action
timeout:

| Constant | Value | Inside |
| --- | --- | --- |
| Rex action limit | 30 s | |
| Lua `rex.exec` of `pane-files` | 12 s | the action |
| Lua `rex.exec` of `open`/`review` | 15 s | the action, after `pane-files` |
| `pane-files` budget for a remote pane | 11 s, 3 s of it kept for release | `pane-files`' 12 s |
| Probe accept deadline | 6 s | `pane-files`' budget, with discovery (3 s) |
| `open --server` clock | 14 s from its start | `open`'s 15 s |
| `open`'s work before the spawn (discovery, anchor, helper install and `check`) | until 6 s on the clock | the clock |
| `open`'s release of the helper's `check` | 3 s reserve, until 9 s on the clock | the clock |
| `open`'s last steps before the spawn (file check, reuse, focus) | until 9 s on the clock | the clock |
| `remote-preview` setup, up to `ready` | until 13.5 s on the clock (`--deadline`), at most 11 s | the clock |
| `open` waits for `ready` | until 14 s on the clock | the clock |
| `remote-preview` waits for the forward's port | 4 s, capped by its setup budget | its setup |
| `remote-preview` accept deadline | 7 s, capped by its setup budget | its setup, after the forward |
| HELLO after connecting | 5 s | each accept deadline |
| Helper waits to connect and for WELCOME | 10 s | the helper |
| Helper lingers after a probe's `bye` | 2 s | the probe's release |

Every budget caps each `rex` call and wait by the time it has left, and nothing new starts once it is spent.
`pane-files` for a remote pane runs inside one budget of 11 s; 3 s of it is kept for release (closing the probe's
forward and check block and killing the `termdown` session), so a probe that runs out of time still cleans up before
the Lua's 12 s. `open --server` runs on one clock of 14 s from its start: its work before the spawn, the helper's
release, its last checks, `remote-preview`'s setup and its wait for `ready` all end on that clock, and `open` passes
`remote-preview` the uptime its setup must end by as `--deadline`. `remote-preview` run without `--deadline` gives its
setup 11 s. When a budget runs out, the action error is `termdown: build-host did not answer in time (after <the
budget's seconds>)`.

**End conditions:** the viewer exits (pty EOF or `SIGCHLD`); the connection ends or errors; `bye` from the helper; no
frame from the helper for 30 s; the forward child exits; `SIGTERM`, `SIGINT` or `SIGHUP`.

**Teardown**, idempotent, run from every end path and from `atexit`:

1. Send `bye` if the connection is up (with a `message` if the cause is an error the pane should show).
2. Close the socket and the pty master; `SIGTERM` the viewer if it is still running, `SIGKILL` after 2 s.
   Close the relay pane if it is still open after the helper has had 2 s to exit by itself.
3. `SIGINT` the forward child (an interrupted `forward share` closes its tunnel block), wait up to 2 s, then `SIGKILL`
   it and run `rex -S <label> forward close <forward id>`.
4. Kill the host's `termdown` session if no other preview or probe uses it.
5. Delete the mirror directory and the record.

A `SIGKILL` of `remote-preview` itself skips all of this; `doctor` finds what is left (below).

### Mirroring

The mirror is `~/Library/Caches/termdown/remote/<id>/`, 0700. Inside it, `root/` reproduces the remote absolute paths:
`/home/sample/proj/docs/plan.md` is mirrored at `root/home/sample/proj/docs/plan.md`. Relative references, including
`../img/a.png`, then resolve inside the mirror with no change to the viewer's image loading.

- **The document** is pulled with `rex -S <label> cp :<path> <mirror dir>/` before the viewer starts, and again on each
  `changed` for it. `rex cp` is atomic and keeps the mtime, and the viewer's `FileWatcher` sees the new file.
- **Images.** After each pull, `RemoteMirror.references(in:)` lists the relative image sources the document uses
  (Markdown images, `<img src>`, `<source srcset>` in `<picture>`), using the document parser termdown already has.
  Absolute URLs (`http:`, `https:`, `data:`) are left alone; of a `srcset`, the first candidate is taken, as the
  renderer does. The Mac sends `watch` with the document and the images. The helper reports each newly watched path at
  once, `changed` with its size and `mtime_ns` or `gone`, which is where image sizes come from. An image is pulled if it
  has an image extension (`png`, `jpg`, `jpeg`, `gif`, `webp`, `svg`), exists, is at most 20 MiB, and is among the first
  100. Pulls are grouped by remote directory, one `rex cp` per directory. `rex cp` with several sources copies nothing
  when one is missing, so a group that fails is retried one file at a time and the files that still fail are skipped.
  A later `changed` for an image re-pulls it.
- **Gone.** On `gone` for the document, the mirror keeps the last copy and the Mac sends the viewer a `notice` (below).
  When the helper reports it `changed` again (it reappeared), it is pulled and the notice cleared with a `notice-clear`
  line on the control socket. A `changed` whose size and `mtime_ns` equal the last pulled copy's is ignored.
- **Display.** The viewer is given `--remote-host` and `--remote-path`. Everything that shows or copies the file's path
  shows `build-host:/home/sample/proj/docs/plan.md` instead of the mirror path: the status bar's folder and name, the
  window or tab title, the "Copy open file path" action (copies the absolute remote path; the viewer does not know the
  remote pane's working directory, so it never makes the path relative), and `ViewerState.file` stays the mirror path for local tools while `remote_host`/`remote_path` carry the real
  one. Relative links to other Markdown files show the link notice instead of opening.

### Theme

`remote-preview` gives the viewer `REX_SERVER`, `REX_SESSION` and `REX_BLOCK` for the remote server, so
`ThemeResolver`'s `rex` calls (palette reads, shell probe, cross-check) go there. It reads this Mac's Rex preferences
for the theme itself, which is correct: this Mac's app draws the pane. `ThemeWatchService` keeps watching this Mac's
settings.

The fix is in `RexPaneDisplayProbe`. Today it decides "a Rex app on this Mac shows the pane" from the owning client's
`transport == "unix"`. Replace both `remoteAppAttached` and `shownByLocalApp`'s transport test with an identity
comparison:

- `self` is the `principal` from `rex whoami --json` (which goes to `REX_SERVER` when set): the identity this Mac has on
  that server. It is asked only when `client ls` shows an app whose transport is not `unix`, with the time left before
  the claim deadline as its timeout. With only `unix` apps, or when whoami fails, today's transport rule decides, so
  local panes behave exactly as before.
- A network principal's identity is its `node`, `login_name` and `user_id` (U6). Two are the same machine and user
  when their `transport`, `node`, `login_name` and `user_id` are all equal. `remote_addr` is not compared (its port
  differs per connection), and network principals carry no `uid`.
- The pane is `.local` when its owner client (or, as today, the owner of another pane in its window) is an app whose
  principal is the same as `self`. It is `.elsewhere` when the owner is an app with another identity.
- When no `owner` is given (revision 23), it is `.local`, as today.
- When this Mac's own principal on the server gives an identity, an owner app whose principal gives none (no
  `node`, `login_name` or `user_id`, for example over ssh) counts as this Mac. When this Mac's own principal gives no
  identity (this Mac reached the server over ssh), `me` is unknown and the transport rule decides, so this Mac's app
  reads as `.elsewhere` and the viewer follows the terminal's answers. A third machine attached over ssh to a host this
  Mac reaches with an identity would also count as this Mac. No ssh host could be tested (U3: B).

This is right for the local server (unchanged), right for a remote server reached over Tailscale (same `node`,
`login_name` and `user_id`), and needs no special case for remote previews.

### Viewer behaviour in remote mode

`ViewCommand` with `--remote-host`:

- Does not start `IDEBridge` (no `/ide` lockfile pointing at a mirror path), does not create the `EditorCoordinator`,
  and does not offer "Start a new agent".
- Keys that are out of scope show a notice in the bar and do nothing else: `e`, `E`, `,`, `i` (editing); `m`, `M`,
  `s`, `1` to `9` (review); `a`, `A`, Cmd-L (agents); `D` (changes since the last pass). Nothing else starts editing or
  review either: a click on text, which edits in place in a local preview, does nothing in a remote one.
- Keeps everything else: find, selection and copy, links to URLs (they open on this Mac, as for a local preview),
  anchors, zoom, PDF and Mermaid rendering, restart (`SIGUSR1` and `ESC[998~` re-exec the viewer on the same pty).
- `PaneNudge` runs as today; its `rex` calls go to the remote server through `REX_SERVER`. Since the helper reports the
  pane's size in HELLO, a pane that Rex has not sized yet shows as 80x24 at 640x384 there too; the nudge should then size
  it as it does locally (manual checklist).
- `--notice <text>` shows the text in the bar after the first frame. A `notice <text>` line on the control socket does the
  same later. A notice is 1 to 500 characters on one line, with no NUL; a `notice` line that breaks these rules is
  ignored. `notice-clear` takes the last notice back.

HTML files: `HTMLViewCommand` is not changed in v1; a remote `.html` file is refused with a message. PDFs go through the
normal viewer and work like Markdown (no image references): the bar and the copied path name the remote file, and the
same keys show the same notices.

### Security

- **Token.** 32 random bytes, hex, one per `remote-preview`. It is never in argv or the environment on either side. It
  travels to the remote inside the Rex connection by `rex cp` as a 0600 file in a 0700 directory under the user's home,
  and the helper unlinks it before it connects. On the Mac it lives only in `remote-preview`'s memory.
- **The Mac listener** binds `127.0.0.1` only and checks the token on each connection before any terminal byte is read
  or written. It keeps listening past wrong or late connections until the right one arrives or the deadline passes, then
  closes its listening socket. It exits with its viewer.
- **What a wrong peer gets.** The forward's port is open to any local user on the remote. A connection with no token, a
  late one or a wrong one gets REFUSE (or a close) and nothing else, and the right helper still connects after it: one
  wrong connection does not block a preview (decision 2). A local user on that host can at most fill the 16-connection
  cap; they can never see or drive a preview.
- **The remote user's input drives the viewer.** That is the point, and it is the same trust as typing into any pane on
  that server. The viewer in remote mode does not run editors or agents, so nothing the remote pane sends can start a
  local process other than opening a URL, which a local preview of the same document can do too.
- **Remote files.** Only the named document and image files under the limits above are copied to the Mac, into the
  user's own cache.
- Nothing is written to the remote other than `~/.cache/termdown/termdown-helper-<hash>.py` and the short-lived token.
  The helper file stays between uses (decision 3); nothing removes it automatically.

### Lifecycle and cleanup

- One `remote-preview` per remote preview. No daemon. It owns the listener, the forward child, the pty and viewer, and
  the mirror.
- Its record, `~/Library/Application Support/termdown/remote/<id>.json` (0600):

  ```json
  {"id":"…","pid":12345,"started":1796360000,"server":"build-host","endpoint":"https://build-host.example.net",
   "session":"session:…","anchor":"block:…","relay":"block:…","file":"/home/sample/proj/docs/plan.md",
   "forward":{"id":"…","port":41234,"pid":12346,"session":"session:…","local_port":53000},"viewer_pid":12347,
   "mirror":"…/remote/<id>"}
  ```

- On start, `remote-preview` removes the mirrors of records whose `pid` is gone.
- `termdown doctor` gains:
  - `ok   no leftover remote previews`, or for each record whose `pid` is gone:
    `FAIL remote preview of build-host:/home/sample/proj/docs/plan.md ended without cleaning up` followed by
    `info close its forward with: rex -S build-host forward close <id>` when that forward is still listed (one
    `forward ls -s <session> --json` per record, 3 s timeout). The forward is found by the port it listens on, or, when
    that was never read, by the port on this Mac it connects to. When the host lists forwards in that session that
    nothing recorded can be matched to, doctor says
    `info build-host lists forwards in termdown that this record cannot be matched to; see them with: rex -S build-host forward ls -s termdown`.
    A host that does not answer gives `info build-host did not answer; its forward may still be open`. Still-running
    children are listed as `info its processes are still running: forward <pid>, viewer <pid>`.
  - A dead record whose forward is no longer listed on its host and whose child processes have exited is removed, with
    `info remote preview of build-host:/home/sample/proj/docs/plan.md ended without cleaning up; nothing of it is left,
    so its record was removed`, printed before the `ok` or `FAIL` lines. That line is not a failure, so it alone does
    not make `doctor` exit 1. Removing these local records and their mirrors is the only write `doctor` makes. A record
    whose host did not answer is kept.
  - A record counts as running only while its pid is alive and still names a `termdown` process, so a pid reused by
    another program does not hide a dead preview.
  - `info remote host build-host: Rex API 23, python3 3.12.3, helper current` (or `helper outdated`, or
    `helper not installed`) for each cached server, from the cache only
    (doctor does not probe hosts), followed by
    `info build-host keeps termdown's helper at ~/.cache/termdown/termdown-helper-<hash>.py (remove it by hand if you
    no longer preview files there)`.
- On the remote, the helper sweeps tokens older than 60 s and helpers with other hashes each time it starts.

### Clicked paths in remote panes

The handler only ever sees a path on this Mac. Cmd-clicking a path printed in a remote pane does not reach termdown with
any remote origin (Rex has an open feature request to open such links on their host), and `rex open` on the remote sends
a downloaded copy to the default app. termdown could recognise neither as remote. Not cheap; out of v1. The README says
to use Cmd-Shift-R in a remote pane instead.

### Messages

Where each appears: **action** means Rex's action error (from `pane-files`, `open` or `review` stderr); **pane** means
the helper's line in the relay pane; **bar** means the preview's notice.

| Situation | Where | Message |
| --- | --- | --- |
| No server holds the pane, some hosts did not answer | action | `termdown: could not find the Rex server for this pane. No answer from: build-host, lab (after 3s). Check them with rex hosts check.` |
| No server holds the pane, all answered | action | `termdown: could not read the pane block:…` (the message `pane-files` gave before remote panes, kept for local panes too) |
| `rex hosts` failed and no other server holds the pane | action | `termdown: could not read this Mac's Rex hosts to find the server for this pane. Check them with rex hosts.` |
| The pane's server stops answering | action | `termdown: build-host did not answer (after 3s)` |
| Server older than revision 23 | action | `termdown: build-host runs Rex API revision 21; previews of its panes need revision 23 or later. Update Rex on build-host.` |
| `rex cp` unavailable (`--no-fs`) | action | `termdown: build-host's Rex server does not allow copying files (it was started with --no-fs), so termdown cannot preview files there` |
| python3 missing | action | `termdown: python3 was not found on build-host. Previews of its panes need Python 3.8 or later on the login shell's PATH.` |
| python3 too old | action | `termdown: build-host has Python 3.6.9; previews of its panes need 3.8 or later` (`unknown` in place of the version when the helper could not even be compiled) |
| The helper's `check` failed for another reason (non-zero status without `SyntaxError`, or status 0 with no version) | action | `termdown: the helper could not start on build-host: <first line of its output>` |
| Helper upload failed | action | `termdown: could not copy the helper to build-host: <rex message>` |
| Forward refused or failed | action | `termdown: could not open a tunnel to build-host: <rex message>` |
| Relay pane closed before the helper connected | action | `termdown: the helper on build-host did not connect (<last line of its pane>)`, without the parentheses when there is no line |
| Wrong or late token on a connection | log only | the connection is dropped and the listener keeps waiting; the viewer log records `refused a connection from build-host (<code>)` |
| No connection passed before the deadline, or the cap was reached | action, pane | `termdown: the helper on build-host could not connect to this Mac (<reason>). Try again.`, where `<reason>` is `no connection arrived`, `refused: ` and the refusal codes (`refused: token, late`), or `too many connections` / pane: `termdown: this Mac refused the connection` |
| Protocol mismatch | action, pane | `termdown: the helper on build-host speaks protocol 2; this termdown speaks 1. Run termdown setup and try again.` (the pane prints the REFUSE `message`, the same text) |
| File missing at open | action | `termdown: no such file on build-host: /home/sample/proj/docs/plan.md` |
| Not Markdown, PDF or HTML | action | `termdown: not a Markdown, PDF or HTML file: build-host:/home/sample/notes.txt` |
| HTML on a remote host | action | `termdown: HTML pages on build-host cannot be previewed yet` |
| File deleted during preview | bar | `plan.md was deleted on build-host; showing the last copy` (cleared when the file comes back) |
| Re-pull failed | bar | `Could not update from build-host: <rex message>; showing the last copy` |
| Connection lost | pane | `termdown: lost the connection to this Mac. Press any key.` (after leaving the viewer's alternate screen, so it starts at column 0) |
| Review on a remote file | bar | `Review isn't available for files on build-host yet` |
| `e`, `E`, `,`, `i` | bar | `Editing files on build-host isn't available yet` |
| `a`, `A`, agent pairing | bar | `Agents can't pair with a preview of a file on build-host yet` |
| `D` | bar | `Changes since the last pass need review, which isn't available for files on build-host yet` |
| Link to another remote Markdown file | bar | `That file is on build-host: open it with Cmd-Shift-R in a pane that names it` |
| `--replace` or single mode on a remote file | stderr | `termdown: a preview of a file on build-host cannot show another file yet; opened a new one` |
| `--server` without `--block`/`--session` | stderr | `termdown: with --server, name the pane to open beside: --block or --session` plus usage |

## Testing

Unit tests, in the style the repo already uses (fake `ProcessRunning` keyed on arguments, JSON fixtures under
`Tests/TermDownCoreTests/Fixtures`, all names and paths neutral):

- **`RexServerLocatorTests`**: local hit skips hosts; cache hit is confirmed and used; cache miss falls through and
  rewrites the cache; parallel probe returns the first resolver and does not wait for a slow host (fake runner with
  delays); duplicate endpoints are probed once; a host whose `instance_id` equals the local server's counts as local;
  all-miss reports the hosts that timed out; revision 22 is refused. Fixtures: `rex-hosts.json`,
  `target-resolve-found.json`, `target-resolve-missing.json`, `whoami-remote.json`, `whoami-local.json`.
- **`RelayProtocolTests`**: encode and decode each frame type; a frame split across reads at every byte offset; two
  frames in one read; oversize, unknown type and non-HELLO-first rejected; HELLO validation (token compare, protocol,
  role, id); control-message `Codable` round trips.
- **`RemotePaneFactsTests`**: the existing `PaneFilesTests` cases run again through `RemotePaneFacts` with the answers a
  remote would give, and must produce the same ranking; `~/` uses the remote home.
- **`RemoteMirrorTests`**: remote path to mirror path; references found in Markdown, `<img>` and `<picture>`; URLs
  ignored; limits; `rex cp` arguments grouped by directory.
- **`OpenArgumentsTests`** (extend `RexTargetTests`): `--server`, `--block`, `--session`, `HOST:FILE` when no local file
  exists and the label is known, and when either is false; conflicts and usage errors.
- **`RexPaneDisplayTests`** (extend): this Mac's app over Tailscale is local; another node, or the same node with
  another user, is elsewhere; no `owner` on revision 23 is local; only `unix` apps ask no whoami; a failed whoami keeps
  the transport rule; a principal with no identity is local. Fixtures from Task 1's real shapes, with neutral values.
  The existing tests pass unchanged.
- **`RexFindBindingTests`** (extend): the Lua passes `--server`, `--block` and `--session`, hides the toggle for a remote
  result, attaches before calling a remote block, and `rex config check` accepts it (that test runs only with
  `TERMDOWN_LIVE_REX=1`, since tests do not call the real `rex` otherwise).
- **`RemotePreviewRecordTests`** and doctor line formatting with fake records and a fake `forward ls`.
- **Helper tests**: a Swift test (skipped when `/usr/bin/python3` is missing) writes `RemoteHelper.script` to a temp
  directory and runs it on this Mac against an in-process listener: `check` output; `probe` against a fake
  `CLAUDE_CONFIG_DIR` built from the existing transcript fixtures (same answers as `PaneFiles`); `relay` under a pty
  (`openpty` in the test) for handshake, a refused token, INPUT/OUTPUT round trip, `resize` on SIGWINCH (the test sends
  the signal itself after `TIOCSWINSZ`, since the pty is not the helper's controlling tty), `changed` and
  `gone` for a watched file, token file unlinked and mode-checked, clean `bye`. The script must also pass
  `python3 -m py_compile` under the oldest Python 3 available in CI.
- **`RelayPump`** with a socketpair and a pty: bytes both ways, end conditions, teardown idempotence.

Manual checklist, against a real remote host (record the host's Rex API revision and Python version in the PR):

1. Cmd-Shift-R in a remote shell pane after `cat docs/plan.md`: one candidate opens beside it, header shows
   `build-host:/…/docs/plan.md`, colours match this Mac's Rex theme, no "rejected a frame" line in the pane.
2. Same in a remote pane running Claude Code that has edited two Markdown files: the picker lists them, no review toggle,
   the chosen one opens, the bar says review isn't available.
3. `rex do termdown_review_pane list=true` on a remote pane prints the candidates and the server.
4. Edit the file on the remote (`echo >> plan.md`): the preview updates and keeps its place. Change a referenced image:
   it updates. Delete the file: the notice shows; recreate it: the preview updates.
5. Resize the pane, zoom it, switch tabs and back, toggle light and dark in Rex, switch theme: all follow.
6. Keys, wheel, selection and copy, find with `/` and with Cmd-F (note whether Cmd-F reaches the preview), link to a URL
   opens on this Mac, link to a sibling `.md` shows the notice, `e`, `m`, `a`, `A`, `D` show their notices.
7. `q` in the preview: the relay pane closes; `termdown doctor` shows no leftovers; `rex -S build-host forward ls`
   shows no forward left; `~/Library/Caches/termdown/remote/` is empty.
8. Close the relay pane with Rex instead: same cleanup. `kill -9` the `remote-preview` process: the relay pane shows the
   lost-connection line; `doctor` reports the leftover and the forward close command, which works.
9. Turn Wi-Fi off for a short while with a preview open, then on: note what happens (preview survives, or both sides end
   with their messages); nothing is left behind.
10. A host without python3 on `PATH` (or with `PATH` emptied in a test account): the action error names python3 and no
    pane is split.
11. A revision-23 server and a current one: both work; on the current one the viewer log says the theme came from this
    Mac's settings (not "another machine's Rex app shows this pane").
12. A second program on the remote connects to the forward's port before the helper and sends a wrong token, and
    another connects and sends nothing (`python3 -c 'import socket; socket.create_connection(("127.0.0.1", R))'`): both
    are dropped, nothing is drawn for them, and the real preview still opens.
13. `ps` on the remote while a preview opens: the token is in no process's argv or environment.
14. Local panes: Cmd-Shift-R, `termdown open`, clicking a path, review, editing all behave exactly as before.
15. `termdown open --server build-host --session <s> ~/notes/plan.md` and `termdown open build-host:/abs/plan.md --block <b>`.
16. During Cmd-Shift-R on a remote pane, no window or tab appears in the user's session; a `termdown` session appears on
    the host only while the probe runs and no preview is open on that host (it may show in the app's sidebar then) and
    is gone afterwards.

Before committing any of it: the private-name `git grep` check adds no
hits, and fixtures carry no real host, tailnet, user or home path.

## Manual checklist results

Run on 2026-12-04 from this Mac (CLI `0.1.0-preview.27`, API revision 31) against build-host (Rex API revision 23,
Python 3.13.14 on the login shell's PATH), with the release build of this branch run from the command line (open,
reuse and every doctor step at 14ed6f5; the rest at 56bb6c6). The
installed termdown and its Rex action were not changed. Steps that need the app's own keystrokes or a person's eyes are
marked "needs the owner", with what to try. The page is drawn with kitty graphics, which `rex capture` does not return,
so nothing visible in a preview could be read by a script.

A first run found that the helper upload never worked on a real host. `rex cp -r <staging>/. :~/.cache/termdown/`
fails when the folder is missing and nests into `termdown-stage-<UUID>/` when it exists. It also found five smaller
defects in doctor, the pane-size nudge and the unknown-host message. All six were fixed before this run.

1. Needs the owner. After installing this build, run `cat docs/plan.md` in a shell pane on build-host and press
   Cmd-Shift-R. Check that one preview opens beside it, the header reads `build-host:/…/docs/plan.md`, the colours
   match this Mac's Rex theme, and the pane shows no "rejected a frame" line. The command-line path behind it passed:
   `pane-files` listed the file `on screen` with `"server":{"label":"build-host",…}`, and `open` split the pane. The
   viewer logged `frames go by direct` and the theme from this Mac's settings, with no rejected frame.
2. Needs the owner. In a pane on build-host running Claude Code that has edited two Markdown files, press Cmd-Shift-R.
   Check that the picker lists both with no review toggle, and that the chosen one opens with the review notice.
3. Needs the owner (`rex do termdown_review_pane list=true` runs the installed action). Its command-line equivalent,
   `pane-files`, passed (steps 1 and 16).
4. Pass. An appended line reached the preview's copy, and a change to a referenced image was
   pulled. After the file was moved away, the last copy stayed and the preview stayed up; recreating it updated the
   copy. Needs the owner: whether the deleted-file notice shows and whether the preview keeps its place.
5. Pass in part. Resizing the relay pane reached the viewer's pty with the new size. In a
   session no client shows, the nudge ran through the remote server and logged
   `Rex never sized this pane and no sized pane to derive a size from`, as it does locally for an unshown window. Needs
   the owner: zoom the pane, switch tabs and back, toggle light and dark, switch theme.
6. Pass in part. `e`, `m` and `a` started no editor, review or agent, and the preview stayed up. Needs the owner:
   check that the three notices show in the bar, then try wheel, selection and copy, `/`, Cmd-F (note whether it
   reaches the preview), a URL link, a sibling `.md` link, `A` and `D`.
7. Pass. `q` closed the relay pane and removed the record, mirror and forward. The last preview to close killed the
   `termdown` session on the host. No staging folder was left, and `doctor` said `no leftover remote previews`.
8. Pass. Closing the relay pane with Rex cleaned up the same way. After `kill -9` of `remote-preview`, the relay pane
   showed the lost-connection line and the viewer exited. `doctor` printed the FAIL line, the `forward close` command
   and `its processes are still running: forward <pid>`. The command worked, and the next `doctor` removed the record
   with one info line. That held both while the host's `termdown` session still existed and after it was gone.
   Killing `remote-preview` while it waited for the forward's port left a record with the forward's pid and session
   but no port. `doctor` kept the FAIL; its `rex forward share` child had already exited, so no pid line. While
   another preview's forward was live in the same session, it said `build-host did not answer; its forward may still be
   open`. The half-started forward stayed listed as `away` until closed by hand. Once the session was gone, the next
   `doctor` removed the record. Fixed after this run, not yet re-run on a host: the record now keeps the local port
   the forward connects to, so doctor names that forward's close command, and when nothing identifies it doctor says
   what the host lists instead of "did not answer". The lost-connection line was 81 characters and wrapped in an
   80-column pane; it has since been shortened.
9. Not run (dropping the network was out of bounds for this run).
10. Not run. The check runs in termdown's own session through the login shell, so a test pane with an emptied PATH
    does not reach it.
11. Pass in part (revision 23 only): the viewer log shows the theme taken from this Mac's settings. No current-revision host was
    checked.
12. Pass. A script on the host watched for the forward's port and connected during the open, before the preview was
    ready. It made one connection that sent a bad frame and one that sent nothing. The bad one got
    only a close and was logged as `refused a connection from build-host (late)`. The silent one was closed when the
    listener shut, nothing was drawn for either, and the real preview opened.
13. Pass. While an open ran, nothing in any process's argv on the host held a 64-hex string, and no environment
    variable held termdown's token.
14. Pass in part (command line only). In a local pane, `termdown open notes.md` opened a local preview, and `pane-files`
    printed no `server` key. Needs the owner: Cmd-Shift-R, clicking a path, review and editing in local panes.
15. Pass. `open --server build-host --block B docs/plan.md` and `open build-host:/tmp/…/other.md --block B` both
    opened previews. Opening plan.md again, and `open --server build-host --session S '~/../../tmp/…/notes.md'`,
    reused the existing previews (focus through `-S`).
16. Pass. During `pane-files` the host had a `termdown` session while the probe ran, then none, and the user's session
    gained no window or block.

Also checked:
- **Helper install.** First copy: `~/.cache/termdown` 0700, helper 0644, `run/` 0700. Second copy into the existing
  folder: no nested staging folder. The token was seen at 0600 in `run/` and was gone after each connect.
- **Fallback when `~/.cache` is missing.** Not run: `rex cp` expands `~` to the server's home, which could not be
  pointed elsewhere.
- **Messages.** `--server nosuchhost` printed `termdown: nosuchhost is not one of this Mac's Rex hosts. See rex hosts.`
  The missing-file, HTML, `--replace` and missing-pane messages match the table in Messages.
- **Timing.** Each `pane-files` and `open` finished inside its Lua timeout.
- **Review on reuse.** `review --server` on a file that already had a preview focused that preview without the review
  notice. Fixed after this run (the notice is now sent on the viewer's control socket), not yet re-run on a host.

**Re-check at 90883f0.** These ran against the same host, with the release build of 90883f0 run from the command line.

Smoke check, pass:
- A cold `open --server` (no helper on the host, no server cache), a warm one and a reuse all ended inside the Lua's
  15 s.
- Appended text and a changed image reached the mirror, a resize reached the viewer's pty, and `q` cleaned up
  everything.

Review notice on a reused preview, pass. `review --server` on a file that already had a preview focused it and sent
`notice Review isn't available for files on build-host yet` to that viewer's control socket. A shim on the socket saw
the line; the bar itself could not be read.

Lost-connection line, pass. After `kill -9`, it reads `termdown: lost the connection to this Mac. Press any key.` on
one line of an 80-column pane, with the pane back on the primary screen. In a 30-column split it wraps onto two lines.

Doctor after an early kill, pass:
- `remote-preview` was killed while it waited for the forward's port. Its record had the forward's local port and pid
  and no remote port.
- `doctor` matched the half-started `away` forward by that local port and printed its `forward close` command; it did
  not say the host failed to answer.
- After that close and the closes for two other killed previews, one `doctor` removed all three records and the next
  said `ok`. Nothing was left on the host.

SIGINT on a failed forward start, not run. Runs of `remote-preview` by hand with short `--deadline` values failed
before the forward started or got past it, never inside the wait. For the owner: on a slow link, run `termdown open
--server build-host …` and check `rex -S build-host forward ls` afterwards.

Deadlines, pass with one wording defect:
- An unknown block on a known host gave `termdown: block:… is not on build-host`.
- An unreachable host in `rex hosts` gave `termdown: other-host did not answer (after 3s)`.
- `remote-preview` with short `--deadline` values gave `termdown: build-host did not answer in time (after N s)`.
  Within one narrow band it instead printed the process runner's raw text:
  `termdown: <path to rex> timed out after 0.2272… seconds`.

File types, pass:
- A `.txt` file was refused with `termdown: not a Markdown, PDF or HTML file: build-host:/…/a.txt`.
- A remote PDF opened with `--remote-path` set to its remote path, and its viewer state named that path.
- There is no size limit for documents in the spec or the code: a 40 MB Markdown file opened.
- An image over 20 MiB was not pulled, as the spec says, with no message.

The Lua binding, pass for loading. `rex config check` on a scratch init.lua holding only termdown's binding reported no
errors (`TERMDOWN_LIVE_REX=1` test). Running it from the app needs the owner: install this build with
`termdown setup`, then press Cmd-Shift-R in a pane on build-host and in a local pane.

## Verified on a real host

Checked on 2026-12-04 from this Mac (CLI `0.1.0-preview.27`, API revision 31) against a Linux host reached over
Tailscale whose server runs API revision 23. Fixtures recorded there, rewritten with neutral values, are in
`Tests/TermDownCoreTests/Fixtures/remote/`.

- **U1: B (untested; no hint).** `rex do td-u1.lua --action td_u1` runs the action in the CLI with
  `ctx = {block_id, session_id, origin = "api"}` and no `server`; `instance` is the local server's. Nobody could run it
  from a remote pane in the app, and a script's `rex.action` is not offered to the app (`rex actions` and
  `rex do td_u1_live` do not see it while the script runs). The API docs for `client.action` do define `servers` and
  `server`, and `ctx.server`, but whether the app sends them for Cmd-Shift-R is not verified. Discovery does not rely
  on a hint.
- **U2: B.** Not verified from the app, so Cmd-F in a remote preview takes the fallback. From a script,
  `rex.server(label).block.call("com.superlogical.terminal", "process", {block_id, session_id})` works only after
  `rex.server(label).call("session.attach", {session_id = …})`; without it the call returns
  `nil, "… stream is not attached to session … (status=409 code=conflict)"`. Default `rex.block.call` with a remote
  block's id returns `nil, "… session … not found (status=404 code=session_not_found)"`. Calls report failure as a
  second return value, not as a Lua error.
- **U3: B (no ssh host available).** Every host in `rex hosts --json` has an `https://` endpoint.
- **U4: A (detached blocks run their command).** `session.create {"label":"termdown"}` then `session.new_block` with
  `options.command = ["sh","-c","echo ok > /tmp/td-u4; sleep 2"]` wrote the file (fetched with `rex cp`); the block was
  listed with `"placement": "detached"` and was gone from `block ls` after its command exited. **Session ends by itself:
  no.** The empty session was still listed after the block exited, so termdown must kill it. The app's client on the
  host attached the new session at once (it appears in that client's `session_ids` in `client ls`), but no window was
  created.
- **U5: A (gone after SIGINT).** The first stdout line is `localhost:<port>` (`forward-share.stdout`), while
  `forward ls` reports `listen: 127.0.0.1:<port>`. `forward ls -s` showed one `active` `remote` forward whose block is a
  detached `com.superlogical.tunnel.listen`. After `SIGINT`, `rex` exited with status 0, `forward ls` was empty and the
  tunnel block was gone. `SIGTERM` gives the same result (status 0, nothing left).
- **U6.** On the remote, the app client and this Mac's CLI connection both have `kind` and `transport` `tailscale`,
  `node`, `login_name`, `user_id` and `remote_addr`, and no `uid`. `node`, `login_name`, `user_id` and the host part of
  `remote_addr` match between them; the port differs. Locally, `rex whoami` has `kind` and `transport` `unix` with
  `uid`, `gid` and `pid`, and none of `node`, `login_name` or `remote_addr`. The local `tailscale.dns_name` is the Rex
  server's own Tailscale name (with a `-rex` suffix), not the Mac's `node`, so principals are compared only on the same
  server, as the identity rule does.
- **`rex cp` with several sources, one missing: copies nothing.** `rex -S <host> cp :a :missing :b dir/` exits 1 with
  `Error: not found: stat <path>: no such file or directory`, and `dir/` stays empty whatever the order; with every
  source present it copies them all.
- **Also seen.** `target.resolve` exists on revision 23: found is `status: "resolved"` with a `target`, missing is
  `status: "not_found"`, both with exit 0. `list_dir` lists only directories unless `files: true` is passed; then each
  file entry has `file: true`. `rex new` has no `--focus` flag and does not focus the new session.
- **U7: keep the block open, then `rex wait` and `rex capture`.** A finished terminal block keeps its exit status and
  screen only while the block exists. A block without keep-open closes as soon as its command exits with status 0
  (after a non-zero exit it stays open). So the reliable method is to create the block with keep-open (`rex run
  --keep-open`, or `session.new_block` with `options.exit = {"on_completion": false}`). Read the status with
  `rex -S <host> wait <block> -s <session> --json`. It prints `{"exit_code":N}`, plus `"error":"exit status N"` when N
  is not 0, and exits N, whether it starts before or after the command ends. Read the output with
  `rex -S <host> capture -b <block> --trim --unwrap`. Without `--unwrap`, lines wrap at the block's 80 columns; with
  it, a 300-character line comes back whole. Then close the block with `rex -S <host> block close <block> -s <session>`.
  Each method, measured on revision 23:
  - `rex run --wait --json -- …` prints the creation result (`window_id`, `block_ids`, `revision`) as JSON, then exits
    with the child's status, with `Error: exit status N` on stderr. It gives the status but not the output, and it puts
    a window in the session.
  - `rex wait` after the exit works while the block exists. Once an exit-0 block without keep-open has closed, it fails
    with `block or window target "…" not found`, exit 3.
  - `block call process` gives `last_exit` as `{"exit_code":N,"error":"exit status N"}` while the block exists. After
    the block closes it fails the same way.
  - `rex capture` returns the output while the block exists. After the block closes it fails the same way.
- **API revision and `owner`.** `rex -S <host> whoami --json` reports `"api_revision": 23` on that host. Its
  `block ls --json --short=false` rows have only `block_id`, `creator_name`, `flavor`, `host_id`, `label`,
  `placement` and, for placed blocks, `window_id`. They have no `owner` field. (The local revision-31 server's rows do
  have `owner`.) The terminal `size` method on revision 23 returns `"owner": null`.
- **`~` and relative paths on the host.** `rex cp` expands `:~/dir/file` to the home directory, and reads `:dir/file`
  and `:./dir/file` relative to the home directory. It does not expand `:~name/…`: it reads that as a relative path,
  and the error names `<home>/~name/…`. `list_dir` expands `~` and `~/dir`. It reads a relative path (and `""`)
  against the working directory of the terminal's foreground process, checked with a block whose cwd is `/home`. It
  also reads `~name/…` as relative and returns `status: "missing"`. Its `path` field is always the absolute result.
  The fs block's `download_begin`, which `rex cp` uses, documents the same rules: a path is absolute, starts with `~`,
  or is relative to the block's working directory.

## Left to the builder

- Exact file and type names, and how `RelayPump` is structured (dispatch sources or a `poll` loop on a thread).
- ~~Whether the action can pass a reliable server hint (see discovery), and whether `rex.block.call` from the action
  reaches remote blocks (it decides Cmd-F in a remote preview).~~ Settled as U1 and U2 above.
- ~~What principal an `ssh://` host reports, for the theme identity rule.~~ Settled as U3 above (no ssh host).
- ~~Whether `rex forward share` exits cleanly on `SIGINT` and takes its tunnel block with it, or needs the explicit
  `forward close` every time.~~ Settled as U5 above.
- ~~Whether the probe's window flashes enough to need the dedicated-session alternative.~~ Settled by U4 above: the
  probe runs in a detached block and needs no window.
- The parser hook used to list image references (`<picture>` sources: the first `srcset` candidate, as above).
- Exact wording of messages, within the table above.

## Rulings recorded

1. v1 goal: Cmd-Shift-R on any reachable server opens a live preview beside the pane; `termdown open` targets a remote
   pane and file explicitly; the preview follows remote edits. (Goals; Command line.)
2. Discovery is done by termdown with the verified probe, cached per session; the action passes no hint (U1: B).
   (Discovery.)
3. The file is found from the pane's screen, process and pwd through `rex -S`; the transcript lookup runs in one helper
   script, standard-library Python 3, shipped in termdown and copied on demand, which is also the relay, the watcher and
   the existence check. (Finding the file; Running the helper.)
4. Direct transport, the remote pane's size, this Mac's theme; the display check no longer relies on transport. (Theme.)
5. A one-time token before any terminal bytes, never in argv or the environment on the remote, delivered in an
   owner-only file the helper reads and deletes; a loopback listener that dies with its viewer. (Decision 2 below
   replaces "accepts one connection".) (Security.)
6. A per-viewer mirror, images included; the header shows the remote host and path. (Mirroring.)
7. No daemon; one detached process per preview that tears everything down; `doctor` reports leftovers. (Lifecycle.)
8. Editing, review and agent pairing, clicked paths, and a remote shim are out of v1 with messages. (Non-goals;
   Messages.)
9. Neutral examples only. 10. No time or effort estimates.

Where the code or Rex differs from what the rulings assume:

- **Running the helper needs a block.** Rex cannot run a command on a remote server without one (a `rex do` script runs
  on the Mac), so the probe in ruling 3 runs in a detached block, with no window, in a `termdown` session on the host
  that termdown kills when it is done (decision 1, U4).
- **Theme (ruling 4).** On a current server the existing probe wrongly answers `.elsewhere`; on revision 23 it answers
  `.local` only by accident (no `owner`). The identity rule above fixes both.
- **Mirror location (ruling 6).** The mirror is under `~/Library/Caches/termdown/remote/`, not Application Support: it is
  disposable. Records that `doctor` reads stay in Application Support.
- **Spike framing.** The spike's in-band `ESC ]` control messages are replaced by framing, because they could be split
  across reads or forged by text in the pane's input.
- **Action time.** The two `rex.exec` timeouts are lowered so the action fits within Rex's 30 s limit.
- **python3 location.** The helper is started through the login shell, since python3 may only be on that `PATH`.

## Decisions on the open questions

These were the spec's open questions. Each is the orchestrator's call, recorded here as a decision.

1. **Probe location (orchestrator's call).** No window is put in the user's session. `check` and `probe` run in
   detached blocks (no window at all, U4: A) in a session labelled `termdown` on the host, created on demand and killed
   by termdown when it has no probe work left in it, since the session does not end by itself. Relay panes still open
   beside the user's pane.
2. **Listener (orchestrator's call).** The listener accepts several connections, drops any that sends a wrong or late
   token, and keeps listening until the right one arrives or the deadline passes. One wrong connection must not block a
   preview. This replaces ruling 5's "accepts one connection".
3. **Helper on hosts (orchestrator's call).** The hash-named helper stays in `~/.cache/termdown/` on each host between
   uses. `termdown doctor` mentions it; nothing removes it automatically.
4. **Python version (orchestrator's call).** Python 3.8 is the minimum on remote hosts. The helper's `check` mode
   reports an older version with a clear message.
