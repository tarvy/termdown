import Foundation

public enum RexFindBinding {
  public static let actionName = "termdown_find"
  public static let restartActionName = "termdown_restart"
  public static let copyPathActionName = "termdown_copy_path"
  public static let selectAgentActionName = "termdown_select_agent"
  public static let reviewPaneActionName = "termdown_review_pane"
  public static let beginMarker = "-- >>> termdown: Cmd-F binding (managed by termdown setup; edits are replaced) >>>"
  public static let endMarker = "-- <<< termdown <<<"

  public static let lua = """
    \(beginMarker)
    -- The label of the server termdown last found `session` on, from its server cache; nil for a session on this Mac
    -- or one termdown does not know. `pane-files` and `open` write the entry before any relay pane exists, so a
    -- session the cache does not know holds no termdown pane.
    local function termdown_cached_label(session)
      if session == nil then return nil end
      local file = io.open((os.getenv("HOME") or "") .. "/Library/Caches/termdown/servers.json", "r")
      if file == nil then return nil end
      local text = file:read("*a")
      file:close()
      local ok, cache = pcall(rex.json.decode, text)
      if not ok or type(cache) ~= "table" or type(cache.sessions) ~= "table" or type(cache.servers) ~= "table" then
        return nil
      end
      local entry = cache.sessions[session]
      if type(entry) ~= "table" or type(entry.instance) ~= "string" then return nil end
      local known = cache.servers[entry.instance]
      if type(known) ~= "table" or type(known.label) ~= "string" or known.label == "" then return nil end
      return known.label
    end

    -- A pane on another server: the action's rex.block.call reaches only this Mac's server. Ask only the server the
    -- cache names for the session (never every server); rex.server(label).block.call needs the session attached
    -- first. rex.server raises for a label Rex no longer knows, so every call is guarded.
    local function termdown_remote_call(method, params, session)
      local label = termdown_cached_label(session)
      if label == nil then return nil end
      local ok, server = pcall(rex.server, label)
      if not ok or server == nil then return nil end
      local attached, _, attach_err = pcall(server.call, "session.attach", { session_id = session })
      if not attached or attach_err ~= nil then return nil end
      local called, result, err = pcall(server.block.call, "com.superlogical.terminal", method, params)
      if called and err == nil and result ~= nil then return result, server end
      return nil
    end

    local function termdown_label(block)
      local listed = rex.session.list_blocks{}
      for _, entry in ipairs((listed or {}).blocks or {}) do
        if entry.block_id == block then return entry.label end
      end
      return nil
    end

    -- Returns is_termdown, server (server is nil for a block on this Mac). A relay pane runs python3 under the label
    -- termdown, so a local python pane with that label counts; a remote one must be named termdown.
    local function termdown_pane(block, session)
      if block == nil then return false end
      local terminal = "com.superlogical.terminal"
      local process = rex.block.call(terminal, "process", { block_id = block })
      if process ~= nil then
        local name = process.foreground ~= nil and process.foreground.name or nil
        if name == "termdown" then return true end
        if name == "python3" or name == "python" then return termdown_label(block) == "termdown" end
        return false
      end
      local remote, server = termdown_remote_call("process", { block_id = block, session_id = session }, session)
      if remote ~= nil then
        return remote.foreground ~= nil and remote.foreground.name == "termdown", server
      end
      return termdown_label(block) == "termdown"
    end

    local function termdown_block_write(server, block, session, data)
      if server ~= nil then
        return server.block.call("com.superlogical.terminal", "write", { block_id = block, session_id = session, data = data })
      end
      return rex.block.call("com.superlogical.terminal", "write", { block_id = block, data = data })
    end

    rex.action{
      name = "\(actionName)",
      title = "Find (TermDown aware)",
      description = "Opens TermDown's find in a TermDown pane and Rex's Find everywhere else.",
      run = function(ctx, args)
        local is_termdown, server = termdown_pane(ctx.block_id, ctx.session_id)
        if is_termdown then
          local _, err = termdown_block_write(server, ctx.block_id, ctx.session_id, "\\27[102;9u")
          if err == nil then return { target = "termdown" } end
        end
        rex.client.queue("client.find.open")
        return { target = "rex" }
      end,
    }

    rex.bind("cmd+f", "\(actionName)")

    rex.action{
      name = "\(restartActionName)",
      title = "Restart TermDown",
      description = "Restarts every TermDown pane in this session on its own file, keeping unsaved edits.",
      keywords = "termdown markdown restart reload viewer",
      run = function(ctx, args)
        local targets = {}
        if termdown_pane(ctx.block_id) then targets[#targets + 1] = ctx.block_id end
        local listed = rex.session.list_blocks{}
        for _, entry in ipairs((listed or {}).blocks or {}) do
          if entry.block_id ~= ctx.block_id and termdown_pane(entry.block_id) then
            targets[#targets + 1] = entry.block_id
          end
        end
        local restarted = 0
        for _, block in ipairs(targets) do
          local _, err = rex.block.call(
            "com.superlogical.terminal", "write", { block_id = block, data = "\\27[998~" })
          if err == nil then restarted = restarted + 1 end
        end
        return { restarted = restarted }
      end,
    }

    -- The termdown pane to act on: the focused one, else the only one in the session.
    local function termdown_target(ctx)
      local is_termdown, server = termdown_pane(ctx.block_id, ctx.session_id)
      if is_termdown then return ctx.block_id, server end
      local listed = rex.session.list_blocks{}
      local found = {}
      for _, entry in ipairs((listed or {}).blocks or {}) do
        if termdown_pane(entry.block_id) then found[#found + 1] = entry.block_id end
      end
      if #found > 1 then error("focus a termdown pane first; " .. #found .. " are open", 0) end
      if #found == 0 then error("no termdown pane is open", 0) end
      return found[1], nil
    end

    local function termdown_write(ctx, data)
      local target, server = termdown_target(ctx)
      local _, err = termdown_block_write(server, target, ctx.session_id, data)
      if err ~= nil then error(err, 0) end
      return { target = "termdown" }
    end

    rex.action{
      name = "\(copyPathActionName)",
      title = "Copy open file path",
      description = "Copies the path of the file open in termdown, relative to the folder it was opened from.",
      keywords = "termdown markdown copy path file relative",
      run = function(ctx, args) return termdown_write(ctx, "\\27[997~") end,
    }

    rex.action{
      name = "\(selectAgentActionName)",
      title = "Select agent",
      description = "Chooses which Claude Code session gets termdown's highlights, or starts one beside it.",
      keywords = "termdown termdown markdown agent claude ide select pair highlights",
      run = function(ctx, args) return termdown_write(ctx, "\\27[996~") end,
    }
    -- Cmd-Shift-R: review the Markdown file this pane is about. `termdown pane-files` names the candidates from the
    -- pane's text and its Claude Code session's transcript, best guess first. One opens straight away; several ask
    -- which, and the second row switches between reviewing the file and only opening it.
    -- Rex's picker has a fixed width, so a row shows the end of a path: the part that tells two files apart.
    local function termdown_file_title(path)
      local name = path:match("[^/]+$") or path
      return (name:gsub("%.md$", ""):gsub("%.markdown$", ""))
    end

    local function termdown_near_folders(path)
      local folder = path:match("^(.*)/[^/]+$") or ""
      local parts = {}
      for part in folder:gmatch("[^/]+") do parts[#parts + 1] = part end
      if #parts <= 2 then return folder end
      return "…/" .. parts[#parts - 1] .. "/" .. parts[#parts]
    end

    local function termdown_binary()
      local file = io.open((os.getenv("HOME") or "") .. "/Library/Application Support/termdown/config.json", "r")
      if file ~= nil then
        local text = file:read("*a")
        file:close()
        local ok, config = pcall(rex.json.decode, text)
        if ok and type(config) == "table" and type(config.termdownPath) == "string" then return config.termdownPath end
      end
      return "termdown"
    end

    rex.action{
      name = "\(reviewPaneActionName)",
      title = "Review Markdown in This Pane",
      description = "Opens the Markdown file this pane is about in TermDown with review on, beside the pane.",
      keywords = "termdown markdown md review mark up passes open preview file pane",
      args = { open = "boolean?", first = "boolean?", list = "boolean?" },
      run = function(ctx, args)
        local block = ctx.block_id
        if block == nil then error("focus a pane first", 0) end
        local termdown = termdown_binary()
        local argv = { termdown, "pane-files", "--block", block }
        if ctx.session_id ~= nil then
          argv[#argv + 1] = "--session"
          argv[#argv + 1] = ctx.session_id
        end
        local found, failure = rex.exec(argv, { timeout = 12 })
        if found == nil then error("termdown: " .. tostring(failure), 0) end
        if not found.ok then error(found.stderr ~= "" and found.stderr or "termdown pane-files failed", 0) end
        local decoded = rex.json.decode(found.stdout)
        local files = (type(decoded) == "table" and decoded.files) or {}
        local server = nil
        if type(decoded) == "table" and type(decoded.server) == "table" and type(decoded.server.label) == "string"
          and decoded.server.label ~= "" then
          server = decoded.server
        end
        if args.list then return { files = files, server = server } end
        if #files == 0 then error("no Markdown file is named in this pane or its Claude Code session", 0) end

        local review = not args.open and server == nil
        local path = files[1].path
        local toggle = "termdown:toggle"
        while #files > 1 and not args.first do
          local items = {}
          for index, file in ipairs(files) do
            items[#items + 1] = {
              id = file.path, title = termdown_file_title(file.path), subtitle = termdown_near_folders(file.path),
              detail = file.why, icon = "document",
            }
            if index == 1 and server == nil then
              items[#items + 1] = {
                id = toggle, title = review and "Open without review instead" or "Review instead",
                subtitle = "Switches what choosing a file does", icon = "gear",
              }
            end
          end
          local choice = rex.ui.pick{
            title = review and "Review in TermDown" or "Open in TermDown",
            placeholder = "Markdown files from this pane, most relevant first",
            items = items,
          }
          if choice == nil then return { opened = nil } end
          if choice ~= toggle then
            path = choice
            break
          end
          review = not review
        end

        -- On a remote pane review is not available yet; `review --server` opens the preview and says so in its bar,
        -- unless the caller asked only to open.
        local command = (review or (server ~= nil and not args.open)) and "review" or "open"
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
        if result == nil then error("termdown: " .. tostring(problem), 0) end
        if not result.ok then error(result.stderr ~= "" and result.stderr or result.stdout, 0) end
        return { opened = path, command = command, candidates = #files }
      end,
    }

    rex.bind("shift+cmd+r", "\(reviewPaneActionName)")
    \(endMarker)
    """

