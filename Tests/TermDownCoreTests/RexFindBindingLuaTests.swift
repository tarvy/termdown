import Foundation
import XCTest

@testable import TermDownCore

/// Runs the binding's Lua under a stub `rex` table in a plain Lua interpreter, so the remote branches execute once
/// before the app does. Skipped when no Lua is installed: set `TERMDOWN_LUA` to a `lua` binary, or install one at
/// `/opt/homebrew/bin/lua` or `/usr/local/bin/lua`.
final class RexFindBindingLuaTests: XCTestCase {
  var directory: URL!

  override func setUpWithError() throws {
    directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: directory)
  }

  static func lua() -> String? {
    let environment = ProcessInfo.processInfo.environment
    let candidates = [environment["TERMDOWN_LUA"], "/opt/homebrew/bin/lua", "/usr/local/bin/lua"].compactMap { $0 }
    return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
  }

  static func luac() -> String? {
    let environment = ProcessInfo.processInfo.environment
    let candidates = [environment["TERMDOWN_LUAC"], "/opt/homebrew/bin/luac", "/usr/local/bin/luac"].compactMap { $0 }
    return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
  }

  /// The stub: records every `rex` call as one printed line. `pane-files` answers with the table named by
  /// `PANE_FILES`; the second `rex.exec` succeeds. The cache file lives under `HOME`.
  static let driver = #"""
    local scenario = os.getenv("SCENARIO")
    local function show(value)
      if type(value) ~= "table" then return tostring(value) end
      local parts = {}
      for _, item in ipairs(value) do parts[#parts + 1] = tostring(item) end
      return table.concat(parts, " ")
    end
    local answers = {
      one_local = { files = { { path = "/Users/sample/a.md", why = "named" } } },
      one_remote = { files = { { path = "/home/sample/a.md", why = "named" } }, server = { label = "build-host" } },
      two_local = { files = { { path = "/Users/sample/a.md", why = "x" }, { path = "/Users/sample/b.md", why = "y" } } },
      two_remote = {
        files = { { path = "/home/sample/a.md", why = "x" }, { path = "/home/sample/b.md", why = "y" } },
        server = { label = "build-host" },
      },
      bad_server = { files = { { path = "/Users/sample/a.md", why = "x" } }, server = {} },
    }
    local actions = {}
    local execs = 0
    rex = {
      action = function(definition) actions[definition.name] = definition end,
      bind = function() end,
      json = { decode = function(text)
        if text == "PANE" then return answers[os.getenv("PANE_FILES")] end
        -- The server cache: a fixed table for the sample session.
        if text:find("session:sample-1", 1, true) then
          return { sessions = { ["session:sample-1"] = { instance = "inst-1", checked = 1 } },
            servers = { ["inst-1"] = { label = os.getenv("CACHED_LABEL") or "build-host" } } }
        end
        error("unexpected json")
      end },
      exec = function(argv, options)
        execs = execs + 1
        print("exec " .. show(argv) .. " timeout=" .. tostring(options.timeout)
          .. " env=" .. tostring(options.env ~= nil and options.env.REX_BLOCK or nil))
        if execs == 1 then return { ok = true, stdout = "PANE", stderr = "" } end
        return { ok = true, stdout = "", stderr = "" }
      end,
      ui = { pick = function(spec)
        local ids = {}
        for _, item in ipairs(spec.items) do ids[#ids + 1] = item.id end
        print("pick " .. spec.title .. ": " .. table.concat(ids, " "))
        return spec.items[1].id
      end },
      servers = function() print("servers"); return { "lab", "build-host" } end,
      server = function(label)
        print("server " .. label)
        if label == "gone" then error("unknown server " .. label) end
        return {
          call = function(method, params) print("call " .. method .. " " .. params.session_id); return {}, nil end,
          block = { call = function(_, method, params)
            print("remote " .. method .. " " .. params.block_id)
            if method == "process" then return { foreground = { name = "termdown" } }, nil end
            return {}, nil
          end },
        }
      end,
      block = { call = function(_, method, params)
        print("local " .. method .. " " .. tostring(params.block_id))
        return nil, "not found"
      end },
      session = { list_blocks = function() return { blocks = {} } end },
      client = { queue = function(name) print("queue " .. name) end },
    }
    dofile(arg[1])
    local session = os.getenv("NO_SESSION") == nil and "session:sample-1" or nil
    local ctx = { block_id = "block:sample-1", session_id = session }
    if scenario == "review" then
      local result = actions.termdown_review_pane.run(ctx, { open = os.getenv("OPEN") == "1" })
      print("result " .. tostring(result.command) .. " " .. tostring(result.opened))
    else
      local result = actions.termdown_find.run(ctx, {})
      print("target " .. result.target)
    end
    """#

  func run(_ environment: [String: String]) throws -> [String] {
    let lua = try XCTUnwrap(Self.lua())
    let binding = directory.appendingPathComponent("binding.lua")
    try RexFindBinding.lua.write(to: binding, atomically: true, encoding: .utf8)
    let driver = directory.appendingPathComponent("driver.lua")
    try Self.driver.write(to: driver, atomically: true, encoding: .utf8)
    let home = directory.appendingPathComponent("home")
    let process = Process()
    process.executableURL = URL(fileURLWithPath: lua)
    process.arguments = [driver.path, binding.path]
    var base = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
    base.merge(environment) { $1 }
    process.environment = base
    let output = Pipe()
    let errors = Pipe()
    process.standardOutput = output
    process.standardError = errors
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    let problem = errors.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    XCTAssertEqual(process.terminationStatus, 0, String(decoding: problem, as: UTF8.self))
    return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
  }

  func writeCache() throws {
    let caches = directory.appendingPathComponent("home/Library/Caches/termdown")
    try FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
    try #"{"sessions":{"session:sample-1":{}}}"#.write(
      to: caches.appendingPathComponent("servers.json"), atomically: true, encoding: .utf8)
  }

  func requireLua() throws {
    try XCTSkipUnless(Self.lua() != nil, "no lua interpreter (set TERMDOWN_LUA)")
  }

  func testTheBindingParses() throws {
    let file = directory.appendingPathComponent("binding.lua")
    try RexFindBinding.lua.write(to: file, atomically: true, encoding: .utf8)
    let process = Process()
    if let luac = Self.luac() {
      process.executableURL = URL(fileURLWithPath: luac)
      process.arguments = ["-p", file.path]
    } else if let lua = Self.lua() {
      let check = directory.appendingPathComponent("check.lua")
      try "assert(loadfile(arg[1]))\n".write(to: check, atomically: true, encoding: .utf8)
      process.executableURL = URL(fileURLWithPath: lua)
      process.arguments = [check.path, file.path]
    } else {
      throw XCTSkip("no luac or lua (set TERMDOWN_LUAC or TERMDOWN_LUA)")
    }
    try process.run()
    process.waitUntilExit()
    XCTAssertEqual(process.terminationStatus, 0)
  }

  func testALocalPaneReviewsBesideThePane() throws {
    try requireLua()
    let lines = try run(["SCENARIO": "review", "PANE_FILES": "one_local"])
    XCTAssertEqual(
      lines.filter { $0.hasPrefix("exec") },
      [
        "exec termdown pane-files --block block:sample-1 --session session:sample-1 timeout=12 env=nil",
        "exec termdown review /Users/sample/a.md timeout=15 env=block:sample-1",
      ])
    XCTAssertEqual(lines.last, "result review /Users/sample/a.md")
  }

  func testARemotePaneRunsReviewWithTheServerSoTheNoticeShows() throws {
    try requireLua()
    let lines = try run(["SCENARIO": "review", "PANE_FILES": "one_remote"])
    XCTAssertEqual(
      lines.filter { $0.hasPrefix("exec") }.last,
      "exec termdown review --server build-host --block block:sample-1 --session session:sample-1 /home/sample/a.md"
        + " timeout=15 env=nil")
  }

  func testARemotePaneAskedOnlyToOpenRunsOpen() throws {
    try requireLua()
    let lines = try run(["SCENARIO": "review", "PANE_FILES": "one_remote", "OPEN": "1"])
    XCTAssertEqual(lines.last, "result open /home/sample/a.md")
    XCTAssertTrue(lines.contains { $0.hasPrefix("exec termdown open --server build-host --block block:sample-1") })
  }

  func testARemotePaneWithNoSessionLeavesSessionOut() throws {
    try requireLua()
    let lines = try run(["SCENARIO": "review", "PANE_FILES": "one_remote", "NO_SESSION": "1"])
    XCTAssertEqual(
      lines.filter { $0.hasPrefix("exec") },
      [
        "exec termdown pane-files --block block:sample-1 timeout=12 env=nil",
        "exec termdown review --server build-host --block block:sample-1 /home/sample/a.md timeout=15 env=nil",
      ])
  }

  func testTheRemotePickerHasNoToggleRow() throws {
    try requireLua()
    let remote = try run(["SCENARIO": "review", "PANE_FILES": "two_remote"])
    XCTAssertTrue(remote.contains("pick Open in TermDown: /home/sample/a.md /home/sample/b.md"), "\(remote)")
    let local = try run(["SCENARIO": "review", "PANE_FILES": "two_local"])
    XCTAssertTrue(
      local.contains("pick Review in TermDown: /Users/sample/a.md termdown:toggle /Users/sample/b.md"), "\(local)")
  }

  func testAMalformedServerIsTreatedAsLocal() throws {
    try requireLua()
    let lines = try run(["SCENARIO": "review", "PANE_FILES": "bad_server"])
    XCTAssertEqual(
      lines.filter { $0.hasPrefix("exec") }.last,
      "exec termdown review /Users/sample/a.md timeout=15 env=block:sample-1")
  }

  func testFindInARemotePaneAsksOnlyTheCachedServer() throws {
    try requireLua()
    try writeCache()
    let lines = try run(["SCENARIO": "find"])
    XCTAssertFalse(lines.contains("servers"), "never walks every server")
    XCTAssertEqual(lines.filter { $0.hasPrefix("server ") }, ["server build-host"])
    XCTAssertTrue(lines.contains("remote write block:sample-1"))
    XCTAssertEqual(lines.last, "target termdown")
  }

  func testFindInAPaneTermdownDoesNotKnowOpensRexFind() throws {
    try requireLua()
    let lines = try run(["SCENARIO": "find"])
    XCTAssertFalse(lines.contains { $0.hasPrefix("server") })
    XCTAssertTrue(lines.contains("queue client.find.open"))
    XCTAssertEqual(lines.last, "target rex")
  }

  func testFindWithACachedServerRexNoLongerKnowsOpensRexFind() throws {
    try requireLua()
    try writeCache()
    let lines = try run(["SCENARIO": "find", "CACHED_LABEL": "gone"])
    XCTAssertEqual(lines.filter { $0.hasPrefix("server ") }, ["server gone"])
    XCTAssertEqual(lines.last, "target rex")
  }
}
