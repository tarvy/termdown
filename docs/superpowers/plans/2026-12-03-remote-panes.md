# Remote Panes Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** termdown on this Mac previews a Markdown file beside a Rex pane on any reachable Rex server, through a
helper relay in the remote pane, a `rex forward share` tunnel, and a viewer on a Mac pty.

**Architecture:** `pane-files` finds which server holds a pane, reads it through `rex -S`, and runs a Python helper in
probe mode on that host. `termdown open --server` hands off to a detached `termdown remote-preview` process. That process
owns a loopback listener, the forward child, the helper's relay pane, a mirror of the remote file, and `termdown view`
on a pty. The framed wire protocol and the pure parts (discovery, ranking facts, mirror paths, listener, pump) live in
`TermDownCore` so the existing test targets cover them.

**Tech Stack:** Swift 6 (SwiftPM, macOS 14), XCTest and swift-testing, the `rex` CLI, a Python 3.8+ standard-library
helper embedded as a Swift string.

**Spec:** `docs/superpowers/specs/2026-12-03-remote-panes-design.md`. Every executor reads the spec section its task names
before starting.

## Global Constraints

- Swift tools 6.0, platform `.macOS(.v14)`, as in `Package.swift`. No new package dependencies.
- Format: 2-space indentation, line length 120 (`.swift-format`). Run `swift format lint --recursive Sources Tests` on the
  files you touched; fix what it reports in them.
- Build and test: `swift build` and `swift test` from the repo root. A single suite: `swift test --filter <SuiteName>`.
- The helper is one Python file, Python 3.8 or later, standard library only. Minimum version 3.8; `check` mode exit
  status 3 and the message `termdown: this host has Python X.Y.Z; termdown needs Python 3.8 or later` on older versions.