  public static func configFile(environment: [String: String], home: URL) -> URL {
    if let path = environment["REX_CONFIG"], !path.isEmpty {
      return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    }
    if let base = environment["XDG_CONFIG_HOME"], !base.isEmpty {
      return URL(fileURLWithPath: base).appendingPathComponent("rex/init.lua")
    }
    return home.appendingPathComponent(".config/rex/init.lua")
  }

  public enum EditError: Error, Equatable, CustomStringConvertible {
    case unreadable(String)
    case notUTF8
    case unterminatedBlock
    case checkFailed(String)

    public var description: String {
      switch self {
      case .unreadable(let reason): "it could not be read (\(reason))"
      case .notUTF8: "it is not valid UTF-8"
      case .unterminatedBlock: "it has a termdown begin marker without the end marker"
      case .checkFailed(let output): "the edited config did not pass rex config check: \(output)"
      }
    }
  }

  public static func removing(from text: String) throws -> String {
    var lines = text.components(separatedBy: "\n")
    while let start = lines.firstIndex(of: beginMarker) {
      guard let end = lines[start...].firstIndex(of: endMarker) else { throw EditError.unterminatedBlock }
      lines.removeSubrange(start...end)
      if start > 0, start <= lines.count, lines[start - 1].isEmpty, start == lines.count || lines[start].isEmpty {
        lines.remove(at: start - 1)
      }
    }
    return lines.joined(separator: "\n")
  }

