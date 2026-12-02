import Foundation

/// termdown's entry in Claude Code's settings: a `PreToolUse` hook on `ExitPlanMode` that runs `termdown hook plan`.
/// The handler's command ends with a shell comment naming termdown, which is how install, status and remove find
/// termdown's own handler and leave every other hook alone.
public enum ClaudePlanHook {
  public static let marker = "termdown-plan-review"
  public static let event = "PreToolUse"
  public static let matcher = "ExitPlanMode"
  /// Seconds Claude Code waits for the hook. A little over termdown's own wait, so termdown always answers first.
  public static let timeout = Int(planReviewWait) + 60

  public enum State: String, Sendable, Equatable {
    /// termdown's handler is there and runs this termdown.
    case current
    /// termdown's handler is there with another command or timeout (an older install or another copy of termdown).
    case outdated
    case missing
  }

  public struct ShapeError: Error, Equatable, CustomStringConvertible {
    public let path: String
    public let what: String
    public var description: String { "\(path): \(what), so termdown left it alone" }
  }

  /// `CLAUDE_CONFIG_DIR/settings.json` when Claude Code is pointed elsewhere, else `~/.claude/settings.json`.
  public static func settingsFile(environment: [String: String], home: URL) -> URL {
    if let custom = environment["CLAUDE_CONFIG_DIR"], !custom.isEmpty {
      return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath).appendingPathComponent("settings.json")
    }
    return home.appendingPathComponent(".claude/settings.json")
  }

  public static func command(termdown: String) -> String {
    "\(shellQuoted(termdown)) hook plan # \(marker)"
  }

  static func shellQuoted(_ text: String) -> String {
    "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }

  static func handler(termdown: String) -> OrderedJSON {
    .object([
      .init("type", .string("command")), .init("command", .string(command(termdown: termdown))),
      .init("timeout", .number(String(timeout))),
    ])
  }

  static func isOurs(_ handler: OrderedJSON) -> Bool {
    handler["command"]?.stringValue?.contains(marker) == true
  }

  // MARK: Reading

  /// The settings as JSON: an empty object for a missing or blank file.
  static func settings(_ text: String?, path: String) throws -> OrderedJSON {
    guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .object([]) }
    let value: OrderedJSON
    do {
      value = try OrderedJSON.parse(text)
    } catch {
      throw ShapeError(path: path, what: "not valid JSON (\(error))")
    }
    guard value.objectMembers != nil else { throw ShapeError(path: path, what: "not a JSON object") }
    return value
  }

  public static func state(of text: String?, termdown: String, path: String = "settings.json") -> State {
    guard let settings = try? settings(text, path: path), let list = settings["hooks"]?[event]?.arrayValues else {
      return .missing
    }
    let ours = list.flatMap { $0["hooks"]?.arrayValues ?? [] }.filter(isOurs)
    guard !ours.isEmpty else { return .missing }
    let entry = list.first { ($0["hooks"]?.arrayValues ?? []).contains(where: isOurs) }
    let current = ours.count == 1 && ours[0] == handler(termdown: termdown) && entry?["matcher"] == .string(matcher)
    return current ? .current : .outdated
  }

  // MARK: Changing

  /// The settings with termdown's handler in them once, written over an earlier one in place. Everything else, other
  /// handlers in the same entry included, stays as it was. Nil when nothing would change.
  public static func installing(into text: String?, termdown: String, path: String = "settings.json") throws -> String?
  {
    var settings = try settings(text, path: path)
    var hooks = settings["hooks"] ?? .object([])
    guard hooks.objectMembers != nil else { throw ShapeError(path: path, what: "\"hooks\" is not an object") }
    var list = hooks[event] ?? .array([])
    guard var entries = list.arrayValues else { throw ShapeError(path: path, what: "\"hooks.\(event)\" is not a list") }
    let fresh = handler(termdown: termdown)
    var placed = false
    var emptied: Set<Int> = []
    for index in entries.indices {
      guard var handlers = entries[index]["hooks"]?.arrayValues, handlers.contains(where: isOurs) else { continue }
      if placed {
        handlers.removeAll(where: isOurs)
        if handlers.isEmpty { emptied.insert(index) }
      } else {
        let first = handlers.firstIndex(where: isOurs)!
        handlers[first] = fresh
        handlers = handlers.enumerated().filter { $0.offset == first || !isOurs($0.element) }.map(\.element)
        entries[index]["matcher"] = .string(matcher)
        placed = true
      }
      entries[index]["hooks"] = .array(handlers)
    }
    entries = entries.enumerated().filter { !emptied.contains($0.offset) }.map(\.element)
    if !placed {
      entries.append(.object([.init("matcher", .string(matcher)), .init("hooks", .array([fresh]))]))
    }
    list = .array(entries)
    hooks[event] = list
    settings["hooks"] = hooks
    let updated = settings.rendered() + "\n"
    return updated == text ? nil : updated
  }

  /// The settings without termdown's handler. An entry, event list or `hooks` object left empty by its removal goes
  /// too; anything that was already empty stays. Nil when termdown's handler is not there.
  public static func removing(from text: String?, path: String = "settings.json") throws -> String? {
    guard text != nil else { return nil }
    var settings = try settings(text, path: path)
    guard var hooks = settings["hooks"], let members = hooks.objectMembers else { return nil }
    var changed = false
    for member in members {
      guard let entries = member.value.arrayValues else { continue }
      var kept: [OrderedJSON] = []
      var touched = false
      for var entry in entries {
        guard let handlers = entry["hooks"]?.arrayValues, handlers.contains(where: isOurs) else {
          kept.append(entry)
          continue
        }
        touched = true
        let others = handlers.filter { !isOurs($0) }
        if others.isEmpty { continue }
        entry["hooks"] = .array(others)
        kept.append(entry)
      }
      guard touched else { continue }
      changed = true
      hooks[member.key] = kept.isEmpty ? nil : .array(kept)
    }
    guard changed else { return nil }
    settings["hooks"] = (hooks.objectMembers?.isEmpty ?? false) ? nil : hooks
    return settings.rendered() + "\n"
  }

  // MARK: Files

  public static func read(_ url: URL) throws -> String? {
    do {
      return try String(contentsOf: url.resolvingSymlinksInPath(), encoding: .utf8)
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return nil
    }
  }

  /// Writes `text` over the settings file through any symlink, keeping its permissions, by renaming a finished copy into
  /// place so Claude Code never reads half a file.
  public static func write(_ text: String, to configured: URL) throws {
    let url = configured.resolvingSymlinksInPath()
    let directory = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let candidate = directory.appendingPathComponent(".\(url.lastPathComponent).termdown-\(UUID().uuidString)")
    try Data(text.utf8).write(to: candidate, options: .withoutOverwriting)
    do {
      let permissions = (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]) ?? 0o644
      try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: candidate.path)
      guard rename(candidate.path, url.path) == 0 else {
        throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
      }
    } catch {
      try? FileManager.default.removeItem(at: candidate)
      throw error
    }
  }

  /// Installs into the file at `url`. True when the file changed.
  @discardableResult
  public static func install(at url: URL, termdown: String) throws -> Bool {
    guard let updated = try installing(into: read(url), termdown: termdown, path: url.path) else { return false }
    try write(updated, to: url)
    return true
  }

  /// Removes from the file at `url`. True when the file changed.
  @discardableResult
  public static func remove(at url: URL) throws -> Bool {
    guard let updated = try removing(from: read(url), path: url.path) else { return false }
    try write(updated, to: url)
    return true
  }
}
