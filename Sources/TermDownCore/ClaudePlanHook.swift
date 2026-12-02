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
    /// termdown's handler is there once, in an `ExitPlanMode` entry, and runs this termdown. Its timeout and any other
    /// fields are the user's to change.
    case current
    /// termdown's handler is there but runs another termdown, sits in an entry for other tools, or is there twice.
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
    let current =
      ours.count == 1 && ours[0]["command"]?.stringValue == command(termdown: termdown)
      && entry?["matcher"] == .string(matcher)
    return current ? .current : .outdated
  }

  /// Whether termdown's handler is there but runs another termdown: the one change `termdown setup` makes for you.
  public static func runsAnotherTermdown(_ text: String?, termdown: String, path: String = "settings.json") -> Bool {
    guard let settings = try? settings(text, path: path), let list = settings["hooks"]?[event]?.arrayValues else {
      return false
    }
    let ours = list.flatMap { $0["hooks"]?.arrayValues ?? [] }.filter(isOurs)
    return !ours.isEmpty && !ours.contains { $0["command"]?.stringValue == command(termdown: termdown) }
  }

  // MARK: Changing

  /// `previous` running this termdown: its own timeout and other fields stay, and a missing timeout gets termdown's.
  static func refreshed(_ previous: OrderedJSON?, termdown: String) -> OrderedJSON {
    guard var handler = previous, handler.objectMembers != nil else { return self.handler(termdown: termdown) }
    handler["command"] = .string(command(termdown: termdown))
    if handler["type"] == nil { handler["type"] = .string("command") }
    if handler["timeout"] == nil { handler["timeout"] = .number(String(timeout)) }
    return handler
  }

  /// The settings with termdown's handler in them once, in an `ExitPlanMode` entry. An earlier handler is refreshed in
  /// place, keeping its own timeout and fields, unless it shares an entry with handlers for other tools: then it moves
  /// to an entry of its own, so their matcher stays as it was. Everything else stays as it was. Nil when the handler is
  /// already current, so a file is never rewritten just to reformat it.
  public static func installing(into text: String?, termdown: String, path: String = "settings.json") throws -> String?
  {
    var settings = try settings(text, path: path)
    if state(of: text, termdown: termdown, path: path) == .current { return nil }
    var hooks = settings["hooks"] ?? .object([])
    guard hooks.objectMembers != nil else { throw ShapeError(path: path, what: "\"hooks\" is not an object") }
    var list = hooks[event] ?? .array([])
    guard var entries = list.arrayValues else { throw ShapeError(path: path, what: "\"hooks.\(event)\" is not a list") }
    var previous: OrderedJSON?
    var placed = false
    var emptied: Set<Int> = []
    for index in entries.indices {
      guard var handlers = entries[index]["hooks"]?.arrayValues, let first = handlers.firstIndex(where: isOurs) else {
        continue
      }
      if previous == nil { previous = handlers[first] }
      let onlyOurs = handlers.allSatisfy(isOurs)
      if !placed && (entries[index]["matcher"] == .string(matcher) || onlyOurs) {
        handlers[first] = refreshed(handlers[first], termdown: termdown)
        handlers = handlers.enumerated().filter { $0.offset == first || !isOurs($0.element) }.map(\.element)
        entries[index]["matcher"] = .string(matcher)
        placed = true
      } else {
        handlers.removeAll(where: isOurs)
        if handlers.isEmpty { emptied.insert(index) }
      }
      entries[index]["hooks"] = .array(handlers)
    }
    entries = entries.enumerated().filter { !emptied.contains($0.offset) }.map(\.element)
    if !placed {
      let fresh = refreshed(previous, termdown: termdown)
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

  /// The file `url` names, through any chain of symlinks, dangling ones included: a link to a file not made yet names
  /// that file, so writing it fills in the link's target instead of replacing the link.
  public static func target(of url: URL) -> URL {
    var current = url.standardizedFileURL
    for _ in 0..<32 {
      guard let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: current.path) else { break }
      current =
        destination.hasPrefix("/")
        ? URL(fileURLWithPath: destination).standardizedFileURL
        : current.deletingLastPathComponent().appendingPathComponent(destination).standardizedFileURL
    }
    return current
  }

  public static func read(_ url: URL) throws -> String? {
    do {
      return try String(contentsOf: target(of: url), encoding: .utf8)
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return nil
    }
  }

  /// The settings file changed while termdown was changing it, so termdown wrote nothing.
  public struct ChangedMeanwhile: Error, Equatable, CustomStringConvertible {
    public let path: String
    public var description: String { "\(path) kept changing while termdown was writing it, so nothing was written" }
  }

  /// Writes `text` over the settings file through any symlink, keeping its permissions, by renaming a finished copy into
  /// place so Claude Code never reads half a file. The copy is private while it is written. With `expecting`, the file
  /// must still read as that (nil: not there) just before the rename, or nothing is written and `ChangedMeanwhile` is
  /// thrown.
  public static func write(_ text: String, to configured: URL, expecting: String?? = .none) throws {
    let url = target(of: configured)
    let directory = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let candidate = directory.appendingPathComponent(".\(url.lastPathComponent).termdown-\(UUID().uuidString)")
    var info = stat()
    let mode: mode_t = stat(url.path, &info) == 0 ? info.st_mode & 0o7777 : 0o600
    let descriptor = open(candidate.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
    guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    do {
      try handle.write(contentsOf: Data(text.utf8))
      guard fchmod(descriptor, mode) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
      try handle.close()
      if case .some(let expected) = expecting, try read(url) != expected {
        throw ChangedMeanwhile(path: configured.path)
      }
      guard rename(candidate.path, url.path) == 0 else {
        throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
      }
    } catch {
      try? FileManager.default.removeItem(at: candidate)
      throw error
    }
  }

  static let attempts = 3

  /// Reads the file, changes it with `change` and writes the result, as long as nothing else changed the file in
  /// between. If something did, it starts again from the new contents, a few times at most, then gives up without
  /// writing. True when the file changed.
  static func update(
    _ url: URL, beforeWriting: () -> Void = {}, _ change: (String?) throws -> String?
  ) throws -> Bool {
    for _ in 0..<attempts {
      let original = try read(url)
      guard let updated = try change(original) else { return false }
      beforeWriting()
      do {
        try write(updated, to: url, expecting: .some(original))
        return true
      } catch is ChangedMeanwhile {
        continue
      }
    }
    throw ChangedMeanwhile(path: url.path)
  }

  /// Installs into the file at `url`. True when the file changed.
  @discardableResult
  public static func install(at url: URL, termdown: String) throws -> Bool {
    try update(url) { try installing(into: $0, termdown: termdown, path: url.path) }
  }

  /// Removes from the file at `url`. True when the file changed.
  @discardableResult
  public static func remove(at url: URL) throws -> Bool {
    try update(url) { try removing(from: $0, path: url.path) }
  }
}