  public static func installing(into text: String) throws -> String {
    var kept = try removing(from: text)
    while kept.hasSuffix("\n\n") { kept.removeLast() }
    if kept.isEmpty { return lua + "\n" }
    return kept + (kept.hasSuffix("\n") ? "\n" : "\n\n") + lua + "\n"
  }

  public static func read(_ url: URL) throws -> String? {
    let data: Data
    do {
      data = try Data(contentsOf: url)
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return nil
    } catch {
      throw EditError.unreadable(error.localizedDescription)
    }
    guard let text = String(data: data, encoding: .utf8) else { throw EditError.notUTF8 }
    return text
  }

  public struct Editor {
    public var runner: ProcessRunning?
    public var rexPath: String?
    public var synchronize: (URL) throws -> Void

    public init(
      runner: ProcessRunning? = ProcessRunner(timeout: 10), rexPath: String?,
      synchronize: @escaping (URL) throws -> Void = Editor.fsync
    ) {
      self.runner = runner
      self.rexPath = rexPath
      self.synchronize = synchronize
    }

    public static func fsync(_ url: URL) throws {
      let handle = try FileHandle(forWritingTo: url)
      defer { try? handle.close() }
      try handle.synchronize()
    }

    @discardableResult
    public func install(at configured: URL) throws -> Bool {
      try edit(configured, checksCandidate: { _ in true }, change: { try RexFindBinding.installing(into: $0 ?? "") })
    }