- Privacy (public repo): no real hostnames, tailnet names, usernames, `/Users/<real name>` paths or company or client
  names in code, fixtures, tests, comments, commit messages or branch names. Use `build-host`,
  `https://build-host.example.net`, `/Users/sample`, `/home/sample`, `session:sample-1`, `block:sample-1`. A fixture
  recorded from a real host is rewritten with these before it is added. Before every commit run the private-name
  `git grep` check the orchestrator gives you (it lives in the owner's local, uncommitted instructions) and make sure
  your change adds no hit. The label of the real test host is given to you by the orchestrator and must never be
  committed.
- No time or effort estimates in code, docs, plans or commit messages.
- Commits end with the line `Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>` (or the Opus or Haiku 5.5 line
  for the model that did the task). Never use `--no-verify` or otherwise bypass git hooks. If a hook refuses, report its
  message.
- Rex: never touch Rex sessions or panes the task did not create; never restart Rex servers; never edit the real
  `~/.config/rex/init.lua` (tests use a temp file and `RexFindBinding.Editor(runner: nil, rexPath: nil)`).
- Tests never call the real `rex`, except a test that skips unless `TERMDOWN_LIVE_REX=1` is set (Task 23). Use a fake
  `ProcessRunning` keyed on arguments, as `Tests/TermDownCoreTests/RexPaneDisplayTests.swift` does, and the fixtures
  Task 1 recorded under `Tests/TermDownCoreTests/Fixtures/remote/`; do not invent other shapes for them.
- Constants from the spec (use these exact values): discovery timeout 3 s; HELLO limit 4096 bytes and 5 s; max frame
  payload 1 MiB (1_048_576); data chunk 64 KiB (65_536); accept deadline 6 s for a probe and 7 s for a preview;
  `remote-preview` waits 4 s for the forward's port; max connections 16; ping every 10 s;
  silence limit 30 s; minimum Rex API revision 23; helper poll 250 ms; token 32 bytes as 64 lowercase hex; stale token
  age 60 s; image limits 20 MiB each and 100 per document; image extensions `png jpg jpeg gif webp svg`; split ratio 45
  to the right; Lua timeouts `pane-files` 12 s and `open`/`review` 15 s; `open` waits 12 s for ready; cache entries
  dropped after 30 days.

## Review Focus

1. A remote file path with spaces or non-ASCII characters: it must survive argv, JSON, `rex cp` and the mirror path.
   (Test in Task 8 and Task 18.)
2. A frame split across reads at any byte, and two frames in one read. (Test in Task 2, and the helper's reader in
   Task 5.)
3. The remote pane is closed by the user while `remote-preview` is still waiting for the connection: it must end with
   the helper's last line, not hang. (Test in Task 20.)
4. A host listed twice in `rex hosts` (short label and DNS label, same endpoint) and this Mac's own server listed by its
   network URL: probed once, and the Mac's own counts as local. (Test in Task 4.)
5. A document that references the same image twice, an image outside the document's folder (`../img/a.png`), and a
   missing image: each pulled at most once, the missing one skipped without failing the preview. (Test in Task 8 and
   Task 20.)

---

## File Structure

New, in `Sources/TermDownCore/`: `RelayProtocol.swift` (frames, reader, handshake and control types),
`RexServer.swift` (server identity and the cache), `RexServerLocator.swift` (discovery), `RemoteHelper.swift` (the
embedded helper script and its launch arguments), `RemotePaneFacts.swift` (probe request and ranking closures),
`RemoteMirror.swift` (mirror paths, image references, `rex cp` arguments), `RelayListener.swift` (accepting and checking
connections), `RelayPump.swift` (byte pump), `RexForward.swift` (forward child and the `termdown` helper session),
`RemoteProbe.swift` (probe orchestration), `RemotePreviewRecord.swift` (state file and doctor lines).

New, in `Sources/termdown/`: `RemotePreviewCommand.swift`.

Changed: `SupportPaths.swift`, `RexPaneDisplay.swift`, `ViewerSocket.swift`, `ViewerSocketServer.swift`,
`RexTarget.swift`, `RexFindBinding.swift` (Core); `ViewerControl.swift`, `ViewerHost.swift` (Host);
`ViewerInteraction.swift`, `ViewerInteraction+Keys.swift`, `ViewerInteraction+Pointer.swift` (Interaction);
`PaneFilesCommand.swift`, `OpenCommand.swift`, `ReviewCommand.swift`, `ViewCommand.swift`, `DoctorCommand.swift`,
`main.swift` (termdown); `README.md`; the spec.

---

### Task 1: Settle the open Rex behaviours against the real host

**Tier:** capable

**Files:**
- Modify: `docs/superpowers/specs/2026-12-03-remote-panes-design.md` (new section "Verified on a real host" before
  "Left to the builder"; strike the settled items from "Left to the builder")
- Create: `Tests/TermDownCoreTests/Fixtures/remote/` with sanitized `rex-hosts.json`, `whoami-remote.json`,
  `whoami-local.json`, `target-resolve-found.json`, `target-resolve-missing.json`, `client-ls-remote.json`,
  `block-ls-remote.json`, `forward-ls.json`, `list-dir.json`, `forward-share.stdout`

**Interfaces:**
- Consumes: nothing.
- Produces: the answers U1 to U7, written in the spec, and the fixtures above, which Tasks 3, 4, 9, 17, 18 and 24 load
  by these exact names. `whoami-remote.json` has `api_revision` 23; `block-ls-remote.json` rows have no `owner`.

**Status: done** (commits 41772ca and 4036a1b). The answers are in the spec's "Verified on a real host"; the plan below
keeps only the branch each answer chose:

- U1: B. The action gets no server hint; termdown discovers the server itself (Task 4, Task 19).
- U2: B. Default `rex.block.call` does not reach a remote block. `rex.server(label).block.call` works after
  `rex.server(label).call("session.attach", {session_id = S})` (Task 23).
- U3: B. No `ssh://` host was available; ssh hosts fall back to this Mac's theme (Task 9).
- U4: A. Probes run in a detached block (`session.create` + `session.new_block`, no window) in the host's `termdown`
  session, which does not end by itself, so termdown kills it (Task 17).
- U5: A. `SIGINT` or `SIGTERM` to `forward share` exits 0 and removes the forward and its tunnel block. The first stdout
  line is `localhost:<port>` (Task 17).
- U6: a network principal on the remote has `node`, `login_name`, `user_id` and `remote_addr`, and no `uid` (Task 9).
- U7: a finished block's status and output are read by creating it with keep-open
  (`options.exit = {"on_completion": false}`), then `rex -S H wait <block> -s <session> --json`
  (`{"exit_code":N[,"error":…]}`, exits N), `rex -S H capture -b <block> --trim --unwrap`, then
  `rex -S H block close <block> -s <session>` (Task 17, Task 18).
- Paths: `rex cp` expands `:~/x` and reads `:x` relative to home; `list_dir` expands `~` and `~/x` and reads a
  relative path against the foreground process's cwd (Task 18, Task 22).
- `rex cp` with several sources copies nothing if one is missing (Task 20 keeps a per-file fallback).
- `rex new` has no `--focus` flag; it does not focus the new session.

---

### Task 2: Relay protocol types and frame reader

**Tier:** standard

**Files:**
- Create: `Sources/TermDownCore/RelayProtocol.swift`
- Test: `Tests/TermDownCoreTests/RelayProtocolTests.swift` (swift-testing)

**Interfaces:**
- Consumes: nothing.
- Produces:
  - `public enum RelayFrameType: UInt8, Sendable { case hello = 0x01, welcome = 0x02, refuse = 0x03, input = 0x10, output = 0x11, control = 0x20 }`
  - `public struct RelayFrame: Equatable, Sendable { public var type: RelayFrameType; public var payload: Data; public init(_ type: RelayFrameType, _ payload: Data); public var encoded: Data }`
  - `public enum RelayProtocol` with `static let version = 1`, `maxPayload = 1_048_576`, `chunkSize = 65_536`,
    `helloLimit = 4096`, `helloTimeout: TimeInterval = 5`, `probeAcceptDeadline: TimeInterval = 6`,
    `previewAcceptDeadline: TimeInterval = 7`, `forwardDeadline: TimeInterval = 4`, `maxConnections = 16`,
    `pingInterval: TimeInterval = 10`, `silenceLimit: TimeInterval = 30`, and
    `static func dataFrames(_ type: RelayFrameType, _ bytes: Data) -> [RelayFrame]` (chunks at `chunkSize`).
  - `public enum RelayFrameError: Error, Equatable { case unknownType(UInt8), tooLarge(Int), helloTooLarge(Int), notHelloFirst }`
  - `public struct RelayFrameReader { public init(expectsHelloFirst: Bool); public mutating func feed(_ bytes: Data) throws -> [RelayFrame] }`
  - `public struct RemoteFileState: Codable, Equatable, Sendable { path: String; exists: Bool; size: Int64?; mtimeNs: Int64? }` (JSON keys `path`, `exists`, `size`, `mtime_ns`)
  - `public struct RelayHello: Codable, Equatable, Sendable` with fields `protocolVersion` (key `protocol`), `role`,
    `id`, `token`, `helper`, `python`, `rows: Int?`, `cols: Int?`, `xpx: Int?`, `ypx: Int?`, `term: String?`,
    `rexBlock: String?` (key `rex_block`), `home: String?`, `file: RemoteFileState?`.
  - `public enum RelayRefusal: String, Codable, Sendable { case token, protocolVersion = "protocol", role, id, late }`
  - `public struct RelayExpectation: Sendable { public init(id: String, role: String, token: String); public func check(_ hello: RelayHello) -> RelayRefusal? }` (token compared in constant time over the UTF-8 bytes)
  - `public struct RemoteProbeRequest: Codable, Equatable, Sendable { pids: [Int32]; directories: [String]; home: String; tokens: [String]; claudeDir: String?; searchTime: Double; transcriptTail: Int }` (keys `claude_dir`, `search_time`, `transcript_tail`)
  - `public struct RemoteProbeResult: Codable, Equatable, Sendable { sessionID: String?; sessionDirectory: String?; transcriptDirectory: String?; touched: [Touched]; directories: [String]; files: [String: String]; search: [String: String] }` with nested `public struct Touched: Codable, Equatable, Sendable { path: String; wrote: Bool }`; JSON: `{"session":{"id":…,"directory":…}|null,"transcript_directory":…,"touched":[…],"directories":[…],"files":{…},"search":{…}}`
  - `public enum RelayControl: Equatable, Sendable` with cases `resize(rows: Int, cols: Int, xpx: Int, ypx: Int)`,
    `watch(paths: [String])`, `changed(path: String, size: Int64, mtimeNs: Int64)`, `gone(path: String)`,
    `ping(seq: Int)`, `pong(seq: Int)`, `probe(RemoteProbeRequest)`, `probeResult(RemoteProbeResult)`,
    `bye(reason: String, message: String?)`; `public var json: Data`; `public init(json: Data) throws`. The JSON is the
    payload of a CONTROL frame: an object with `"type"` (`resize`, `watch`, `changed`, `gone`, `ping`, `pong`, `probe`,
    `probe-result`, `bye`) and the fields flat beside it.

- [ ] **Step 1: Write the failing tests**

```swift
import Foundation
import Testing

@testable import TermDownCore

@Suite struct RelayProtocolTests {
  @Test func encodesTypeLengthPayload() {
    #expect(RelayFrame(.input, Data([0x61, 0x62])).encoded == Data([0x10, 0, 0, 0, 2, 0x61, 0x62]))
  }

  @Test func readsAFrameSplitAtEveryOffset() throws {
    let bytes = RelayFrame(.hello, Data("{}".utf8)).encoded + RelayFrame(.input, Data("abc".utf8)).encoded
    for cut in 0...bytes.count {
      var reader = RelayFrameReader(expectsHelloFirst: true)
      let frames = try reader.feed(bytes.prefix(cut)) + reader.feed(bytes.dropFirst(cut))
      #expect(frames == [RelayFrame(.hello, Data("{}".utf8)), RelayFrame(.input, Data("abc".utf8))])
    }
  }

  @Test func rejectsUnknownTypeOversizeAndNonHelloFirst() {
    var a = RelayFrameReader(expectsHelloFirst: false)
    #expect(throws: RelayFrameError.unknownType(0x7f)) { try a.feed(Data([0x7f, 0, 0, 0, 0])) }
    var b = RelayFrameReader(expectsHelloFirst: false)
    #expect(throws: RelayFrameError.tooLarge(1_048_577)) { try b.feed(Data([0x10, 0, 0x10, 0, 0x01])) }
    var c = RelayFrameReader(expectsHelloFirst: true)
    #expect(throws: RelayFrameError.notHelloFirst) { try c.feed(RelayFrame(.input, Data()).encoded) }
    var d = RelayFrameReader(expectsHelloFirst: true)
    #expect(throws: RelayFrameError.helloTooLarge(4097)) { try d.feed(Data([0x01, 0, 0, 0x10, 0x01])) }
  }

  @Test func chunksDataAt64KiB() {
    let frames = RelayProtocol.dataFrames(.output, Data(repeating: 7, count: 65_536 * 2 + 1))
    #expect(frames.map(\.payload.count) == [65_536, 65_536, 1])
    #expect(frames.allSatisfy { $0.type == .output })
  }

  @Test func helloChecks() throws {
    let json = #"{"protocol":1,"role":"relay","id":"p1","token":"aa","helper":"1a2b3c4d","python":"3.12.3","rows":48,"cols":120,"xpx":1680,"ypx":1344,"term":"xterm-rex","rex_block":"block:sample-1","home":"/home/sample","file":{"path":"/home/sample/a.md","exists":true,"size":10,"mtime_ns":5}}"#
    let hello = try JSONDecoder().decode(RelayHello.self, from: Data(json.utf8))
    #expect(hello.rexBlock == "block:sample-1" && hello.file?.mtimeNs == 5)
    #expect(RelayExpectation(id: "p1", role: "relay", token: "aa").check(hello) == nil)
    #expect(RelayExpectation(id: "p1", role: "relay", token: "ab").check(hello) == .token)
    #expect(RelayExpectation(id: "p2", role: "relay", token: "aa").check(hello) == .id)
    #expect(RelayExpectation(id: "p1", role: "probe", token: "aa").check(hello) == .role)
    var old = hello
    old.protocolVersion = 2
    #expect(RelayExpectation(id: "p1", role: "relay", token: "aa").check(old) == .protocolVersion)
  }

  @Test func controlMessagesUseFlatJSONWithType() throws {
    let resize = RelayControl.resize(rows: 10, cols: 20, xpx: 30, ypx: 40)
    let object = try JSONSerialization.jsonObject(with: resize.json) as? [String: Any]
    #expect(object?["type"] as? String == "resize" && object?["cols"] as? Int == 20)
    let all: [RelayControl] = [
      resize, .watch(paths: ["/home/sample/a b.md"]), .changed(path: "/a", size: 3, mtimeNs: 9), .gone(path: "/a"),
      .ping(seq: 1), .pong(seq: 1), .bye(reason: "quit", message: nil),
      .probe(RemoteProbeRequest(pids: [4], directories: ["/d"], home: "/home/sample", tokens: ["a.md"], claudeDir: nil, searchTime: 1, transcriptTail: 12_000_000)),
      .probeResult(RemoteProbeResult(sessionID: "s", sessionDirectory: "/d", transcriptDirectory: nil, touched: [.init(path: "/d/a.md", wrote: true)], directories: ["/d"], files: ["/d/a.md": "/d/a.md"], search: [:])),
    ]
    for message in all { #expect(try RelayControl(json: message.json) == message) }
    let probeResult = try JSONSerialization.jsonObject(with: all.last!.json) as? [String: Any]
    #expect(probeResult?["type"] as? String == "probe-result")
    #expect((probeResult?["session"] as? [String: Any])?["id"] as? String == "s")
  }
}
```

- [ ] **Step 2: Run to verify it fails**

Run: `swift test --filter RelayProtocolTests`
Expected: build failure, `cannot find 'RelayFrame' in scope`.

- [ ] **Step 3: Implement `RelayProtocol.swift`**

The reader keeps a buffer; it checks the type byte as soon as it arrives, the length as soon as 5 bytes are buffered
(`> helloLimit` for the first frame when `expectsHelloFirst`, `> maxPayload` otherwise), and returns complete frames
in order. `RelayControl` uses a hand-written `Codable` (a `type` key and flat fields, snake_case).

- [ ] **Step 4: Run to verify it passes**

Run: `swift test --filter RelayProtocolTests`
Expected: all 6 tests pass.

- [ ] **Step 5: Commit**

```bash
git add Sources/TermDownCore/RelayProtocol.swift Tests/TermDownCoreTests/RelayProtocolTests.swift
git commit -m "Add the remote relay frame protocol"
```

---

### Task 3: Server identity and the server cache

**Tier:** standard

**Files:**
- Create: `Sources/TermDownCore/RexServer.swift`
- Modify: `Sources/TermDownCore/SupportPaths.swift`
- Test: `Tests/TermDownCoreTests/RexServerTests.swift` (swift-testing)

**Interfaces:**
- Consumes: fixtures `remote/whoami-remote.json`, `remote/whoami-local.json` from Task 1.
- Produces:
  - `public struct RexServer: Codable, Equatable, Sendable { public var label: String; public var endpoint: String; public var instanceID: String; public var hostID: String?; public var apiRevision: Int; public var isLocal: Bool }`
  - `RexServer.minimumAPIRevision = 23`
  - `public static func fromWhoami(_ data: Data, label: String, isLocal: Bool) -> RexServer?` (reads `endpoint`,
    `instance_id`, `host_id`, `api_revision`)
  - `public func rexArguments(_ rest: [String]) -> [String]` → `rest` when local, `["-S", label] + rest` otherwise.
  - `public struct RexServerCache: Codable, Equatable, Sendable` with `public var sessions: [String: SessionEntry] = [:]`
    (`SessionEntry { instance: String; checked: Double }`) and `public var servers: [String: ServerEntry] = [:]`, so
    `RexServerCache()` makes an empty cache (Task 24's tests use it); `servers` is keyed by `instance_id`
    (`ServerEntry { label, endpoint, hostID: String?, apiRevision: Int, helper: HelperEntry? }`,
    `HelperEntry { hash: String; python: String }`), and:
    - `public static func load(_ url: URL) -> RexServerCache` (empty when missing or unreadable)
    - `public func save(_ url: URL) throws` (atomic, 0600, creates the directory 0700)
    - `public func server(session: String) -> RexServer?`
    - `public mutating func remember(session: String, server: RexServer, now: Date)` (also prunes session entries
      older than 30 days)
    - `public mutating func forget(session: String)`
    - `public mutating func recordHelper(instance: String, hash: String, python: String)`
    - `public func helper(instance: String) -> HelperEntry?`
  - `SupportPaths`: `public var cachesRoot: URL` (`Library/Caches/termdown`), `serverCache` (`cachesRoot/servers.json`),
    `serverCacheLock` (`root/servers.lock`), `mirrorRoot` (`cachesRoot/remote`), `remoteRecordsDirectory`
    (`root/remote`).

- [ ] **Step 1: Write the failing tests**

```swift
@Suite struct RexServerTests {
  func fixture(_ name: String) throws -> Data {
    try Data(contentsOf: #require(Bundle.module.url(forResource: "Fixtures/remote/\(name)", withExtension: nil)))
  }

  @Test func readsIdentityFromWhoami() throws {
    let server = try #require(RexServer.fromWhoami(try fixture("whoami-remote.json"), label: "build-host", isLocal: false))
    #expect(server.endpoint == "https://build-host.example.net")
    #expect(server.apiRevision == 23)
    #expect(server.rexArguments(["ls"]) == ["-S", "build-host", "ls"])
  }

  @Test func localServerAddsNoFlag() throws {
    let server = try #require(RexServer.fromWhoami(try fixture("whoami-local.json"), label: "", isLocal: true))
    #expect(server.rexArguments(["ls"]) == ["ls"])
  }

  @Test func cacheRoundTripsAndPrunes() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "/servers.json")
    let server = RexServer(label: "build-host", endpoint: "https://build-host.example.net", instanceID: "i1", hostID: "h1", apiRevision: 23, isLocal: false)
    var cache = RexServerCache.load(url)
    cache.remember(session: "session:old", server: server, now: Date(timeIntervalSince1970: 0))
    cache.remember(session: "session:sample-1", server: server, now: Date(timeIntervalSince1970: 40 * 86_400))
    cache.recordHelper(instance: "i1", hash: "1a2b3c4d", python: "3.12.3")
    try cache.save(url)
    let loaded = RexServerCache.load(url)
    #expect(loaded.server(session: "session:sample-1") == server)
    #expect(loaded.server(session: "session:old") == nil)
    #expect(loaded.helper(instance: "i1")?.python == "3.12.3")
    #expect(RexServerCache().sessions.isEmpty)
    let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    #expect(mode == 0o600)
  }
}
```

- [ ] **Step 2: Run to verify it fails**

Run: `swift test --filter RexServerTests`
Expected: build failure, `cannot find 'RexServer' in scope`.

- [ ] **Step 3: Implement `RexServer.swift` and the `SupportPaths` properties**

- [ ] **Step 4: Run to verify it passes**

Run: `swift test --filter RexServerTests`
Expected: 3 tests pass.

- [ ] **Step 5: Commit**

```bash
git add Sources/TermDownCore/RexServer.swift Sources/TermDownCore/SupportPaths.swift Tests/TermDownCoreTests/RexServerTests.swift
git commit -m "Add Rex server identity and the per-session server cache"
```

---

### Task 4: Find the server that holds a pane

**Tier:** standard

**Files:**
- Create: `Sources/TermDownCore/RexServerLocator.swift`
- Test: `Tests/TermDownCoreTests/RexServerLocatorTests.swift` (XCTest)

**Interfaces:**
- Consumes: `RexServer`, `RexServerCache`, `SupportPaths.serverCache`, `.serverCacheLock` (Task 3); `OpenLock.holding(_:_:)`
  (existing, `Sources/TermDownCore/OpenLock.swift`); fixtures `rex-hosts.json`, `target-resolve-found.json`,
  `target-resolve-missing.json`, `whoami-*.json` (Task 1).
- Produces:
  - `public struct RexServerLocator: @unchecked Sendable { public init(rex: String, runner: ProcessRunning, cache: URL, lock: URL, now: @escaping () -> Date = Date.init); public var timeout: TimeInterval = 3 }` (the runner must be safe to call from several threads; `ProcessRunner` is)
  - `public enum RexServerLocatorError: Error, Equatable, CustomStringConvertible { case notFound(noAnswer: [String]); case tooOld(label: String, revision: Int); case noAnswer(label: String) }` with the spec's messages:
    - `notFound([])` → `termdown: no Rex server this Mac knows holds this pane`
    - `notFound(["build-host","lab"])` → `termdown: could not find the Rex server for this pane. No answer from: build-host, lab (after 3s). Check them with rex hosts check.`
    - `tooOld("build-host", 21)` → `termdown: build-host runs Rex API revision 21; previews of its panes need revision 23 or later. Update Rex on build-host.`
    - `noAnswer("build-host")` → `termdown: build-host did not answer (after 3s)`
  - `public func locate(block: String, session: String?) throws -> RexServer` (no server hint: the action does not
    get one, Task 1 U1)
  - `public func identify(label: String) throws -> RexServer` (whoami on that label with the 3 s timeout; same
    "this Mac reached by network counts as local" and revision checks as `locate`; throws `noAnswer(label)` when whoami
    fails, `tooOld` when the revision is below 23). `locate` uses it after a resolve; Task 22 uses it for `--server`.
  - `public static func candidateLabels(hostsJSON: Data) -> [String]` (in `rex hosts` order, dropping `home` and any
    later host whose first endpoint equals an earlier one's; public because Task 22 and Task 24 use it)
  - `static func resolved(_ targetResolveJSON: Data) -> Bool` (first result's `status == "resolved"`)

Calls the runner makes (exact argv after the `rex` path):
- local resolve: `["--timeout", "3s", "api", "call", "target.resolve", "{\"kinds\":[\"block\"],\"queries\":[\"<block>\"]}"]`
- remote resolve: `["-S", label, "--timeout", "3s", "api", "call", "target.resolve", <same json>]`
- hosts: `["hosts", "--json"]`; whoami: `["whoami", "--json"]` and `["-S", label, "--timeout", "3s", "whoami", "--json"]`.

Order: local resolve; cache by session, with a resolve to confirm; probe all candidate labels concurrently and return on
the first resolve; `identify(label:)` (whoami; if its `instance_id` equals the local whoami's, the local server; check
`apiRevision >= 23`); write the cache under the lock.

- [ ] **Step 1: Write the failing tests**

Use a fake runner `FakeRex: ProcessRunning, @unchecked Sendable` whose `answers: [String: (delay: TimeInterval, status: Int32, json: Data)]` is keyed on `arguments.joined(separator: " ")`, records calls under a lock, and sleeps `delay` before answering. It also records, under the same lock, each call that has finished (`finished: [String]`), so a test can check that a slow call was still running.

```swift
func testLocalPaneNeverAsksHosts() throws {
  let rex = FakeRex(); rex.answer(local: found)
  let server = try locator(rex).locate(block: "block:sample-1", session: "session:sample-1")
  XCTAssertTrue(server.isLocal)
  XCTAssertFalse(rex.calls.contains { $0.contains("hosts") })
}

func testDuplicateEndpointsAreProbedOnce() throws {
  XCTAssertEqual(RexServerLocator.candidateLabels(hostsJSON: try fixture("rex-hosts.json")), ["build-host", "lab"])
}

func testFirstResolverWinsWithoutWaitingForASlowHost() throws {
  let rex = FakeRex(); rex.answer(local: missing)
  rex.answer(label: "lab", delay: 2.5, json: missing); rex.answer(label: "build-host", json: found)
  rex.answer(whoami: "build-host", json: try fixture("whoami-remote.json"))
  let start = Date()
  let server = try locator(rex).locate(block: "block:sample-1", session: "session:sample-1")
  XCTAssertEqual(server.label, "build-host")
  XCTAssertLessThan(Date().timeIntervalSince(start), 1.5)
  XCTAssertFalse(rex.finished.contains { $0.hasPrefix("-S lab") })  // the slow host had not answered yet
}

func testCachedServerIsConfirmedAndUsed() throws { /* cache has session → build-host; remote resolve found; asserts no "hosts --json" call */ }
func testStaleCacheFallsThroughAndIsRewritten() throws { /* cache says lab; lab resolve missing; probe finds build-host; reloaded cache maps session to build-host */ }
func testThisMacReachedByNetworkCountsAsLocal() throws { /* remote whoami instance_id == local whoami instance_id → isLocal */ }
func testNothingFoundListsHostsThatDidNotAnswer() { /* lab exits non-zero (timeout); build-host missing → error == .notFound(noAnswer: ["lab"]) */ }
func testOldServerIsRefused() { /* whoami api_revision 21 → .tooOld(label: "build-host", revision: 21) */ }
func testIdentifyByLabel() throws { /* identify(label: "build-host") with whoami-remote.json → label build-host, apiRevision 23, not local; whoami exits 1 → .noAnswer(label: "build-host") */ }
func testErrorMessages() {
  XCTAssertEqual(RexServerLocatorError.notFound(noAnswer: ["build-host", "lab"]).description,
    "termdown: could not find the Rex server for this pane. No answer from: build-host, lab (after 3s). Check them with rex hosts check.")
  XCTAssertEqual(RexServerLocatorError.notFound(noAnswer: []).description, "termdown: no Rex server this Mac knows holds this pane")
  XCTAssertEqual(RexServerLocatorError.tooOld(label: "build-host", revision: 21).description,
    "termdown: build-host runs Rex API revision 21; previews of its panes need revision 23 or later. Update Rex on build-host.")
}
```

Write the elided test bodies with the same helpers; each asserts exactly what its comment says.

- [ ] **Step 2: Run to verify it fails**

Run: `swift test --filter RexServerLocatorTests`
Expected: build failure, `cannot find 'RexServerLocator' in scope`.

- [ ] **Step 3: Implement `RexServerLocator.swift`**

Run the probes on a concurrent `DispatchQueue`, one work item per label; a `DispatchSemaphore` is signalled on the first
resolve or when all have finished; results of late probes are dropped.

- [ ] **Step 4: Run to verify it passes**

Run: `swift test --filter RexServerLocatorTests`
Expected: 10 tests pass.

- [ ] **Step 5: Commit**

```bash
git add Sources/TermDownCore/RexServerLocator.swift Tests/TermDownCoreTests/RexServerLocatorTests.swift
git commit -m "Find which Rex server holds a pane"
```

---

### Task 5: The helper script: check, token, handshake and relay

**Tier:** capable

**Files:**
- Create: `Sources/TermDownCore/RemoteHelper.swift`
- Create: `Tests/TermDownCoreTests/RemoteHelperTestSupport.swift` (the shared test helpers below; Task 6 uses them)
- Test: `Tests/TermDownCoreTests/RemoteHelperRelayTests.swift` (XCTest)

**Interfaces:**
- Consumes: `RelayFrame`, `RelayFrameReader`, `RelayHello`, `RelayControl`, `RelayProtocol` (Task 2).
- Produces:
  - `public enum RemoteHelper` with `public static let script: String` (a raw string literal `#"""…"""#` holding the
    whole Python file), `public static var hash: String` (first 8 lowercase hex of SHA-256 of `script`'s UTF-8),
    `public static var fileName: String` (`"termdown-helper-\(hash).py"`), `public static let remoteDirectory = "~/.cache/termdown"`,
    `public static let minimumPython = "3.8"`.
  - Python CLI: `python3 HELPER check`; `python3 HELPER relay --id ID --port PORT --file PATH`;
    `python3 HELPER probe --id ID --port PORT` (probe is filled in by Task 6; in this task `probe` connects, does the
    handshake with role `probe`, and on a `probe` control message answers with an empty `probe-result`).

Helper behaviour (spec, "Running the helper" and "Wire protocol"):
- `check`: prints `python 3.12.3` (the running version) and exits 0; on Python < 3.8 prints
  `termdown: this host has Python X.Y.Z; termdown needs Python 3.8 or later` to stderr and exits 3. The version check is
  the first statement after the imports. Python compiles the whole file before it runs any of it, so the whole file
  avoids syntax newer than 3.6: no assignment expressions (`:=`) and no positional-only parameters (`/`). f-strings are
  allowed. An interpreter too old to compile the file exits 1 with `SyntaxError` on stderr; Task 18 reports that as
  "too old".
- Start (`relay`/`probe`): on Linux set the process name to `termdown` with `ctypes.CDLL(None).prctl(15, b"termdown", 0, 0, 0)`, ignoring any error.
  Then in `~/.cache/termdown/run/`: read `<id>.token`, require a regular file owned by `os.getuid()` with mode `0o600`,
  unlink it; delete other `*.token` older than 60 s; delete `../termdown-helper-*.py` whose hash is not its own.
  A missing or bad token: print `termdown: no valid token for this preview` and exit 2.
- Connect to `127.0.0.1:PORT`, `TCP_NODELAY`, send HELLO (role, id, token, helper hash, python version, size from
  `TIOCGWINSZ` on fd 1, `TERM`, `REX_BLOCK`, `HOME`, and for `relay` the `file` state from `os.stat`). Wait for WELCOME,
  sending nothing else before it (the Mac treats any frame between HELLO and WELCOME as a protocol error); on REFUSE
  print `termdown: ` followed by the REFUSE payload's `message` when it has one, else
  `termdown: this Mac refused the connection`, and exit 4.
- `relay`: raw mode on fd 0 (`tty.setraw`), restore on every exit path; `select` on fd 0, the socket and a SIGWINCH
  self-pipe; fd 0 bytes → INPUT frames; OUTPUT frames → written fully to fd 1; SIGWINCH → `resize`; `ping` → `pong`;
  send `ping` every 10 s; `bye` from the Mac → restore and exit 0 (print its `message` and wait for a key first, if
  given). EOF or error without `bye`: restore, print
  `termdown: the preview closed: the connection to this Mac was lost. Press any key.`, wait for one byte on fd 0, exit 1.

- [ ] **Step 1: Write the failing tests**

The tests skip with `XCTSkip` when `/usr/bin/python3` is missing. Put these helpers in
`RemoteHelperTestSupport.swift` as internal free functions, so Task 6 can call them:
`writeHelper(home: URL) -> URL` writes `RemoteHelper.script` to `home/.cache/termdown/<fileName>`;
`writeToken(home:id:token:mode:)`; `listen() -> (fd: Int32, port: Int)` on `127.0.0.1:0`;
`spawnUnderPTY(arguments:home:) -> (process: Process, master: Int32)` using `openpty` and a 24x80 size, environment
`HOME=home`, `TERM=xterm-rex`, `REX_BLOCK=block:sample-1`; `readFrames(fd:until:)` using `RelayFrameReader`;
`runHelper(_ arguments: [String]) -> (status: Int32, stdout: String, stderr: String)` with a plain `Process`; and
`waitFor(_ deadline: TimeInterval = 5, _ condition: () -> Bool) -> Bool`, a loop that polls every 50 ms. Tests wait
with `waitFor` or a read with a deadline, never a fixed sleep.

```swift
func testCheckPrintsVersion() throws {
  let out = try runHelper(["check"])  // plain Process, captures stdout
  XCTAssertTrue(out.stdout.hasPrefix("python 3."))
  XCTAssertEqual(out.status, 0)
}

func testRelayHandshakeCarriesTokenSizeAndBlockAndUnlinksToken() throws {
  // token "ab"*32 mode 0600; spawn `relay --id p1 --port P --file <tmp>/a b.md`
  // accept, read first frame: type .hello; decode RelayHello
  XCTAssertEqual(hello.token, String(repeating: "ab", count: 32))
  XCTAssertEqual(hello.rows, 24); XCTAssertEqual(hello.cols, 80)
  XCTAssertEqual(hello.rexBlock, "block:sample-1")
  XCTAssertEqual(hello.file?.path.hasSuffix("a b.md"), true)
  XCTAssertFalse(FileManager.default.fileExists(atPath: tokenPath))
}

func testTokenWithWrongModeIsRejected() throws { /* mode 0644 → exit status 2, no connection made */ }

func testBytesFlowBothWaysAfterWelcome() throws {
  // send WELCOME; write "x" to the pty master → expect an INPUT frame with "x"
  // send OUTPUT "hello" → read "hello" from the pty master
}

func testResizeIsReported() throws {
  // after WELCOME set master size 30x100 with TIOCSWINSZ, then kill(process.processIdentifier, SIGWINCH): the pty is
  // not the child's controlling tty, so TIOCSWINSZ alone sends no signal → CONTROL resize rows 30 cols 100
}

func testRefuseEndsWithMessage() throws {
  // send REFUSE {"code":"token"} → pty shows "termdown: this Mac refused the connection"; exit status 4
  // again with REFUSE {"code":"protocol","message":"the helper on build-host speaks protocol 2; this termdown speaks 1. Run termdown setup and try again."}
  // → pty shows "termdown: the helper on build-host speaks protocol 2; …"; exit status 4
}

func testByeEndsCleanly() throws { /* send CONTROL bye reason "quit" → exit status 0 */ }

func testFramesSplitAcrossWritesAreRead() throws {
  // After HELLO, write the WELCOME frame one byte at a time with 20 ms gaps, then an OUTPUT frame split mid-header:
  // the pty master reads the OUTPUT payload exactly once and the helper is still running.
}

func testHashNamesTheFile() {
  XCTAssertEqual(RemoteHelper.hash.count, 8)
  XCTAssertEqual(RemoteHelper.fileName, "termdown-helper-\(RemoteHelper.hash).py")
}
```

Also add a test that runs `/usr/bin/python3 -m py_compile <helper path>` and expects status 0, and one that checks the
script contains neither `:=` nor a `def` line with a bare `/` parameter. CI also runs `py_compile` under the oldest
Python 3 it has.

- [ ] **Step 2: Run to verify it fails**

Run: `swift test --filter RemoteHelperRelayTests`
Expected: build failure, `cannot find 'RemoteHelper' in scope`.

- [ ] **Step 3: Write the helper in `RemoteHelper.swift`**

Structure of the Python file (names fixed so Task 6 can extend it): `def check_version()`, `def read_token(run_dir, id)`,
`def sweep(cache_dir, own_name)`, `class Frames` (encode, and an incremental `feed(data) -> list` reader with the same
rules as `RelayFrameReader`), `def connect(port)`, `def handshake(sock, hello) -> bool`, `def relay(args)`,
`def probe(args)` (Task 6 fills it), `class Watcher` (Task 6 fills it; here a stub with `set(paths)` and
`poll() -> list`), `def main(argv)`.

- [ ] **Step 4: Run to verify it passes**

Run: `swift test --filter RemoteHelperRelayTests`
Expected: 11 tests pass (or skipped when python3 is missing).

- [ ] **Step 5: Commit**

```bash
git add Sources/TermDownCore/RemoteHelper.swift Tests/TermDownCoreTests/RemoteHelperTestSupport.swift Tests/TermDownCoreTests/RemoteHelperRelayTests.swift
git commit -m "Add the remote helper's check and relay modes"
```

---

### Task 6: The helper script: file watcher and probe

**Tier:** capable

**Files:**
- Modify: `Sources/TermDownCore/RemoteHelper.swift` (the `Watcher` class and `probe`)
- Test: `Tests/TermDownCoreTests/RemoteHelperProbeTests.swift` (XCTest)

**Interfaces:**
- Consumes: `RemoteHelper.script`, its `Watcher` stub and `probe(args)` stub (Task 5); `RemoteProbeRequest`,
  `RemoteProbeResult`, `RelayControl.watch/changed/gone/probe/probeResult` (Task 2); `PaneFiles.session`,
  `PaneFiles.transcript`, `PaneFiles.rank`, `PaneFiles.search` (existing, `Sources/TermDownCore/PaneFiles.swift`),
  whose rules the probe mirrors.
- Produces: the helper's watch and probe behaviour.

Rules:
- `Watcher`: on `watch`, replace the path list. Each path new to the list is reported at once with its current state:
  `changed` with its size and `mtime_ns` if it exists, `gone` if not (Task 20 reads image sizes from this, for the
  20 MiB limit, and skips missing images without a failing `rex cp`). Then every 250 ms `os.stat` each path; a path
  whose `(mtime_ns, size, ino)` changed is reported as `changed` once the same triple is seen on two polls in a row; a
  path that stops existing is reported `gone` once; a gone path that exists again is reported `changed`.
- `probe`: on the `probe` control message, compute and send `probe-result`, then `bye` and exit 0:
  - Claude directory: `claude_dir`, else `$CLAUDE_CONFIG_DIR`, else `~/.claude`.
  - Session: first pid with `sessions/<pid>.json` holding a non-empty `sessionId` (as `PaneFiles.session`).
  - Transcript: every `projects/*/<id>.jsonl`, last `transcript_tail` bytes, drop the first partial line; `cwd` from the
    last 400 lines (newest first); `tool_use` blocks named `Write`, `Edit`, `MultiEdit` (wrote) or `Read` with a Markdown
    `file_path` (as `PaneFiles.transcript`).
  - `directories`: the request's, with the session's `cwd` and the transcript `cwd` moved to the front (transcript first),
    as `PaneFilesCommand` does.
  - `files`: for every token (after `~/` expansion with `home`) and every directory, the candidate path
    (absolute token as is; otherwise `os.path.normpath(join(dir, token))`), plus every touched path, plus every search
    hit below; each that is an existing regular file maps to `os.path.realpath`. (Task 7's `exists` reads only
    `files`, so a search hit missing from it would be dropped.)
  - `search`: for tokens containing `/` that resolved nowhere, the bounded walk of `PaneFiles.search` (skip `.git`,
    `node_modules`, `.build`, `.venv`; stop after `search_time` seconds). Key each hit by the suffix `PaneFiles.rank`
    builds from the token: `os.path.normpath(token)`, then strip leading `./`, `../` and `/` until none is left
    (`../deep/day-1/t.md` → `deep/day-1/t.md`), not by the raw token.

- [ ] **Step 1: Write the failing tests**

The tests skip without `/usr/bin/python3`, and call the helpers in `RemoteHelperTestSupport.swift` (Task 5).

```swift
func testProbeMatchesPaneFilesOnTheTranscriptFixture() throws {
  // Build <tmp>/claude/sessions/4242.json {"sessionId":"abc","cwd":"<tmp>/proj"} and
  // <tmp>/claude/projects/p/abc.jsonl with one Write of <tmp>/proj/docs/plan.md and one Read of <tmp>/proj/notes.md;
  // create both files and <tmp>/proj/deep/day-1/thread.md.
  let request = RemoteProbeRequest(pids: [4242], directories: [tmp + "/proj"], home: tmp, tokens: ["docs/plan.md", "day-1/thread.md", "missing.md"], claudeDir: tmp + "/claude", searchTime: 1, transcriptTail: 12_000_000)
  let result = try runProbe(request)
  XCTAssertEqual(result.sessionID, "abc")
  XCTAssertEqual(result.touched, [.init(path: tmp + "/proj/docs/plan.md", wrote: true), .init(path: tmp + "/proj/notes.md", wrote: false)])
  XCTAssertEqual(result.files[tmp + "/proj/docs/plan.md"], realpath(tmp + "/proj/docs/plan.md"))
  XCTAssertNil(result.files[tmp + "/proj/missing.md"])
  XCTAssertEqual(result.search["day-1/thread.md"], tmp + "/proj/deep/day-1/thread.md")
  XCTAssertEqual(result.files[tmp + "/proj/deep/day-1/thread.md"], realpath(tmp + "/proj/deep/day-1/thread.md"))
  // The same inputs through Swift give the same facts:
  let swiftSession = PaneFiles.session(pids: [4242], claudeDirectory: URL(fileURLWithPath: tmp + "/claude"))
  XCTAssertEqual(swiftSession?.id, result.sessionID)
}

func testNoClaudeSessionStillChecksFiles() throws { /* no sessions dir → sessionID nil, touched [], files has plan.md */ }

func testSearchKeysAreNormalisedSuffixes() throws { /* token "./../deep/day-1/thread.md" → search key "deep/day-1/thread.md" */ }

func testWatcherReportsChangeGoneAndBack() throws {
  // relay mode under a pty; after WELCOME send watch [file, missing] → CONTROL changed for file with its current size
  // and gone for missing, at once; append to the file → changed with the new size; delete it → gone; recreate → changed. Read each message with a 5 s deadline (readFrames / waitFor), never a
  // fixed sleep: the watcher polls every 250 ms and reports a change only after two equal polls.
}
```

- [ ] **Step 2: Run to verify it fails**

Run: `swift test --filter RemoteHelperProbeTests`
Expected: FAIL: the probe answers an empty `probe-result` (`sessionID` is nil).

- [ ] **Step 3: Implement `Watcher` and `probe` in the script**

- [ ] **Step 4: Run to verify it passes**

Run: `swift test --filter RemoteHelperProbeTests` then `swift test --filter RemoteHelperRelayTests`
Expected: all pass.

- [ ] **Step 5: Commit**

```bash
git add Sources/TermDownCore/RemoteHelper.swift Tests/TermDownCoreTests/RemoteHelperProbeTests.swift
git commit -m "Add the remote helper's file watcher and probe"
```

---

### Task 7: Rank remote pane files from probe facts

**Tier:** cheap

**Files:**
- Create: `Sources/TermDownCore/RemotePaneFacts.swift`
- Test: `Tests/TermDownCoreTests/RemotePaneFactsTests.swift` (swift-testing)

**Interfaces:**
- Consumes: `RemoteProbeRequest`, `RemoteProbeResult` (Task 2); `PaneFiles.tokens(in:)` (internal, same module),
  `PaneFiles.rank(text:directories:touched:home:exists:resolve:search:)`, `PaneFile` (existing).
- Produces:
  - `public enum RemotePaneFacts`
  - `public static func request(text: String, pids: [Int32], directories: [String], home: String) -> RemoteProbeRequest`
    (tokens are `PaneFiles.tokens(in: text).map(\.token)`, deduplicated in order; `searchTime: PaneFiles.searchTime`,
    `transcriptTail: PaneFiles.transcriptTail`, `claudeDir: nil`)
  - `public static func rank(text: String, result: RemoteProbeResult, home: String) -> [PaneFile]` (calls
    `PaneFiles.rank` with `directories: result.directories`, `touched: result.touched` mapped to `PaneFiles.Touched`,
    `exists: { result.files[$0] != nil || result.files.values.contains($0) }`, `resolve: { result.files[$0] ?? $0 }`,
    `search: { _, suffixes in result.search.filter { suffixes.contains($0.key) } }`). This relies on two rules of the
    helper (Task 6): every search hit is also in `files`, and `search` is keyed by the suffix `PaneFiles.rank` builds
    (leading `./`, `../` and `/` stripped).

- [ ] **Step 1: Write the failing tests**

```swift
@Suite struct RemotePaneFactsTests {
  @Test func requestCarriesTokensOnce() {
    let request = RemotePaneFacts.request(text: "see docs/plan.md and docs/plan.md, ~/n.md", pids: [7], directories: ["/home/sample/p"], home: "/home/sample")
    #expect(request.tokens == ["docs/plan.md", "~/n.md"])
    #expect(request.transcriptTail == PaneFiles.transcriptTail)
  }

  @Test func ranksLikeALocalPane() {
    let result = RemoteProbeResult(
      sessionID: "abc", sessionDirectory: "/home/sample/p", transcriptDirectory: "/home/sample/p",
      touched: [.init(path: "/home/sample/p/edited.md", wrote: true), .init(path: "/home/sample/p/read.md", wrote: false)],
      directories: ["/home/sample/p"],
      files: ["/home/sample/p/docs/plan.md": "/home/sample/p/docs/plan.md", "/home/sample/n.md": "/home/sample/n.md",
              "/home/sample/p/edited.md": "/home/sample/p/edited.md", "/home/sample/p/read.md": "/home/sample/p/read.md",
              "/home/sample/p/x/day-1/t.md": "/home/sample/p/x/day-1/t.md"],
      search: ["day-1/t.md": "/home/sample/p/x/day-1/t.md"])
    let ranked = RemotePaneFacts.rank(text: "docs/plan.md\n./day-1/t.md\n~/n.md", result: result, home: "/home/sample")
    #expect(ranked.map(\.path) == ["/home/sample/n.md", "/home/sample/p/x/day-1/t.md", "/home/sample/p/docs/plan.md", "/home/sample/p/edited.md", "/home/sample/p/read.md"])
    #expect(ranked.map(\.why) == [.onScreen, .onScreen, .onScreen, .edited, .read])
  }
}
```

- [ ] **Step 2: Run to verify it fails**

Run: `swift test --filter RemotePaneFactsTests`
Expected: build failure, `cannot find 'RemotePaneFacts' in scope`.

- [ ] **Step 3: Implement `RemotePaneFacts.swift`**

- [ ] **Step 4: Run to verify it passes**

Run: `swift test --filter RemotePaneFactsTests`
Expected: 2 tests pass.

- [ ] **Step 5: Commit**

```bash
git add Sources/TermDownCore/RemotePaneFacts.swift Tests/TermDownCoreTests/RemotePaneFactsTests.swift
git commit -m "Rank a remote pane's files from the helper's probe"
```

---

### Task 8: Mirror paths and image references

**Tier:** standard

**Files:**
- Create: `Sources/TermDownCore/RemoteMirror.swift`
- Test: `Tests/TermDownCoreTests/RemoteMirrorTests.swift` (swift-testing)

**Interfaces:**
- Consumes: `SupportPaths.mirrorRoot` (Task 3).
- Produces:
  - `public struct RemoteMirror: Sendable { public let directory: URL; public init(root: URL, id: String) }`
    (`directory = root/<id>`)
  - `public func localPath(forRemote path: String) -> URL` → `directory/root/<path without leading slash>`
  - `public func create() throws` (0700) and `public func remove()`
  - `public static func imageReferences(in markdown: String, documentPath: String) -> [String]`: remote absolute paths,
    deduplicated in order, normalised (`..` resolved), for relative sources in `![alt](src "title")`, reference
    definitions `[id]: src`, `<img src="…">` and `<source srcset="…">` (the first candidate of each `srcset`
    attribute, as the renderer's `Lowering.firstCandidate` takes it); skipping any
    with a scheme (`http:`, `https:`, `data:` …), anchors, absolute `/` paths outside the document's tree are kept
    (they are remote absolute paths), and any whose extension is not `png jpg jpeg gif webp svg` (case-insensitive).
    At most 100.
  - `public static let maxImageBytes: Int64 = 20 * 1_048_576`
  - `public static func copyArguments(server: RexServer, remotePaths: [String], mirror: RemoteMirror) -> [[String]]`:
    one argv per distinct remote directory, `server.rexArguments(["cp"] + paths.map { ":" + $0 } + [localDir + "/"])`,
    in first-seen order.
  - `public static func singleCopyArguments(server: RexServer, remotePath: String, mirror: RemoteMirror) -> [String]`:
    the argv for one file. `rex cp` copies nothing when one source is missing, so Task 20 falls back to one copy per
    file for a group that failed, and skips the files that still fail.

- [ ] **Step 1: Write the failing tests**

```swift
@Suite struct RemoteMirrorTests {
  let mirror = RemoteMirror(root: URL(fileURLWithPath: "/Users/sample/Library/Caches/termdown/remote"), id: "p1")

  @Test func mapsRemotePathsUnderRoot() {
    #expect(mirror.localPath(forRemote: "/home/sample/my notes/plan é.md").path
      == "/Users/sample/Library/Caches/termdown/remote/p1/root/home/sample/my notes/plan é.md")
  }

  @Test func findsRelativeImagesOnceAndSkipsURLs() {
    let doc = """
      ![a](img/a.png) ![b](../shared/b.JPG "t") ![a again](img/a.png)
      ![web](https://example.net/x.png) ![data](data:image/png;base64,AA) [link](other.md)
      [ref]: img/c.webp
      <img src="img/d.svg"><picture><source srcset="img/e.png 2x, img/f.png 1x"></picture>
      ![not image](notes.txt)
      """
    #expect(RemoteMirror.imageReferences(in: doc, documentPath: "/home/sample/p/docs/plan.md") == [
      "/home/sample/p/docs/img/a.png", "/home/sample/p/shared/b.JPG", "/home/sample/p/docs/img/c.webp",
      "/home/sample/p/docs/img/d.svg", "/home/sample/p/docs/img/e.png",
    ])
  }

  @Test func groupsCopiesByDirectory() {
    let server = RexServer(label: "build-host", endpoint: "https://build-host.example.net", instanceID: "i", hostID: nil, apiRevision: 23, isLocal: false)
    let argv = RemoteMirror.copyArguments(server: server, remotePaths: ["/h/p/img/a.png", "/h/p/b.png", "/h/p/img/c.png"], mirror: mirror)
    #expect(argv == [
      ["-S", "build-host", "cp", ":/h/p/img/a.png", ":/h/p/img/c.png", mirror.localPath(forRemote: "/h/p/img").path + "/"],
      ["-S", "build-host", "cp", ":/h/p/b.png", mirror.localPath(forRemote: "/h/p").path + "/"],
    ])
    #expect(RemoteMirror.singleCopyArguments(server: server, remotePath: "/h/p/b.png", mirror: mirror)
      == ["-S", "build-host", "cp", ":/h/p/b.png", mirror.localPath(forRemote: "/h/p").path + "/"])
  }
}
```

- [ ] **Step 2: Run to verify it fails**

Run: `swift test --filter RemoteMirrorTests`
Expected: build failure, `cannot find 'RemoteMirror' in scope`.

- [ ] **Step 3: Implement `RemoteMirror.swift`**

Regex scanning is enough here (the spec leaves the parser hook to the builder); `TermDownCore` cannot depend on
`TermDownDocument`.

- [ ] **Step 4: Run to verify it passes**

Run: `swift test --filter RemoteMirrorTests`
Expected: 3 tests pass.

- [ ] **Step 5: Commit**

```bash
git add Sources/TermDownCore/RemoteMirror.swift Tests/TermDownCoreTests/RemoteMirrorTests.swift
git commit -m "Map remote files into a local mirror and list their images"
```

---

### Task 9: Decide "this Mac shows the pane" by identity

**Tier:** standard

**Files:**
- Modify: `Sources/TermDownCore/RexPaneDisplay.swift`
- Test: `Tests/TermDownCoreTests/RexPaneDisplayTests.swift` (XCTest, extend the existing `FakeRex`)

**Interfaces:**
- Consumes: Task 1's U3 and U6 answers (spec, "Verified on a real host"); fixtures `client-ls-remote.json`,
  `whoami-remote.json`, `block-ls-remote.json` (rows with no `owner`, as revision 23 gives them).
- Produces:
  - `struct PrincipalIdentity: Equatable { init?(_ principal: [String: Any]) }` built from `transport`, `node`,
    `login_name` and `user_id`. It is nil unless the transport is not `unix` and all three of `node`, `login_name` and
    `user_id` are present. `func sameMachine(as other: PrincipalIdentity) -> Bool` is true when `transport`, `node`,
    `login_name` and `user_id` are all equal. `remote_addr` is ignored (its port differs per connection), and so is
    `uid` (network principals have none).
  - `RexPaneDisplayProbe.detect()` keeps today's calls and order. It asks `["whoami", "--json"]` only after `client ls`
    shows an app whose transport is not `unix`, with the time left before the claim deadline as its timeout. With only
    `unix` apps nothing changes: no whoami call, today's transport rule. When whoami fails or times out, today's
    transport rule decides, as now.
  - With a whoami principal: an owner app (or the owner of another pane in the window, as today) whose principal is the
    same machine as us is `.local`; an owner app from another machine is `.elsewhere`. With no `owner` field (revision
    23), `.local`, as today.
  - A principal that gives no identity (for example one from an `ssh://` host, which Task 1 could not test, U3: B)
    counts as this Mac, so the pane takes this Mac's theme. Say so in a comment at that branch: "ssh hosts are
    untested; fall back to this Mac's theme".
  - `static func remoteAppAttached` and `shownByLocalApp` take a `me: PrincipalIdentity?` parameter.

- [ ] **Step 1: Write the failing tests**

Extend `FakeRex` with `var whoami: [String: Any]?` answered for `["whoami", "--json"]` at once (also in `SlowRex` and
`GatedRex`, so their timing stays as it is). Change the existing helper `client(_:kind:transport:)` to take
`principal: [String: Any]`. Add `json(_ name: String) throws -> [String: Any]`, which loads
`Fixtures/<name>` from `Bundle.module` with `JSONSerialization`.

```swift
func testThisMacsAppOverTailscaleShowsARemotePane() throws {
  let rex = FakeRex()
  rex.whoami = try json("remote/whoami-remote.json")
  rex.clients = try json("remote/client-ls-remote.json")
  rex.blockAnswers = [blocks([("block:sample-1", "window:sample-1", "client:sample-app")])]
  XCTAssertEqual(probe(rex).display(), .local)
}

func testAnotherMachinesAppIsElsewhere() { /* whoami as above; owner app principal node "other-sample", user_id "userid:2" → .elsewhere */ }
func testSameNodeButOtherUserIsElsewhere() { /* owner app has node "sample-mac" and another login_name and user_id → .elsewhere */ }
func testNoOwnerFieldOnRevision23IsLocal() throws { /* block-ls-remote.json + client-ls-remote.json + whoami-remote.json → .local */ }
func testUnixOnlyAppsAskNoWhoami() { /* clients all unix → .local, calls contain no "whoami" */ }
func testWhoamiFailureKeepsTheTransportRule() { /* tailscale owner app, whoami exits 1 → .elsewhere, as today */ }
func testPrincipalWithoutIdentityFallsBackToThisMac() { /* owner principal {"kind":"ssh","transport":"ssh"} → PrincipalIdentity nil, .local */ }
```

The existing tests and their assertions stay as they are; they must pass unchanged.

- [ ] **Step 2: Run to verify it fails**

Run: `swift test --filter RexPaneDisplayTests`
Expected: `testThisMacsAppOverTailscaleShowsARemotePane` fails with `.elsewhere`.

- [ ] **Step 3: Implement the identity rule in `RexPaneDisplay.swift`**

Update the type's doc comment: it is about which machine's app shows the pane, not which transport.

- [ ] **Step 4: Run to verify it passes**

Run: `swift test --filter RexPaneDisplayTests`
Expected: all pass, old and new.

- [ ] **Step 5: Commit**

```bash
git add Sources/TermDownCore/RexPaneDisplay.swift Tests/TermDownCoreTests/RexPaneDisplayTests.swift
git commit -m "Tell whether this Mac shows a pane by identity, not transport"
```

---

### Task 10: Viewer arguments for a remote origin

**Tier:** cheap

**Files:**
- Modify: `Sources/TermDownCore/RexTarget.swift` (`ViewArguments`, new `RemoteOrigin`)
- Test: `Tests/TermDownCoreTests/RexTargetTests.swift`

**Interfaces:**
- Consumes: nothing new.
- Produces:
  - `public struct RemoteOrigin: Equatable, Sendable { public var host: String; public var path: String; public init(host: String, path: String) }`
  - `public static func reviewNotice(host: String) -> String` on `RemoteOrigin`:
    `Review isn't available for files on <host> yet`. This is the only place the text is written; Task 12 and Task 21
    call it.
  - `ViewArguments` gains `public var remote: RemoteOrigin?` (options `--remote-host` and `--remote-path`, both or
    neither, else the parse fails) and `public var notice: String?` (`--notice`). Existing options are unchanged.

- [ ] **Step 1: Write the failing test**

```swift
func testViewArgumentsReadRemoteOriginAndNotice() {
  let view = ViewArguments(["--remote-host", "build-host", "--remote-path", "/h/a b.md", "--notice", "hi", "/m/a.md"])
  XCTAssertEqual(view?.remote, RemoteOrigin(host: "build-host", path: "/h/a b.md"))
  XCTAssertEqual(view?.notice, "hi")
  XCTAssertEqual(view?.file, "/m/a.md")
  XCTAssertNil(ViewArguments(["--remote-host", "build-host", "/m/a.md"]), "host without path")
  XCTAssertNil(ViewArguments(["/m/a.md"])?.remote)
  XCTAssertEqual(RemoteOrigin.reviewNotice(host: "build-host"), "Review isn't available for files on build-host yet")
}
```

- [ ] **Step 2: Run to verify it fails**

Run: `swift test --filter RexTargetTests`
Expected: build failure, `cannot find 'RemoteOrigin' in scope`.

- [ ] **Step 3: Implement `RemoteOrigin` and the two options**

- [ ] **Step 4: Run to verify it passes**

Run: `swift test --filter RexTargetTests`
Expected: all pass.

- [ ] **Step 5: Commit**

```bash
git add Sources/TermDownCore/RexTarget.swift Tests/TermDownCoreTests/RexTargetTests.swift
git commit -m "Read a preview's remote origin from its arguments"
```

---

### Task 11: Notices and remote fields on the viewer socket

**Tier:** standard

**Files:**
- Modify: `Sources/TermDownCore/ViewerSocket.swift` (`ViewerState`, `ViewerMessage`, `parseViewerMessage`,
  `ViewerSocketClient.sendNotice`)
- Modify: `Sources/TermDownCore/ViewerSocketServer.swift` (`ViewerStatus` remote fields, `onNotice`)
- Modify: `Sources/TermDownHost/ViewerControl.swift` (route `notice`; `listen` passes `onNotice`)
- Modify: `Sources/TermDownHost/ViewerHost.swift` (`showNotice`)
- Test: `Tests/TermDownCoreTests/ViewerSocketTests.swift`

**Interfaces:**
- Consumes: nothing new.
- Produces:
  - `ViewerState` gains `public var remoteHost: String?` and `public var remotePath: String?` (keys `remote_host`,
    `remote_path`; left out of the JSON when nil; old JSON still decodes), and
    `ViewerState.init(file:openedAt:opener:agents:agentPIDs:remoteHost:remotePath:)` with both new parameters
    defaulting to nil.
  - `ViewerStatus.init(file:opener:openedAt:remoteHost:remotePath:)`, new parameters defaulting to nil.
  - `ViewerMessage.notice(String)`: the line `notice <text>`; text 1 to 500 characters, no newline.
  - `ViewerMessage.clearNotice`: the line `notice-clear`.
  - `ViewerSocketServer.init(…, onNotice: @escaping (String?) -> Void = { _ in })`.
  - `ViewerSocketClient.sendNotice(_ text: String, to socket: URL) -> Bool` and
    `ViewerSocketClient.clearNotice(to socket: URL) -> Bool`.
  - `ViewerSocketServer`'s `onNotice` receives `String?` (nil for `notice-clear`).
  - `ViewerControlEvent.notice(String?)`, delivered with `host?.showNotice(_:)` or `host?.clearNotice()`.
  - `ViewerHost.showNotice(_ text: String)`: `showStatus(text, kind: .info)` (Task 13 makes it wait for the first
    frame); `ViewerHost.clearNotice()`: clears the bar's message if it is still the last notice shown.

- [ ] **Step 1: Write the failing tests**

```swift
func testNoticeMessageParses() {
  XCTAssertEqual(parseViewerMessage("notice Review isn't available for files on build-host yet", fileExists: { _ in false }),
    .notice("Review isn't available for files on build-host yet"))
  XCTAssertNil(parseViewerMessage("notice ", fileExists: { _ in false }))
  XCTAssertEqual(parseViewerMessage("notice-clear", fileExists: { _ in false }), .clearNotice)
}

func testStateCarriesRemoteOriginAndOldJSONDecodes() throws {
  let status = ViewerStatus(file: URL(fileURLWithPath: "/m/root/h/a.md"), opener: "block:sample-1", remoteHost: "build-host", remotePath: "/h/a.md")
  let back = try JSONDecoder().decode(ViewerState.self, from: JSONEncoder().encode(status.state))
  XCTAssertEqual(back.remoteHost, "build-host"); XCTAssertEqual(back.remotePath, "/h/a.md")
  let old = try JSONDecoder().decode(ViewerState.self, from: Data(#"{"file":"/a.md","opened_at":1}"#.utf8))
  XCTAssertNil(old.remoteHost)
}

func testNoticeReachesTheServerCallback() throws {
  // A ViewerSocketServer on a temp socket with onNotice appending to a locked array;
  // ViewerSocketClient.sendNotice("hi", to:) then clearNotice(to:) both return true and the array becomes
  // ["hi", nil]: check it in a loop that polls every 50 ms for up to 5 s, never after a fixed sleep.
}
```

- [ ] **Step 2: Run to verify it fails**

Run: `swift test --filter ViewerSocketTests`
Expected: build failure on `.notice`.

- [ ] **Step 3: Implement the changes in the four source files**

- [ ] **Step 4: Run to verify it passes**

Run: `swift test --filter ViewerSocketTests` then `swift build`
Expected: pass; build succeeds.

- [ ] **Step 5: Commit**

```bash
git add Sources/TermDownCore/ViewerSocket.swift Sources/TermDownCore/ViewerSocketServer.swift Sources/TermDownHost/ViewerControl.swift Sources/TermDownHost/ViewerHost.swift Tests/TermDownCoreTests/ViewerSocketTests.swift
git commit -m "Carry a preview's remote origin and notices on its socket"
```

---

### Task 12: Remote mode in the viewer's interaction model

**Tier:** standard

**Files:**
- Modify: `Sources/TermDownInteraction/ViewerInteraction.swift` (`remote`, `status`)
- Modify: `Sources/TermDownInteraction/ViewerInteraction+Keys.swift` (gated keys)
- Modify: `Sources/TermDownInteraction/ViewerInteraction+Pointer.swift` (`copyFilePath`, `follow`)
- Test: `Tests/TermDownInteractionTests/RemoteModeTests.swift` (XCTest, uses `Harness` from `Support.swift`)

**Interfaces:**
- Consumes: `RemoteOrigin` (Task 10, `TermDownCore`).
- Produces: `public var remote: RemoteOrigin?` on `ViewerInteraction`, plus these exact messages as
  `public static func`s on `ViewerInteraction`:
  - `remoteEditMessage(host)` → `Editing files on \(host) isn't available yet` (keys `e`, `E`, `,`, `i`)
  - `remoteReviewMessage(host)` → `RemoteOrigin.reviewNotice(host:)` from Task 10 (`m`, `M`, `s`, digits); do not
    write the text again
  - `remoteAgentMessage(host)` → `Agents can't pair with a preview of a file on \(host) yet` (`a`, Cmd-L, `A`)
  - `remoteChangesMessage(host)` → `Changes since the last pass need review, which isn't available for files on \(host) yet` (`D`)
  - `remoteLinkMessage(host)` → `That file is on \(host): open it with Cmd-Shift-R in a pane that names it`
  (static functions taking `String`, returning `String`).
- With `remote` set: those keys return only `show(message, kind: .info, at:)`; `status.folder` is
  `"\(host):" + abbreviatedFolder(dirname(remote.path), home: "")` and `fileName` the remote file name; `copyFilePath`
  copies the absolute `remote.path` (the viewer does not know the remote pane's working directory, so it never makes
  it relative) and shows `Copied build-host:/h/a.md`; a link that would load another Markdown file shows the link
  message instead (anchors and external URLs behave as before).

- [ ] **Step 1: Write the failing tests**

```swift
final class RemoteModeTests: XCTestCase {
  func remote() -> Harness {
    var h = Harness("Text [other](other.md) and [web](https://example.net).\n", path: "/m/root/h/p/plan.md", files: ["/m/root/h/p/other.md": "x"])
    h.model.remote = RemoteOrigin(host: "build-host", path: "/h/p/plan.md")
    return h
  }

  func testOutOfScopeKeysExplainThemselves() {
    for (key, message) in [("e", ViewerInteraction.remoteEditMessage("build-host")), ("i", ViewerInteraction.remoteEditMessage("build-host")),
                           ("m", ViewerInteraction.remoteReviewMessage("build-host")), ("A", ViewerInteraction.remoteAgentMessage("build-host")),
                           ("D", ViewerInteraction.remoteChangesMessage("build-host"))] {
      var h = remote()
      let effects = h.key(.char(Character(key)))
      XCTAssertFalse(effects.contains { if case .edit = $0 { true } else if case .openAgentPicker = $0 { true } else { false } })
      XCTAssertFalse(h.model.review.isOn)
      XCTAssertEqual(h.model.status.message?.text, message)
    }
  }

  func testStatusShowsRemoteHostAndName() {
    let h = remote()
    XCTAssertEqual(h.model.status.fileName, "plan.md")
    XCTAssertEqual(h.model.status.folder?.hasPrefix("build-host:"), true)
  }

  func testCopyPathCopiesTheRemotePath() {
    var h = remote(); h.key(.char("p"))
    XCTAssertEqual(h.clipboard.last, "/h/p/plan.md")
  }

  func testLinkToAnotherMarkdownFileExplainsInsteadOfOpening() { /* follow "other.md" → no load, link message; follow https link → system.opened has it */ }

  func testLocalPreviewUnchanged() { /* remote nil: "e" yields .edit */ }
}
```

Use the harness's own key and link helpers (`h.key`, and whatever `Support.swift` offers for clicking a link; if none,
call `h.run(h.model.follow("other.md", at: h.now))` through `@testable`).

- [ ] **Step 2: Run to verify it fails**

Run: `swift test --filter RemoteModeTests`
Expected: build failure, `value of type 'ViewerInteraction' has no member 'remote'`.

- [ ] **Step 3: Implement remote mode in the three files**

- [ ] **Step 4: Run to verify it passes**

Run: `swift test --filter RemoteModeTests` then `swift test --filter TermDownInteractionTests`
Expected: all pass.

- [ ] **Step 5: Commit**

```bash
git add Sources/TermDownInteraction Tests/TermDownInteractionTests/RemoteModeTests.swift
git commit -m "Gate editing, review and agents in a remote preview"
```

---

### Task 13: Start the viewer in remote mode

**Tier:** standard

**Files:**
- Modify: `Sources/termdown/ViewCommand.swift`
- Modify: `Sources/TermDownHost/ViewerHost.swift` (`remote` setter that sets `interaction.remote`; `showNotice`)
- Test: `Tests/TermDownHostTests/RemoteViewerHostTests.swift` (XCTest)

**Interfaces:**
- Consumes: `ViewArguments.remote`, `.notice`, `RemoteOrigin` (Task 10); `ViewerStatus(…remoteHost:remotePath:)`,
  `ViewerControlEvent.notice`, `ViewerHost.showNotice` (Task 11); `ViewerInteraction.remote` (Task 12).
- Produces: `public var remote: RemoteOrigin?` on `ViewerHost` (forwards to its interaction); `public func showNotice(_ text: String)` (shows after the first frame if called before it).
  In `ViewCommand.run` when `arguments.remote != nil`: `ViewerStatus` gets the remote host and path; `IDEBridge` is not
  created or started (`host.ide` stays nil); no `EditorCoordinator` (`host.attachEditor` not called,
  `ide.setPaneLocator` not called); `host.remote` is set before `host.start`; `arguments.notice` is passed to
  `host.showNotice` after `host.start`; everything else (theme, pane display probe, nudge, control socket keyed on
  `REX_BLOCK`, restart) is unchanged. The viewer log gets `remote: previewing build-host:/h/p/plan.md`.

- [ ] **Step 1: Write the failing test**

Look at an existing test in `Tests/TermDownHostTests/` that builds a `ViewerHost` (through `HostFixture`) and copy its
setup. A host draws, and so shows a notice, only after layout and an acknowledged frame, so the test calls
`acknowledgeFrames()` before it asserts.

```swift
func testRemoteOriginReachesTheInteractionAndNoticeShows() {
  let host = makeHost()   // as the existing host tests do
  host.remote = RemoteOrigin(host: "build-host", path: "/h/p/plan.md")
  host.start(file: fixtureMarkdownURL, windowSize: size)
  host.showNotice(RemoteOrigin.reviewNotice(host: "build-host"))  // before the first frame: held back
  fixture.acknowledgeFrames()  // drive layout and the first frame, as HostFixture.acknowledgeFrames does in the host tests
  XCTAssertEqual(host.statusForTesting.message?.text, "Review isn't available for files on build-host yet")
  XCTAssertEqual(host.statusForTesting.folder?.hasPrefix("build-host:"), true)
}
```

If the host has no accessor for the status bar content, add `var statusForTesting: StatusBarContent { interaction.status }`
as `internal`.

- [ ] **Step 2: Run to verify it fails**

Run: `swift test --filter RemoteViewerHostTests`
Expected: build failure, `value of type 'ViewerHost' has no member 'remote'`.

- [ ] **Step 3: Implement `ViewerHost.remote`, `showNotice`, and the `ViewCommand` branch**

- [ ] **Step 4: Run to verify it passes**

Run: `swift test --filter RemoteViewerHostTests` then `swift build`
Expected: pass; build succeeds.

- [ ] **Step 5: Manual check**

Run `swift run termdown view --remote-host build-host --remote-path /h/p/plan.md --notice hi docs/sample.md` in a
local Rex pane. Expected: the bar shows `build-host:` before the folder, `hi` shows, `e` shows the editing message, `q`
quits.

- [ ] **Step 6: Commit**

```bash
git add Sources/termdown/ViewCommand.swift Sources/TermDownHost/ViewerHost.swift Tests/TermDownHostTests/RemoteViewerHostTests.swift
git commit -m "Run the viewer in remote mode"
```

---

### Task 14: `termdown open` arguments for remote files

**Tier:** cheap

**Files:**
- Modify: `Sources/TermDownCore/RexTarget.swift` (`OpenArguments`, `openUsage`, new `RemoteTargetOptions`)
- Test: `Tests/TermDownCoreTests/OpenPlanTests.swift`

**Interfaces:**
- Consumes: nothing new.
- Produces:
  - `OpenArguments` gains `public var server: String?`, `public var block: String?`, `public var session: String?`
    (initializer parameters default to nil, so existing calls compile).
  - `public struct RemoteTargetOptions: Equatable, Sendable { public var server, block, session: String? }` with
    `public mutating func take(_ flag: String, _ value: String) -> Bool` (stores `--server`, `--block` or `--session`
    and returns true; false for any other flag) and
    `public func validate(file: inout String, knownHosts: [String], localFileExists: (String) -> Bool) -> OpenArgumentsError?`
    (the `HOST:PATH` and missing-pane rules below). `OpenArguments.parse` uses it; Task 21's `ReviewArguments.parse`
    uses the same type, so the rules and the error texts are written once.
  - `OpenArguments.parse(_:knownHosts:localFileExists:)` with
    `knownHosts: [String] = []`, `localFileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }`.
    `HOST:PATH` becomes `server: HOST, file: PATH` only when `localFileExists(argument)` is false and `HOST` is in
    `knownHosts`. `--block`/`--session` without `--server` (or `HOST:`) → error. `--server` without `--block` and
    `--session` → error `termdown: with --server, name the pane to open beside: --block or --session`. Both `--block`
    and `--session` is allowed (`--block` wins for placement).
  - `openUsage` becomes:
    `usage: termdown open [--new | --replace] [--server HOST (--block BLOCK | --session SESSION)] <file>`.

- [ ] **Step 1: Write the failing tests**

```swift
func testRemoteTargetOptionsTakeOnlyTheirFlags() {
  var options = RemoteTargetOptions()
  XCTAssertTrue(options.take("--server", "build-host")); XCTAssertFalse(options.take("--new", ""))
  var file = "/h/a.md"
  XCTAssertEqual(options.validate(file: &file, knownHosts: [], localFileExists: { _ in false })?.description.hasPrefix(
    "termdown: with --server, name the pane to open beside: --block or --session"), true)
}

func testOpenArgumentsParseRemoteTargets() throws {
  XCTAssertEqual(try OpenArguments.parse(["--server", "build-host", "--block", "block:sample-1", "/h/a b.md"]).get(),
    OpenArguments(file: "/h/a b.md", choice: .configured, server: "build-host", block: "block:sample-1"))
  XCTAssertEqual(try OpenArguments.parse(["--session", "session:sample-1", "build-host:/h/a.md"], knownHosts: ["build-host"], localFileExists: { _ in false }).get(),
    OpenArguments(file: "/h/a.md", choice: .configured, server: "build-host", session: "session:sample-1"))
  XCTAssertEqual(try OpenArguments.parse(["build-host:/h/a.md"], knownHosts: ["build-host"], localFileExists: { _ in true }).get(),
    OpenArguments(file: "build-host:/h/a.md"))
  XCTAssertEqual(try OpenArguments.parse(["lab:/h/a.md"], knownHosts: ["build-host"], localFileExists: { _ in false }).get(),
    OpenArguments(file: "lab:/h/a.md"))
  guard case .failure(let error) = OpenArguments.parse(["--server", "build-host", "/h/a.md"]) else { return XCTFail() }
  XCTAssertTrue(error.description.hasPrefix("termdown: with --server, name the pane to open beside: --block or --session"))
  guard case .failure = OpenArguments.parse(["--block", "block:sample-1", "a.md"]) else { return XCTFail() }
}
```

- [ ] **Step 2: Run to verify it fails**

Run: `swift test --filter OpenPlanTests`
Expected: build failure on the new initializer parameters.

- [ ] **Step 3: Implement the parsing**

- [ ] **Step 4: Run to verify it passes**

Run: `swift test --filter OpenPlanTests`
Expected: all pass, including the existing `testOpenArgumentsParseFlags`.

- [ ] **Step 5: Commit**

```bash
git add Sources/TermDownCore/RexTarget.swift Tests/TermDownCoreTests/OpenPlanTests.swift
git commit -m "Parse remote targets for termdown open"
```

---

### Task 15: The loopback listener that checks each connection

**Tier:** capable

**Files:**
- Create: `Sources/TermDownCore/RelayListener.swift`
- Test: `Tests/TermDownCoreTests/RelayListenerTests.swift` (XCTest)

**Interfaces:**
- Consumes: `RelayFrame`, `RelayFrameReader`, `RelayHello`, `RelayExpectation`, `RelayRefusal`, `RelayProtocol`
  constants (Task 2).
- Produces:
  - `public final class RelayListener: @unchecked Sendable`
  - `public init(host: String) throws` binds `127.0.0.1:0` (never `0.0.0.0`), `public var port: Int`
  - `public struct Accepted { public let socket: Int32; public let hello: RelayHello }`. Any frame after HELLO and
    before WELCOME is a protocol error (spec, Handshake step 4): that connection is closed, counted as `.late`, and the
    listener keeps waiting.
  - `public enum AcceptFailure: Error, Equatable { case deadline(refused: [RelayRefusal]); case tooMany(refused: [RelayRefusal]); case cancelled }`
  - `public func accept(expecting: RelayExpectation, deadline: TimeInterval, helloTimeout: TimeInterval = RelayProtocol.helloTimeout, maxConnections: Int = RelayProtocol.maxConnections, log: (String) -> Void = { _ in }) throws -> Accepted`
    Each connection is read on its own (concurrently): no HELLO within `helloTimeout` → closed and counted as `.late`;
    a malformed first frame → closed, counted as `.late`; a HELLO failing `check` → REFUSE frame with
    `{"code":"<refusal>","message":"…"}` sent, closed, counted. The first passing connection gets a WELCOME frame
    `{"protocol":1}`, the listening socket is closed, any other pending connection is closed, and it is returned. Logs
    `refused a connection (<code>)` per drop. Callers pass the deadline: `RelayProtocol.probeAcceptDeadline` (6 s)
    from Task 19, `RelayProtocol.previewAcceptDeadline` (7 s) from Task 20. The REFUSE `message` for `protocol` is the
    spec's pane text without its `termdown: ` prefix:
    `the helper on <host> speaks protocol <n>; this termdown speaks 1. Run termdown setup and try again.` (the listener
    takes `host: String` in its initializer for this; `public init(host: String) throws`). Other codes send
    `this Mac refused the connection`.
  - `public func cancel()` (makes a blocked `accept` throw `.cancelled`; used when the relay block vanishes).
  - `public private(set) var refusedProtocol: Int?` (the `protocol` of the last HELLO refused with `protocolVersion`;
    Task 20 puts it in its message).

- [ ] **Step 1: Write the failing tests**

```swift
final class RelayListenerTests: XCTestCase {
  let token = String(repeating: "ab", count: 32)
  var expectation: RelayExpectation { RelayExpectation(id: "p1", role: "relay", token: token) }

  func connect(_ port: Int) -> Int32 { /* socket + connect to 127.0.0.1:port */ }
  func sendHello(_ fd: Int32, token: String) { /* RelayFrame(.hello, JSON of a RelayHello with id p1 role relay) */ }

  func testBindsLoopbackOnly() throws {
    let listener = try RelayListener(host: "build-host")
    // getsockname → 127.0.0.1
  }

  func testWrongThenSilentThenRightConnectionStillSucceeds() throws {
    let listener = try RelayListener(host: "build-host")
    let wrong = connect(listener.port); sendHello(wrong, token: "00")
    let silent = connect(listener.port)
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { let right = self.connect(listener.port); self.sendHello(right, token: self.token) }
    let accepted = try listener.accept(expecting: expectation, deadline: 5, helloTimeout: 1)
    XCTAssertEqual(accepted.hello.token, token)
    XCTAssertEqual(readFrame(wrong)?.type, .refuse)
    XCTAssertEqual(readFrame(accepted.socket)?.type, .welcome)
    _ = silent
  }

  func testDeadlineReportsWhatWasRefused() throws {
    let listener = try RelayListener(host: "build-host")
    let wrong = connect(listener.port); sendHello(wrong, token: "00")
    XCTAssertThrowsError(try listener.accept(expecting: expectation, deadline: 0.5, helloTimeout: 0.2)) {
      XCTAssertEqual($0 as? RelayListener.AcceptFailure, .deadline(refused: [.token]))
    }
  }

  func testCapEndsTheAttempt() throws {
    // maxConnections 2; connect and send a wrong hello, then wait for that connection's REFUSE before the next connect;
    // three times → .tooMany(refused: [.token, .token])
  }
  func testFrameBeforeWelcomeDropsTheConnection() throws {
    // hello (right token) + input "x" in one write → that connection is closed with no WELCOME; a later right hello
    // on a new connection is accepted
  }
  func testCancelUnblocks() throws { /* cancel after 0.2 s → .cancelled */ }
}
```

- [ ] **Step 2: Run to verify it fails**

Run: `swift test --filter RelayListenerTests`
Expected: build failure, `cannot find 'RelayListener' in scope`.

- [ ] **Step 3: Implement `RelayListener.swift`**

Use `poll` on the listening socket and a cancel pipe; hand each accepted socket to a concurrent queue that reads with
its own deadline and reports through a lock-protected state; `SO_NOSIGPIPE` on every socket.

- [ ] **Step 4: Run to verify it passes**

Run: `swift test --filter RelayListenerTests`
Expected: 6 tests pass.

- [ ] **Step 5: Commit**

```bash
git add Sources/TermDownCore/RelayListener.swift Tests/TermDownCoreTests/RelayListenerTests.swift
git commit -m "Accept the helper's connection and drop wrong ones"
```

---

### Task 16: The byte pump between pty and connection

**Tier:** capable

**Files:**
- Create: `Sources/TermDownCore/RelayPump.swift`
- Test: `Tests/TermDownCoreTests/RelayPumpTests.swift` (XCTest)

**Interfaces:**
- Consumes: `RelayFrame`, `RelayFrameReader`, `RelayControl`, `RelayProtocol` (Task 2).
- Produces:
  - `public final class RelayPump: @unchecked Sendable`
  - `public init(socket: Int32, pty: Int32, now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime })`
  - `public var onControl: (@Sendable (RelayControl) -> Void)?` (every control message except `ping`, which the pump
    answers with `pong` itself)
  - `public enum End: Equatable, Sendable { case ptyClosed, connectionClosed, bye(reason: String), silence, protocolError(String), stopped }`
  - `public func run() -> End` (blocks; `poll` on the socket, the pty and a wake pipe; INPUT → written fully to the
    pty; pty bytes → OUTPUT frames via `RelayProtocol.dataFrames`; sends `ping` every `pingInterval`; ends with
    `.silence` when no frame arrived for `silenceLimit`)
  - `public func send(_ control: RelayControl)` (thread-safe, queued through the wake pipe)
  - `public func stop(bye reason: String, message: String?)` (sends `bye` and makes `run` return `.stopped`)
  - `public var pingInterval: TimeInterval = RelayProtocol.pingInterval`, `public var silenceLimit: TimeInterval = RelayProtocol.silenceLimit` (settable for tests)

- [ ] **Step 1: Write the failing tests**

Use `socketpair(AF_UNIX, SOCK_STREAM)` for the connection and `openpty` for the pty; the test plays the helper on the
other socket end and the viewer on the pty's slave.

```swift
func testInputReachesThePtyAndOutputReachesTheSocket() { /* write INPUT "k" frame → read "k" from slave; write "out" to slave → OUTPUT frame "out" */ }
func testSplitAndJoinedFramesArriveIntact() { /* one INPUT frame written in two halves, then two INPUT frames in one write → slave reads "a", "b", "c" in order */ }
func testResizeAndChangedGoToOnControl() { /* CONTROL resize and changed → onControl receives both in order */ }
func testPingIsAnswered() { /* CONTROL ping 7 → CONTROL pong 7 on the socket; onControl not called */ }
func testEndsWhenTheViewerExits() { /* close slave → run() == .ptyClosed */ }
func testEndsOnByeAndOnSilence() { /* bye "quit" → .bye(reason: "quit"); silenceLimit 0.3 with no frames → .silence */ }
func testStopSendsBye() { /* stop(bye: "error", message: "m") → CONTROL bye on socket; run() == .stopped */ }
```

- [ ] **Step 2: Run to verify it fails**

Run: `swift test --filter RelayPumpTests`
Expected: build failure, `cannot find 'RelayPump' in scope`.

- [ ] **Step 3: Implement `RelayPump.swift`**

- [ ] **Step 4: Run to verify it passes**

Run: `swift test --filter RelayPumpTests`
Expected: 7 tests pass.

- [ ] **Step 5: Commit**

```bash
git add Sources/TermDownCore/RelayPump.swift Tests/TermDownCoreTests/RelayPumpTests.swift
git commit -m "Pump terminal bytes between the viewer's pty and the relay"
```

---

### Task 17: Forwards and the host's `termdown` session

**Tier:** standard

**Files:**
- Create: `Sources/TermDownCore/RexForward.swift`
- Test: `Tests/TermDownCoreTests/RexForwardTests.swift` (XCTest)

**Interfaces:**
- Consumes: `RexServer` (Task 3); `RelayProtocol.forwardDeadline` (Task 2); fixtures `forward-share.stdout`,
  `forward-ls.json`, `block-ls-remote.json` (Task 1); answers U4, U5 and U7 (spec, "Verified on a real host").
- Produces:
  - `public final class RexForward: @unchecked Sendable` — `public static func start(rex: String, server: RexServer, session: String, localPort: Int, timeout: TimeInterval = RelayProtocol.forwardDeadline) throws -> RexForward`
    runs `rex` + `server.rexArguments(["forward", "share", "--port", "0", "-s", session, "127.0.0.1:\(localPort)"])` as a
    child, reads its first stdout line (`localhost:<port>`) within `timeout`; `public let remotePort: Int`;
    `public let pid: Int32`; `public var id: String?` (filled by `identify(runner:)`); `public func stop(runner:
    ProcessRunning)`: `SIGINT`, wait up to 2 s, then `SIGKILL`. An interrupted `forward share` exits 0 and removes its
    forward and tunnel block (U5: A), so `forward close <id>` runs only when the child had to be killed and the forward
    is still listed.
  - `public enum RexForwardError: Error, Equatable, CustomStringConvertible { case failed(host: String, message: String) }`
    → `termdown: could not open a tunnel to \(host): \(message)`
  - `public static func parsePort(_ line: String) -> Int?` (`localhost:41234` and `127.0.0.1:41234` → 41234) and
    `public static func forwardID(listJSON: Data, remotePort: Int) -> String?` (the `block_id` of the forward whose
    `listen` ends in `:<remotePort>`; a forward's id is its tunnel block, which `forward close` takes). Both are public: Task 24's doctor uses `forwardID`.
  - `public struct HelperSession: @unchecked Sendable` (it stores a `ProcessRunning`, which is not `Sendable`; the
    production runner is safe to share) — the `termdown` session on a host, where `check` and `probe` run in detached
    blocks with no window (U4: A):
    - `public init(rex: String, server: RexServer, runner: ProcessRunning)`
    - `public func ensure() throws -> String`: the id of the session labelled `termdown`, found with `["ls", "--json"]`,
      or created with `["api", "call", "session.create", "{\"label\":\"termdown\"}"]` (all through
      `server.rexArguments`). The session does not end by itself (U4), so termdown always kills it (below). The host's
      app may list it in its sidebar while it exists.
    - `public func runHelper(_ command: [String], session: String, keepOpen: Bool) throws -> String`: `["api", "call",
      "session.new_block", <json>]` with `session_id`, `flavor` `com.superlogical.terminal.shell`, `label`
      `termdown-helper`, `options.command` = `command`, and with `keepOpen` also `options.exit` =
      `{"on_completion": false}`. Returns the new block id.
    - `public func result(block: String, session: String) throws -> (status: Int32, output: String)` for a block made
      with `keepOpen` (U7): `["wait", block, "-s", session, "--json"]` gives `{"exit_code":N,…}` (`rex` itself exits N,
      so read the JSON, not the exit status); `["capture", "-b", block, "--trim", "--unwrap"]` gives the output; then
      `["block", "close", block, "-s", session]`, run even when the first two fail.
    - `public func releaseIfIdle(_ session: String, ignoring block: String?)`: reads
      `["block", "ls", "-s", session, "--json", "--short=false"]` and `["forward", "ls", "-s", session, "--json"]`, and
      runs `["kill", session]` when no block labelled `termdown-helper` other than `block` and no forward is left. The
      caller passes its own block, which may still be exiting.

- [ ] **Step 1: Write the failing tests**

```swift
func testParsesThePortShareReports() throws {
  XCTAssertEqual(RexForward.parsePort("localhost:41234"), 41234)
  let line = try String(contentsOf: fixture("forward-share.stdout")).components(separatedBy: "\n")[0]
  XCTAssertEqual(RexForward.parsePort(line), 35951)
  XCTAssertNil(RexForward.parsePort("Error: the server is too old"))
}
func testFindsTheForwardByItsListenPort() throws { /* forward-ls.json, port 35951 → "block:sample-2"; port 1 → nil */ }
func testHelperSessionCreatesOnceAndReuses() { /* fake: ls shows no termdown → session.create call; second ensure with ls showing it → no create */ }
func testRunHelperMakesADetachedKeepOpenBlock() { /* argv is api call session.new_block; its JSON has session_id, label termdown-helper, options.command, and options.exit.on_completion false only when keepOpen */ }
func testResultWaitsCapturesAndCloses() { /* fake answers wait → {"exit_code":3,"error":"exit status 3"} (status 3), capture → "termdown: this host has Python 3.6.9; …" → (3, that text); calls end with block close */ }
func testReleaseIgnoresTheCallersOwnBlock() { /* block ls with only the caller's termdown-helper block → kill; with another one → no kill; a forward listed → no kill */ }
func testStartReportsRexsError() throws { /* rex = a temp shell script that prints "Error: refused" to stderr and exits 1 → RexForwardError.failed(host: "build-host", message: "Error: refused") with description "termdown: could not open a tunnel to build-host: Error: refused" */ }
```

- [ ] **Step 2: Run to verify it fails**

Run: `swift test --filter RexForwardTests`
Expected: build failure, `cannot find 'RexForward' in scope`.

- [ ] **Step 3: Implement `RexForward.swift`**

- [ ] **Step 4: Run to verify it passes**

Run: `swift test --filter RexForwardTests`
Expected: 7 tests pass.

- [ ] **Step 5: Commit**

```bash
git add Sources/TermDownCore/RexForward.swift Tests/TermDownCoreTests/RexForwardTests.swift
git commit -m "Run forwards and helper blocks on a remote server"
```

---

### Task 18: Install and launch the helper on a host

**Tier:** standard

**Files:**
- Modify: `Sources/TermDownCore/RemoteHelper.swift` (Swift side only: install and launch)
- Test: `Tests/TermDownCoreTests/RemoteHelperInstallTests.swift` (XCTest)

**Interfaces:**
- Consumes: `RemoteHelper.script`, `.fileName`, `.hash` (Task 5); `RexServer`, `RexServerCache` (Task 3); fixture
  `list-dir.json` (Task 1).
- Produces:
  - `public static func launchCommand(mode: String, arguments: [String]) -> [String]` →
    `["sh", "-c", "command -v python3 >/dev/null 2>&1 || { echo 'termdown: python3 was not found on this host' >&2; exit 127; }; exec python3 \"$HOME/.cache/termdown/\(fileName)\" \"$@\"", "termdown-helper", mode] + arguments`
  - `public static func isInstalled(listDirJSON: Data) -> Bool` (an entry named `fileName`)
  - `public static func stage(token: String?, id: String, includeHelper: Bool) throws -> URL` (a fresh temp directory,
    0700, holding `termdown-helper-<hash>.py` 0644 when asked and `run/<id>.token` 0600 inside a 0700 `run/` when a token
    is given)
  - `public static func uploadArguments(server: RexServer, staging: URL) -> [String]` →
    `server.rexArguments(["cp", "-r", staging.path + "/.", ":~/.cache/termdown/"])`
  - `public static func installIfNeeded(rex: String, server: RexServer, anchor: String, session: String, runner: ProcessRunning, token: String?, id: String) throws`
    (asks `["block", "call", "-s", session, "-b", anchor, "list_dir", "{\"path\":\"~/.cache/termdown\",\"prefix\":\"termdown-helper-\",\"files\":true}"]`
    through `server.rexArguments`; `list_dir` expands `~`, and `rex cp` expands `:~/…`, as Task 1 verified. Then it
    stages and uploads whenever there is something to send: the helper when it is missing, and the token whenever one
    is given, so a token reaches the host even when the helper is already there. With the helper installed and no
    token it copies nothing. It removes the staging directory on every path.)
  - `public enum RemoteHelperError: Error, Equatable, CustomStringConvertible` with
    `pythonMissing(host)` → `termdown: python3 was not found on \(host). Previews of its panes need Python 3.8 or later on the login shell's PATH.`,
    `pythonTooOld(host, version)` → `termdown: \(host) has Python \(version); previews of its panes need 3.8 or later`,
    `uploadFailed(host, message)` → `termdown: could not copy the helper to \(host): \(message)`,
    `noFileCopy(host)` → `termdown: \(host)'s Rex server does not allow copying files (it was started with --no-fs), so termdown cannot preview files there`
    (chosen when the `cp` error mentions `fs` block absence; Task 1 fixtures or a manual run give the exact wording to match).
  - `public static func interpretCheck(status: Int32, output: String, host: String) -> Result<String, RemoteHelperError>`
    (127 → missing; 3 → too old with the version parsed from the message; any other status whose output contains
    `SyntaxError` → `pythonTooOld(host, "unknown")`, since an interpreter too old to compile the file never reaches the
    version check; 0 → the version after `python `). `status` and `output` are what `HelperSession.result` (Task 17)
    reads from the keep-open `check` block; Task 19 runs it.

- [ ] **Step 1: Write the failing tests**

```swift
func testLaunchGoesThroughTheLoginShellWithNoSecret() {
  let argv = RemoteHelper.launchCommand(mode: "relay", arguments: ["--id", "p1", "--port", "41234", "--file", "/h/a b.md"])
  XCTAssertEqual(argv.first, "sh"); XCTAssertEqual(argv[3], "termdown-helper"); XCTAssertEqual(argv[4], "relay")
  XCTAssertEqual(argv.last, "/h/a b.md")
  XCTAssertFalse(argv.joined().contains("token"))
}
func testStagingSetsModes() throws { /* token file 0600, run/ 0700, helper 0644, token content exact */ }
func testInstalledCheckReadsListDir() throws { /* list-dir.json fixture with the entry renamed to fileName → true; original → false */ }
func testCheckResults() {
  XCTAssertEqual(RemoteHelper.interpretCheck(status: 0, output: "python 3.12.3\n", host: "build-host"), .success("3.12.3"))
  XCTAssertEqual(RemoteHelper.interpretCheck(status: 127, output: "", host: "build-host"), .failure(.pythonMissing("build-host")))
  XCTAssertEqual(RemoteHelper.interpretCheck(status: 3, output: "termdown: this host has Python 3.6.9; termdown needs Python 3.8 or later", host: "build-host"),
    .failure(.pythonTooOld("build-host", "3.6.9")))
  XCTAssertEqual(RemoteHelper.interpretCheck(status: 1, output: "  File \"…\", line 40\nSyntaxError: invalid syntax", host: "build-host"),
    .failure(.pythonTooOld("build-host", "unknown")))
  XCTAssertEqual(RemoteHelperError.pythonTooOld("build-host", "3.6.9").description, "termdown: build-host has Python 3.6.9; previews of its panes need 3.8 or later")
}
func testUploadsWhatIsMissingAndAlwaysTheToken() {
  // fake runner, list_dir answering list-dir.json with or without an entry named fileName:
  // installed + token → one cp call, whose staging held only run/<id>.token
  // installed + no token → no cp call
  // missing + token → one cp call with the helper and the token
  // (capture the staging directory's contents in the fake's cp handler, before installIfNeeded removes it)
}
```

- [ ] **Step 2: Run to verify it fails**

Run: `swift test --filter RemoteHelperInstallTests`
Expected: build failure on `launchCommand`.

- [ ] **Step 3: Implement the Swift side in `RemoteHelper.swift`**

- [ ] **Step 4: Run to verify it passes**

Run: `swift test --filter RemoteHelperInstallTests`
Expected: 5 tests pass.

The list_dir fixture's real shape (Task 1) is `{"path","home","status","entries":[{"name","file":true}],"truncated"}`;
entries carry no size.

- [ ] **Step 5: Commit**

```bash
git add Sources/TermDownCore/RemoteHelper.swift Tests/TermDownCoreTests/RemoteHelperInstallTests.swift
git commit -m "Install and launch the helper on a remote host"
```

---

### Task 19: Find the files in a remote pane (`pane-files`)

**Tier:** capable

**Files:**
- Create: `Sources/TermDownCore/RemoteProbe.swift`
- Modify: `Sources/termdown/PaneFilesCommand.swift`
- Test: `Tests/TermDownCoreTests/RemoteProbeTests.swift` (XCTest)

**Interfaces:**
- Consumes: `RexServerLocator.locate(block:session:)` and `RexServerLocatorError` (Task 4);
  `RexServer.rexArguments` (Task 3); `RemotePaneFacts.request/rank` (Task 7); `RelayListener` (Task 15);
  `RexForward.start`, `HelperSession.ensure/runHelper/result/releaseIfIdle` (Task 17); `RemoteHelper.installIfNeeded`,
  `launchCommand`, `interpretCheck`, `RemoteHelperError` (Task 18); `RelayControl.probe/probeResult`, `RelayFrame`,
  `RelayExpectation`, `RelayProtocol.probeAcceptDeadline` (Task 2).
- Produces:
  - `public protocol RemoteProbeHost` — the side-effecting steps, so the flow is testable:
    `func startForward(localPort: Int) throws -> Int` (the remote port; the production host keeps the `RexForward`),
    `func installHelper(token: String?, id: String) throws`,
    `func checkHelper() throws -> String` (python version),
    `func runHelper(mode: String, arguments: [String]) throws -> String` (block id), and `func release()`.
  - The production host, `public final class RexRemoteProbeHost: RemoteProbeHost, @unchecked Sendable`, with
    `public init(rex: String, server: RexServer, anchor: String, session: String, runner: ProcessRunning, cache: URL, cacheLock: URL)`
    (`session` is the anchor's session; `cache` and `cacheLock` are `SupportPaths.serverCache`/`.serverCacheLock`).
    All its helper blocks run in
    the host's `termdown` session (`HelperSession.ensure`), detached, with no window:
    - `startForward`: `RexForward.start` with `-s <termdown session>`.
    - `installHelper`: `RemoteHelper.installIfNeeded` (list_dir on the anchor pane).
    - `checkHelper`: when `RexServerCache.helper(instance:)` already has this `RemoteHelper.hash`, return its python
      version with no block. Otherwise `runHelper(launchCommand(mode: "check", arguments: []), keepOpen: true)`, then
      `HelperSession.result` (wait, capture, close), then `interpretCheck`; on success
      `recordHelper(instance:hash:python:)` and save the cache under its lock.
    - `runHelper`: `HelperSession.runHelper(launchCommand(mode:arguments:), session:, keepOpen: false)`; it remembers
      the block id.
    - `release`: stop the forward, then `releaseIfIdle(<termdown session>, ignoring: <its probe block>)`, so the
      session goes once no other probe or preview uses it.
    Task 22 also uses this host's `installHelper` and `checkHelper` for `open --server`.
  - `public struct RemoteProbe { public init(host: RemoteProbeHost, listener: @escaping () throws -> RelayListener, token: @escaping () -> String = RemoteProbe.newToken, id: @escaping () -> String = { UUID().uuidString.lowercased() }); public var acceptDeadline: TimeInterval = RelayProtocol.probeAcceptDeadline; public func run(_ request: RemoteProbeRequest) throws -> RemoteProbeResult }`
    (listener → forward → install with token → check → `runHelper("probe", ["--id", id, "--port", port])` →
    `accept(expecting: role "probe", deadline: acceptDeadline)` → send `probe` → read until `probe-result` →
    `release()`, which also runs on every error path). The production caller passes
    `listener: { try RelayListener(host: server.label) }`. The 6 s accept deadline keeps the whole `pane-files` inside
    the 12 s the Lua action gives it.
  - `public static func newToken() -> String` (32 bytes from `SecRandomCopyBytes`, lowercase hex)
  - `PaneFilesCommand.run`: no new options (the action passes no server hint, Task 1 U1: B). Flow:
    `RexServerLocator.locate`; local → today's code
    unchanged; remote → the same three reads (`format` + `blob_read` tail, `process`, `pwd`) through
    `server.rexArguments(["block", "call", …])`, `home` from `process.home`, `RemotePaneFacts.request`,
    `RemoteProbe.run`, `RemotePaneFacts.rank`, output
    `{"server":{"label":…,"endpoint":…},"files":[…]}`. Errors print their `description` and exit 1.
  - Factor today's three reads into `static func readPane(call: ([String: Any]) -> …)` used by both paths, so the local
    path's argv stays byte-for-byte the same.

- [ ] **Step 1: Write the failing tests**

```swift
final class RemoteProbeTests: XCTestCase {
  /// Plays the helper: on runHelper it connects to the listener's port and answers like the real one.
  final class FakeHost: RemoteProbeHost { var calls: [String] = []; var python = "3.12.3"; var result = RemoteProbeResult(…) }

  func testProbeRunsInOrderAndReturnsTheHelpersAnswer() throws {
    let host = FakeHost()
    let result = try RemoteProbe(host: host, listener: { try RelayListener(host: "build-host") }, token: { String(repeating: "ab", count: 32) }, id: { "p1" }).run(sampleRequest)
    XCTAssertEqual(result, host.result)
    XCTAssertEqual(host.calls, ["startForward", "installHelper", "checkHelper", "runHelper probe", "release"])
  }
  func testPythonMissingStopsBeforeRunning() { /* checkHelper throws .pythonMissing → error propagated; calls end with "release" and contain no "runHelper" */ }
  func testReleaseRunsWhenTheHelperNeverConnects() { /* fake never connects; probe.acceptDeadline = 0.5 → throws; "release" called */ }
  func testDefaultDeadlineFitsTheActionBudget() { XCTAssertEqual(RemoteProbe(host: FakeHost(), listener: { try RelayListener(host: "build-host") }).acceptDeadline, 6) }
}
```

`RexRemoteProbeHost` needs no unit test of its own beyond what Task 17 and Task 18 cover; its `checkHelper` cache path
is checked in Task 22's run against the real host.

- [ ] **Step 2: Run to verify it fails**

Run: `swift test --filter RemoteProbeTests`
Expected: build failure, `cannot find 'RemoteProbe' in scope`.

- [ ] **Step 3: Implement `RemoteProbe.swift` (with `RexRemoteProbeHost` in the same file) and the `PaneFilesCommand`
  changes**

- [ ] **Step 4: Run to verify it passes**

Run: `swift test --filter RemoteProbeTests` then `swift build` then `swift test --filter PaneFilesTests`
Expected: all pass.

- [ ] **Step 5: Manual check against a local pane**

Run `swift run termdown pane-files --block "$REX_BLOCK"` in a local Rex pane after `ls docs/*.md`. Expected: the same
JSON shape as before this task, with no `server` key.

- [ ] **Step 6: Commit**

```bash
git add Sources/TermDownCore/RemoteProbe.swift Sources/termdown/PaneFilesCommand.swift Tests/TermDownCoreTests/RemoteProbeTests.swift
git commit -m "Find the Markdown files in a pane on a remote server"
```

---

### Task 20: The `remote-preview` process

**Tier:** capable

**Files:**
- Create: `Sources/TermDownCore/RemotePreviewRecord.swift`
- Create: `Sources/termdown/RemotePreviewCommand.swift`
- Modify: `Sources/termdown/main.swift` (route `remote-preview`)
- Test: `Tests/TermDownCoreTests/RemotePreviewRecordTests.swift` (swift-testing)

**Interfaces:**
- Consumes: everything from Tasks 2–18: `RelayListener(host:)` and `accept`, `RelayPump`, `RexForward`,
  `RemoteHelper`, `RemoteMirror` (`copyArguments`, `singleCopyArguments`, `maxImageBytes`), `RexServer`,
  `RemoteOrigin`, `ViewerSocketClient.sendNotice`, `SupportPaths.remoteRecordsDirectory`, `.mirrorRoot`,
  `.viewerSocket(block:)`, `RelayProtocol.forwardDeadline` (4 s) and `.previewAcceptDeadline` (7 s).
- Produces:
  - `public struct RemotePreviewRecord: Codable, Equatable, Sendable` with the spec's fields (`id`, `pid`, `started`,
    `server`, `endpoint`, `session`, `anchor`, `relay`, `file`, `forward {id, port, pid}`, `viewerPID`, `mirror`), and
    `public func save(in directory: URL) throws` (0600), `public static func loadAll(in directory: URL) -> [RemotePreviewRecord]`,
    `public func remove(in directory: URL)`, `public var isAlive: Bool` (`kill(pid, 0) == 0 || errno == EPERM`).
  - `public static func sweepDeadMirrors(records directory: URL, mirrorRoot: URL)` (removes mirrors of dead records).
  - `termdown remote-preview --id ID --server LABEL --endpoint URL --session S --anchor BLOCK --file PATH [--notice TEXT]`,
    readiness on fd 3: writes exactly `ready\n` or `error <message>\n`.
  - Steps 1–11 of the spec's "The Mac-side process", with these deadlines: the forward's port within
    `forwardDeadline` (4 s), the helper's connection within `previewAcceptDeadline` (7 s). Together they stay under
    the 12 s `open` waits for `ready`, so the user sees termdown's message, not a timeout. The relay is launched by
    `["run", "-s", session, "-b", anchor, "--split", "right", "--ratio", "45", "--label", "termdown", "--focus=false", "--json", "--"] + RemoteHelper.launchCommand(mode: "relay", arguments: ["--id", id, "--port", String(remotePort), "--file", path])`;
    the accept watched by polling `target.resolve` on the relay block every 2 s and calling `listener.cancel()` when it
    is gone, then reading the block's last screen line for the error; the viewer spawned on `openpty` with the
    environment and arguments of spec step 9; `RelayPump(socket:pty:)` started only after WELCOME (no frames are
    carried over from the handshake); `RelayPump.onControl` handling:
    - `resize`: `TIOCSWINSZ` on the pty master, then `kill(viewerPID, SIGWINCH)`. The pty is not the viewer's
      controlling tty, so `TIOCSWINSZ` alone signals nothing; set the size from HELLO the same way before the viewer's
      first frame.
    - `changed` for the document: ignored when its size and `mtime_ns` equal the last ones pulled (HELLO's `file`
      state at first); otherwise re-pull it, re-read image references, and send `watch` with the document and the
      images. If the document had been reported `gone`, clear its notice with `ViewerSocketClient.clearNotice(to:)`
      (Task 11).
    - `changed` for an image: pull it if its `size` is at most `RemoteMirror.maxImageBytes` and it is not already
      pulled at that size and mtime; larger ones are skipped. The helper reports every newly watched path at once
      (Task 6), so this is how image sizes are learned. Pulls for the same directory that arrive together use
      `copyArguments`; if a grouped `rex cp` fails (it copies nothing when one source is missing), retry each file with
      `singleCopyArguments` and skip the ones that still fail.
    - Any pull failure for the document: `sendNotice("Could not update from \(host): \(message); showing the last copy")`.
    - `gone` for the document: `sendNotice("\(name) was deleted on \(host); showing the last copy")`; for an image:
      nothing (the viewer shows its missing-image placeholder after the next pull).
  - Failure messages written to fd 3 as `error <message>` (spec, Messages), exactly:
    - accept deadline passed or cap reached (`AcceptFailure.deadline`/`.tooMany`):
      `termdown: the helper on \(host) could not connect to this Mac (<reason>). Try again.`, where `<reason>` is
      `no connection arrived` when nothing was refused, else `refused: ` and the refusal codes joined by `, `
      (`refused: token, late`), and for `.tooMany` `too many connections`.
    - a refusal with `protocolVersion`: `termdown: the helper on \(host) speaks protocol <n>; this termdown speaks 1. Run termdown setup and try again.`
    - the relay block gone before a connection passed (`AcceptFailure.cancelled` after the `target.resolve` poll):
      `termdown: the helper on \(host) did not connect (<last non-empty line of the block's screen>)`, or without the
      parentheses when there is no line. Read the line with `rex -S <label> capture -b <block> --trim --unwrap` before
      the block disappears; if it is already gone, leave the reason out.
    - the forward failing: `RexForwardError.description`; the file missing: `termdown: no such file on \(host): \(path)`.
  - The spec's teardown on every end path, including SIGTERM/SIGINT/SIGHUP handlers and `atexit`.

Also add to `RemotePreviewRecord.swift` the pure piece that turns an accept failure into its message, so it is tested:
`public static func acceptFailureMessage(_ failure: RelayListener.AcceptFailure, host: String, lastLine: String?, protocolSeen: Int?) -> String`. A failure whose
refusals include `protocolVersion` gives the protocol message (with `listener.refusedProtocol`) before any other.

- [ ] **Step 1: Write the failing tests for the record**

```swift
@Suite struct RemotePreviewRecordTests {
  @Test func savesLoadsAndSweeps() throws {
    let dir = tempDir(), mirrors = tempDir()
    let dead = RemotePreviewRecord(id: "dead", pid: 999_999, started: 0, server: "build-host", endpoint: "https://build-host.example.net", session: "session:sample-1", anchor: "block:a", relay: "block:r", file: "/h/a.md", forward: .init(id: "f", port: 41234, pid: 999_998), viewerPID: nil, mirror: mirrors.appendingPathComponent("dead").path)
    var live = dead; live.id = "live"; live.pid = getpid(); live.mirror = mirrors.appendingPathComponent("live").path
    try dead.save(in: dir); try live.save(in: dir)
    try FileManager.default.createDirectory(atPath: dead.mirror, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: live.mirror, withIntermediateDirectories: true)
    #expect(Set(RemotePreviewRecord.loadAll(in: dir).map(\.id)) == ["dead", "live"])
    RemotePreviewRecord.sweepDeadMirrors(records: dir, mirrorRoot: mirrors)
    #expect(!FileManager.default.fileExists(atPath: dead.mirror))
    #expect(FileManager.default.fileExists(atPath: live.mirror))
  }

  @Test func acceptFailureMessages() {
    #expect(RemotePreviewRecord.acceptFailureMessage(.deadline(refused: []), host: "build-host", lastLine: nil, protocolSeen: nil)
      == "termdown: the helper on build-host could not connect to this Mac (no connection arrived). Try again.")
    #expect(RemotePreviewRecord.acceptFailureMessage(.deadline(refused: [.token, .late]), host: "build-host", lastLine: nil, protocolSeen: nil)
      == "termdown: the helper on build-host could not connect to this Mac (refused: token, late). Try again.")
    #expect(RemotePreviewRecord.acceptFailureMessage(.deadline(refused: [.protocolVersion]), host: "build-host", lastLine: nil, protocolSeen: 2)
      == "termdown: the helper on build-host speaks protocol 2; this termdown speaks 1. Run termdown setup and try again.")
    #expect(RemotePreviewRecord.acceptFailureMessage(.cancelled, host: "build-host", lastLine: "termdown: python3 was not found on this host", protocolSeen: nil)
      == "termdown: the helper on build-host did not connect (termdown: python3 was not found on this host)")
  }
}
```

- [ ] **Step 2: Run to verify it fails**

Run: `swift test --filter RemotePreviewRecordTests`
Expected: build failure, `cannot find 'RemotePreviewRecord' in scope`.

- [ ] **Step 3: Implement `RemotePreviewRecord.swift`**

- [ ] **Step 4: Run to verify it passes**

Run: `swift test --filter RemotePreviewRecordTests`
Expected: 2 tests pass.

- [ ] **Step 5: Implement `RemotePreviewCommand.swift` and the `main.swift` route**

Keep the command under about 300 lines by calling the Core types; it holds the sequence, the pty spawn and the
teardown only.

- [ ] **Step 6: Build**

Run: `swift build`
Expected: succeeds with no new warnings in the touched files.

- [ ] **Step 7: Integration check against the real host**

With the host label from the orchestrator (never committed), a session you created there and a file you wrote there:
`swift run termdown remote-preview --id t1 --server $HOST --endpoint <its endpoint> --session <yours> --anchor <your block> --file <file> 3>&1`.
Expected: prints `ready`; a pane opens beside your block showing the rendered file; `q` closes it; afterwards
`rex -S $HOST forward ls -s <yours>` lists nothing and `~/Library/Caches/termdown/remote/t1` is gone. Then close the relay
pane with `rex -S $HOST block close <relay>` during a second run: same cleanup. A third run whose document references
one existing and one missing image: the preview opens, the existing image shows, nothing fails. A fourth run where you
close the relay block as soon as `rex run` returns (before the helper connects): `remote-preview` prints
`error termdown: the helper on … did not connect …` within a few seconds, not after the full deadline, and leaves no
record, forward or mirror. In the first run, resize the relay pane: the preview re-wraps (the SIGWINCH path). Delete and
recreate the file: the notice shows, then clears. Record all four results in
the commit message body (no host names).

- [ ] **Step 8: Commit**

```bash
git add Sources/TermDownCore/RemotePreviewRecord.swift Sources/termdown/RemotePreviewCommand.swift Sources/termdown/main.swift Tests/TermDownCoreTests/RemotePreviewRecordTests.swift
git commit -m "Add the remote-preview process"
```

---

### Task 21: Remote open decisions and review arguments

**Tier:** cheap

**Files:**
- Create: `Sources/TermDownCore/RemoteOpen.swift`
- Modify: `Sources/TermDownCore/RexTarget.swift` (`ReviewArguments`)
- Test: `Tests/TermDownCoreTests/RemoteOpenTests.swift` (swift-testing)

**Interfaces:**
- Consumes: `ViewerState.remoteHost/remotePath` and its initializer (Task 11); `RemoteOrigin.reviewNotice(host:)`
  (Task 10); `RemoteTargetOptions` (Task 14); `OpenPolicy` (existing); `OpenFailure` lives in the `termdown` target, so
  this task defines its own error.
- Produces:
  - `public enum RemoteOpen`:
    - `public static func reusablePreview(states: [String: ViewerState], host: String, path: String, policy: OpenPolicy) -> String?`
      (a block whose state has the same `remoteHost` and `remotePath`; the newest by `openedAt`; nil for `.new`)
    - `public static func replaceNote(host: String) -> String` → `termdown: a preview of a file on \(host) cannot show another file yet; opened a new one`
    - `public struct Failure: Error, Equatable, CustomStringConvertible { public let description: String }`
    - `public static func readiness(_ line: String) -> Failure?` (`ready` → nil; `error X` → `Failure` with `X`;
      anything else, or empty → `termdown: the preview did not start`)
    - The review notice is not defined here: callers use `RemoteOrigin.reviewNotice(host:)`.
  - `ReviewArguments` gains `public var remote: RemoteTargetOptions` (default empty), parsed with
    `RemoteTargetOptions.take` and checked with `validate` from Task 14, so its rules and error texts are the ones
    `open` has. Do not copy those rules.

- [ ] **Step 1: Write the failing tests**

```swift
@Suite struct RemoteOpenTests {
  @Test func reusesOnlyTheSameRemoteFile() {
    let a = ViewerState(file: "/m/a.md", openedAt: 1, opener: nil, remoteHost: "build-host", remotePath: "/h/a.md")
    let b = ViewerState(file: "/m/b.md", openedAt: 2, opener: nil, remoteHost: "build-host", remotePath: "/h/b.md")
    #expect(RemoteOpen.reusablePreview(states: ["block:a": a, "block:b": b], host: "build-host", path: "/h/b.md", policy: .perFile) == "block:b")
    #expect(RemoteOpen.reusablePreview(states: ["block:a": a], host: "build-host", path: "/h/a.md", policy: .replace) == "block:a")
    #expect(RemoteOpen.reusablePreview(states: ["block:a": a], host: "build-host", path: "/h/a.md", policy: .new) == nil)
    #expect(RemoteOpen.reusablePreview(states: ["block:a": a], host: "lab", path: "/h/a.md", policy: .perFile) == nil)
  }

  @Test func readsReadiness() {
    #expect(RemoteOpen.readiness("ready") == nil)
    #expect(RemoteOpen.readiness("error termdown: no such file on build-host: /h/a.md") == .init(description: "termdown: no such file on build-host: /h/a.md"))
    #expect(RemoteOpen.readiness("") == .init(description: "termdown: the preview did not start"))
  }

  @Test func texts() {
    #expect(RemoteOpen.replaceNote(host: "build-host") == "termdown: a preview of a file on build-host cannot show another file yet; opened a new one")
  }

  @Test func reviewArgumentsTakeTheServer() throws {
    let review = try ReviewArguments.parse(["--server", "build-host", "--block", "block:sample-1", "/h/a.md"]).get()
    #expect(review.remote.server == "build-host" && review.remote.block == "block:sample-1" && review.file == "/h/a.md")
    guard case .failure(let error) = ReviewArguments.parse(["--server", "build-host", "/h/a.md"]) else { Issue.record(); return }
    #expect(error.description.hasPrefix("termdown: with --server, name the pane to open beside: --block or --session"))
  }
}
```

- [ ] **Step 2: Run to verify it fails**

Run: `swift test --filter RemoteOpenTests`
Expected: build failure, `cannot find 'RemoteOpen' in scope`.

- [ ] **Step 3: Implement `RemoteOpen.swift` and the `ReviewArguments` options**

- [ ] **Step 4: Run to verify it passes**

Run: `swift test --filter RemoteOpenTests` then `swift test --filter TermDownCoreTests`
Expected: all pass.

- [ ] **Step 5: Commit**

```bash
git add Sources/TermDownCore/RemoteOpen.swift Sources/TermDownCore/RexTarget.swift Tests/TermDownCoreTests/RemoteOpenTests.swift
git commit -m "Decide reuse and readiness for remote opens"
```

---

### Task 22: `termdown open` and `review` for remote files

**Tier:** standard

**Files:**
- Modify: `Sources/termdown/OpenCommand.swift` (`openRemote`)
- Modify: `Sources/termdown/ReviewCommand.swift`
- Modify: `Sources/termdown/main.swift` (`knownHosts` for `HOST:PATH`)

**Interfaces:**
- Consumes: `OpenArguments.server/block/session` and `parse(_:knownHosts:localFileExists:)` (Task 14);
  `ReviewArguments.remote`, `RemoteOpen` (Task 21); `RemoteOrigin.reviewNotice(host:)` (Task 10);
  `RexServerLocator.identify(label:)`, `RexServerLocator.candidateLabels(hostsJSON:)`, `RexServerLocatorError`
  (Task 4); `RexServer.rexArguments`, `RexServerCache` (Task 3); `RexRemoteProbeHost.installHelper/checkHelper`
  (Task 19); `RemoteHelperError` (Task 18);
  `ViewerSocketClient.query`, `SupportPaths.viewerSocket(block:)` (existing); the `remote-preview` command line and its
  fd 3 readiness protocol (Task 20); `BridgeCommand.spawn` (`Sources/termdown/BridgeCommand.swift`) as the pattern for a
  detached `posix_spawn` with `POSIX_SPAWN_SETSID`.
- Produces: `static func openRemote(_ arguments: OpenArguments, notice: String?) throws` in `OpenCommand`:
  1. `main.swift` passes `knownHosts` (`RexServerLocator.candidateLabels` of `rex hosts --json`) to
     `OpenArguments.parse` only when the file argument contains `:`.
  2. `RexServerLocator.identify(label:)`: the server, its revision checked. Do not write another whoami path.
  3. Anchor: `--block` resolved with `target.resolve` on that server (not found →
     `termdown: <block> is not on <label>`); else `--session`'s focused block from
     `server.rexArguments(["session", "inspect", session, "--json"])` via the existing `resolveTarget`.
  4. Make FILE absolute before anything uses it: `~` and `~/…` are expanded with the remote home from
     `block call process` on the anchor (`process.home`); a relative path is joined to the anchor's working directory
     from `block call pwd`, then normalised (`..` resolved). `~name/…` is not supported (`rex cp` and `list_dir` do not
     expand it either, Task 1) and is treated as relative. Everything after this step, `--file` included, gets the
     absolute path.
  5. `.html` → `termdown: HTML pages on <label> cannot be previewed yet`.
  6. Helper ready: `RexRemoteProbeHost(…).installHelper(token: nil, id:)`, then `checkHelper()` (it runs the `check` block
     only when the cache has no entry for this helper hash). Its errors (`pythonMissing`, `pythonTooOld`,
     `uploadFailed`, `noFileCopy`) print their description and exit 1, before any pane is split.
  7. The file must exist: `list_dir` of its parent (absolute) through the anchor block (missing →
     `termdown: no such file on <label>: <path>`).
  8. Reuse: query the viewer sockets of the `termdown`-labelled blocks in the anchor's window
     (`server.rexArguments(["block", "ls", "-s", session, "--json"])` + `previewBlocks` + `ViewerSocketClient.query`);
     `RemoteOpen.reusablePreview` → focus it with `server.rexArguments(["focus", block])` and return.
     For `--replace` or `preview-mode single`, print `RemoteOpen.replaceNote(host:)` to stderr and continue.
  9. Spawn `termdown remote-preview` detached with a pipe as fd 3; read one line within 12 s; apply
     `RemoteOpen.readiness`; on a `Failure` throw its description.
  - `ReviewCommand`: when `remote.server` is set, call
    `OpenCommand.openRemote(…, notice: RemoteOrigin.reviewNotice(host:))` and exit 0 on success.

- [ ] **Step 1: Build**

Run: `swift build`
Expected: succeeds (no unit test: the pure parts are covered by Tasks 14 and 21).

- [ ] **Step 2: Implement `openRemote`, the review path and the `main.swift` change**

- [ ] **Step 3: Run the core tests and build**

Run: `swift test --filter TermDownCoreTests` then `swift build`
Expected: all pass; build succeeds.

- [ ] **Step 4: Integration check against the real host**

In your own session on the host (label from the orchestrator), with your own file:
`swift run termdown open --server $HOST --block <your block> <file>` → exit 0 and a preview beside your block;
the same again → the existing preview is focused, no second pane; `swift run termdown open --server $HOST --block <your block> /no/such.md`
→ `termdown: no such file on <label>: /no/such.md`, exit 1; `swift run termdown review --server $HOST --block <your block> <file>`
→ a preview whose bar shows the review notice; `swift run termdown open --server $HOST <file>` → the `--block or --session`
usage error, exit 64; `swift run termdown open --server $HOST --block <your block> ~/<file under home>` and the same
file given relative to your pane's working directory → both open the same absolute path. Before the first run, clear
this host's helper entry from `~/Library/Caches/termdown/servers.json` (or move the file aside and restore it after):
the first open runs the `check` block once, and `rex -S $HOST ls` shows the `termdown` session only while it runs; the
second open runs no `check`. Close every pane you opened.

- [ ] **Step 5: Commit**

```bash
git add Sources/termdown/OpenCommand.swift Sources/termdown/ReviewCommand.swift Sources/termdown/main.swift
git commit -m "Open and review files on remote servers"
```

---

### Task 23: Cmd-Shift-R and the other bindings for remote panes

**Tier:** standard

**Files:**
- Modify: `Sources/TermDownCore/RexFindBinding.swift`
- Test: `Tests/TermDownCoreTests/RexFindBindingTests.swift`

**Interfaces:**
- Consumes: `pane-files` JSON with `server` (Task 19); `open`/`review` flags `--server`, `--block`, `--session`
  (Tasks 14, 22); answers U1: B and U2: B (spec, "Verified on a real host").
- Produces, in `RexFindBinding.lua`:
  - `termdown_review_pane`: `pane-files` runs as `rex.exec(argv, { timeout = 12 })` with no server option (the action
    gets no server hint, U1: B; `pane-files` finds the server itself).
    `local server = type(decoded) == "table" and decoded.server or nil`; `args.list` returns
    `{ files = files, server = server }`. With a server: `review` starts false, the toggle row is not added, and the
    picker title is `Open in TermDown`. Without a server: unchanged. The final command is built step by step, so a nil
    `ctx.session_id` leaves no hole in the argv:

    ```lua
    local argv = { termdown, command }
    local options = { timeout = 15 }
    if server ~= nil then
      argv[#argv + 1] = "--server"
      argv[#argv + 1] = server.label
      argv[#argv + 1] = "--block"
      argv[#argv + 1] = block
      if ctx.session_id ~= nil then
        argv[#argv + 1] = "--session"
        argv[#argv + 1] = ctx.session_id
      end
    else
      options.env = { REX_BLOCK = block, REX_SESSION = ctx.session_id }
    end
    argv[#argv + 1] = path
    local result, problem = rex.exec(argv, options)
    ```

  - Remote blocks (U2: B). The action's `rex.block.call` reaches only this Mac's server, so a call about a block on
    another server fails. Add this function and use it wherever a local call returned nil for the focused block:

    ```lua
    -- A pane on another server: the action's rex.block.call reaches only this Mac's server. Find the server whose
    -- session holds the block; rex.server(label).block.call needs the session attached first.
    local function termdown_remote_call(method, params, session)
      if session == nil then return nil end
      for _, label in ipairs(rex.servers() or {}) do
        local server = rex.server(label)
        local _, attach_err = server.call("session.attach", { session_id = session })
        if attach_err == nil then
          local result, err = server.block.call("com.superlogical.terminal", method, params)
          if err == nil and result ~= nil then return result, server end
        end
      end
      return nil
    end
    ```

    Calls report failure as a second return value, never as a Lua error, so check it every time.
    `termdown_pane(block, session)` returns `is_termdown, server` (server nil for a local block): when the local
    `process` call returns nil, it tries `termdown_remote_call("process", { block_id = block, session_id = session },
    session)` and treats the block as a termdown pane only when the foreground is named `termdown` (the helper renames
    itself on Linux). For a remote block it does not accept `python3`; on a host where the rename does not take, Cmd-F
    in a remote preview opens Rex's Find, which is acceptable for v1 (manual checklist step 6). The Cmd-F action, copy
    path and select agent then send their `write` through the same server: `server.block.call(terminal, "write",
    { block_id = block, session_id = session, data = … })` when `server` is not nil, the local call otherwise. Restart
    lists only this Mac's session, as today.
  - Local `termdown_pane`: also true when the foreground is named `python3` or `python` and the block's label is
    `termdown`.

- [ ] **Step 1: Write the failing tests**

```swift
func testReviewPassesTheServerForRemotePanes() {
  let lua = RexFindBinding.lua
  XCTAssertTrue(lua.contains("local found, failure = rex.exec(argv, { timeout = 12 })"))
  XCTAssertTrue(lua.contains("local options = { timeout = 15 }"))
  XCTAssertTrue(lua.contains("local result, problem = rex.exec(argv, options)"))
  XCTAssertTrue(lua.contains(#"argv[#argv + 1] = "--server""#))
  XCTAssertFalse(lua.contains("timeout = 20"))
  XCTAssertFalse(lua.contains("rex.exec(argv, { timeout = 15 })"))
}
func testRemoteBlocksAreReachedThroughTheirServer() {
  XCTAssertTrue(RexFindBinding.lua.contains(#"server.call("session.attach", { session_id = session })"#))
  XCTAssertTrue(RexFindBinding.lua.contains("rex.servers()"))
}
func testRelayPaneCountsAsATermdownPane() {
  XCTAssertTrue(RexFindBinding.lua.contains(#"name == "python3""#))
}
func testEditedConfigPassesRexCheck() throws {
  // Only when TERMDOWN_LIVE_REX=1 and `rex` is on PATH (XCTSkip otherwise): write installing(into: "") to a temp file
  // and run `rex config check <temp> --autostart=false`; expect status 0. Tests never call the real rex unless asked.
}
```

Run `TERMDOWN_LIVE_REX=1 swift test --filter RexFindBindingTests` once by hand in this task, and say in the report that
`rex config check` passed.

- [ ] **Step 2: Run to verify it fails**

Run: `swift test --filter RexFindBindingTests`
Expected: `testReviewPassesTheServerForRemotePanes` fails.

- [ ] **Step 3: Edit the Lua**

- [ ] **Step 4: Run to verify it passes**

Run: `swift test --filter RexFindBindingTests`
Expected: all pass.

- [ ] **Step 5: Commit**

```bash
git add Sources/TermDownCore/RexFindBinding.swift Tests/TermDownCoreTests/RexFindBindingTests.swift
git commit -m "Pass the pane's server from Cmd-Shift-R"
```

---

### Task 24: `termdown doctor` for remote previews

**Tier:** cheap

**Files:**
- Modify: `Sources/TermDownCore/RemotePreviewRecord.swift` (add `RemoteDoctor`)
- Modify: `Sources/termdown/DoctorCommand.swift`
- Test: `Tests/TermDownCoreTests/RemoteDoctorTests.swift` (swift-testing)

**Interfaces:**
- Consumes: `RemotePreviewRecord` (Task 20), `RexServerCache` (Task 3), `RemoteHelper.hash` (Task 5),
  `RexForward.forwardID(listJSON:remotePort:)` (public, Task 17), `DiagnosticLine` (existing,
  `Sources/TermDownCore/EditorDiagnostics.swift`, levels `ok`, `fail`, `info`), fixture `forward-ls.json`.
- Produces:
  - `public enum RemoteDoctor`
  - `public static func lines(records: [RemotePreviewRecord], cache: RexServerCache, forwardStillListed: (RemotePreviewRecord) -> Bool?) -> [DiagnosticLine]`
    (`nil` from the closure means the host did not answer):
    - no dead records → `.ok "no leftover remote previews"`
    - each dead record → `.fail "remote preview of build-host:/h/a.md ended without cleaning up"`, then
      `.info "close its forward with: rex -S build-host forward close <id>"` when listed, or
      `.info "build-host did not answer; its forward may still be open"` when nil
    - each cached server → `.info "remote host build-host: Rex API 23, python3 3.12.3, helper current"` (or
      `helper not installed` / `helper outdated` by comparing the cached hash with `RemoteHelper.hash`), and, when a helper
      is recorded, `.info "build-host keeps termdown's helper at ~/.cache/termdown/termdown-helper-<hash>.py (remove it by hand if you no longer preview files there)"`
  - `DoctorCommand` prints these the way it prints `EditorDoctor`'s `DiagnosticLine`s; the forward check runs
    `rex -S <label> --timeout 3s forward ls -s <session> --json` per dead record and looks for the record's forward
    with `RexForward.forwardID` (a forward's id is its tunnel `block_id`).

- [ ] **Step 1: Write the failing tests**

```swift
@Suite struct RemoteDoctorTests {
  @Test func noRecordsIsOK() { #expect(RemoteDoctor.lines(records: [], cache: RexServerCache(), forwardStillListed: { _ in false }) == [DiagnosticLine(level: .ok, text: "no leftover remote previews")]) }
  @Test func deadRecordWithListedForward() { /* expect the fail line then the close-command info line, exact text */ }
  @Test func deadRecordWithUnreachableHost() { /* nil → "build-host did not answer; its forward may still be open" */ }
  @Test func cachedHelperIsMentioned() { /* cache with helper hash == RemoteHelper.hash → "helper current" line and the "keeps termdown's helper" line */ }
}
```

- [ ] **Step 2: Run to verify it fails**

Run: `swift test --filter RemoteDoctorTests`
Expected: build failure, `cannot find 'RemoteDoctor' in scope`.

- [ ] **Step 3: Implement `RemoteDoctor` and wire it into `DoctorCommand`**

- [ ] **Step 4: Run to verify it passes**

Run: `swift test --filter RemoteDoctorTests` then `swift build`
Expected: pass.

- [ ] **Step 5: Commit**

```bash
git add Sources/TermDownCore/RemotePreviewRecord.swift Sources/termdown/DoctorCommand.swift Tests/TermDownCoreTests/RemoteDoctorTests.swift
git commit -m "Report leftover remote previews in termdown doctor"
```

---

### Task 25: Manual checklist on the real host, and README

**Tier:** capable

**Files:**
- Modify: `README.md` (new section "Remote hosts" after "Review")
- Modify: `docs/superpowers/specs/2026-12-03-remote-panes-design.md` (a "Manual checklist results" section)

**Interfaces:**
- Consumes: the whole feature (Tasks 1–24). The host label from the orchestrator; never committed.
- Produces: one result line per checklist step, and the README section.

- [ ] **Step 1: Prepare**

`swift build -c release`; point the config's `termdownPath` at the built binary only if the owner agreed through the
orchestrator; otherwise run every step through `swift run termdown …` and the `rex do termdown_review_pane` action
against your own panes. Create your own session on the host (`rex -S $HOST new td-check --json`) and your own files in
`/tmp/td-check/` there. Do not use the owner's sessions.

- [ ] **Step 2: Run the spec's manual checklist, steps 1 to 16**

For each step, drive Rex with `rex -S $HOST send`, `send-key`, `block call format`, `forward ls`, `rex do`, and record
`N. pass|fail|not run: <what you saw>`. Steps that need the app's own keystroke (Cmd-Shift-R, Cmd-F) and cannot be sent
by `rex` are marked `not run: needs the owner` with the exact thing for the owner to try. Steps 9 (network loss) and 10
(no python3) are run only if the orchestrator provides a way; otherwise `not run`.

- [ ] **Step 3: Clean up**

Kill your session, remove `/tmp/td-check/` on the host, and confirm `swift run termdown doctor` shows
`no leftover remote previews`.

- [ ] **Step 4: Write the README section**

Cover, in the README's voice: Cmd-Shift-R and `termdown open --server HOST --block|--session` / `HOST:FILE` work in panes
on any host in `rex hosts`; the host needs Python 3.8 or later on the login shell's PATH; termdown copies a small helper
to `~/.cache/termdown/` there and leaves it; editing, review, agent pairing, and clicking paths in remote panes are not
available yet (what each says); frames cross the network, so large pages redraw more slowly than locally;
`termdown doctor` reports leftovers. Neutral names only.

- [ ] **Step 5: Privacy check and commit**

Run the privacy grep from Global Constraints and confirm no hit.

```bash
git add README.md docs/superpowers/specs/2026-12-03-remote-panes-design.md
git commit -m "Document remote hosts and record the manual check"
```

---

## Self-review notes

- Spec coverage: discovery (4), caching (3), finding files (6, 7, 19), helper install and launch (5, 18), the
  `termdown` probe session (17), wire protocol (2, 5, 15, 16), command line (14, 21, 22), Lua (23), the Mac process and
  lifecycle (20), mirroring (8, 20), theme (9, 13), viewer remote mode (10, 11, 12, 13), security (5, 15, 18),
  messages (4, 12, 18, 20, 21, 22, 24), doctor (24), clicked paths (README in 25), decisions 1 to 4 (17, 15, 24, 5 and
  18), testing and the manual checklist (every task, 25).
- Out of v1 and not planned: `HTMLViewCommand` changes (refused in Task 22), reusing a remote preview for another file.
- Task 1's answers, with only the chosen branch kept: U1 B (no hint: Tasks 4, 19, 23), U2 B (`session.attach` then
  `rex.server(label).block.call`: Task 23), U3 B (no identity → this Mac's theme: Task 9), U4 A (detached blocks in
  the `termdown` session, which termdown kills: Tasks 17, 19), U5 A (`SIGINT` removes the forward: Task 17), U6
  (`node`, `login_name`, `user_id`: Task 9), U7 (keep-open, `wait`, `capture`, `close`: Tasks 17, 18, 19), path rules
  (Tasks 18, 22), `rex cp` all-or-nothing (Tasks 8, 20).
- Pre-flight findings 1 to 22 are folded into the tasks named in each. Deadlines are budgeted from the outside in:
  Lua gives `pane-files` 12 s and `open` 15 s; the probe accepts for 6 s; `remote-preview` waits 4 s for the forward
  and 7 s for the helper, inside the 12 s `open` waits.