    @discardableResult
    public func remove(at configured: URL) throws -> Bool {
      try edit(
        configured, checksCandidate: { (try? check($0)) != nil },
        change: { existing in
          guard let existing else { return nil }
          return try RexFindBinding.removing(from: existing)
        })
    }

    private func edit(
      _ configured: URL, checksCandidate: (URL) -> Bool, change: (String?) throws -> String?
    ) throws -> Bool {
      let url = configured.resolvingSymlinksInPath()
      let existing = try RexFindBinding.read(url)
      guard let updated = try change(existing), updated != existing else { return false }
      let directory = url.deletingLastPathComponent()
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      let candidate = directory.appendingPathComponent(".\(url.lastPathComponent).termdown-\(UUID().uuidString)")
      try Data(updated.utf8).write(to: candidate, options: .withoutOverwriting)
      do {
        let permissions = (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]) ?? 0o644
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: candidate.path)
        try synchronize(candidate)
        if checksCandidate(url) { try check(candidate) }
        guard rename(candidate.path, url.path) == 0 else {
          throw EditError.unreadable(String(cString: strerror(errno)))
        }
      } catch {
        try? FileManager.default.removeItem(at: candidate)
        throw error
      }
      return true
    }

    private func check(_ candidate: URL) throws {
      guard let runner, let rexPath else { return }
      let result = try runner.run(rexPath, ["config", "check", candidate.path, "--autostart=false"], timeout: 10)
      guard result.status == 0 else {
        let output = String(decoding: result.stdout + result.stderr, as: UTF8.self)
          .split(separator: "\n").filter { $0.lowercased().contains("error") }.joined(separator: "; ")
        throw EditError.checkFailed(output.isEmpty ? "exit status \(result.status)" : output)
      }
    }
  }
}

public func uninstallThenRemoveFindBinding(
  restore: () async throws -> [String], removeFindBinding: () -> Void
) async rethrows -> [String] {
  let failures = try await restore()
  if failures.isEmpty { removeFindBinding() }
  return failures
}
