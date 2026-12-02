import AppKit
import Foundation

public protocol PreferenceReading {
  func value(forKey key: String, domain: String) -> Any?
  /// Several values of one domain, read together. Keys without a value are left out.
  func values(forKeys keys: [String], domain: String) -> [String: Any]
}

extension PreferenceReading {
  public func values(forKeys keys: [String], domain: String) -> [String: Any] {
    var values: [String: Any] = [:]
    for key in keys { values[key] = value(forKey: key, domain: domain) }
    return values
  }
}

public struct RunningApplication: Equatable, Sendable {
  public var pid: Int32
  public var bundleURL: URL

  public init(pid: Int32, bundleURL: URL) {
    self.pid = pid
    self.bundleURL = bundleURL
  }
}

public protocol ThemeFileAccessing {
  func runningApplications(bundleID: String) -> [RunningApplication]
  func installedApplicationURL(bundleID: String) -> URL?
  func contents(of url: URL) -> Data?
}

public struct SystemPreferenceReader: PreferenceReading {
  public init() {}

  public func value(forKey key: String, domain: String) -> Any? {
    CFPreferencesAppSynchronize(domain as CFString)
    return CFPreferencesCopyAppValue(key as CFString, domain as CFString)
  }

  /// Asks cfprefsd for the domain's current values once, then reads each key.
  public func values(forKeys keys: [String], domain: String) -> [String: Any] {
    CFPreferencesAppSynchronize(domain as CFString)
    var values: [String: Any] = [:]
    for key in keys { values[key] = CFPreferencesCopyAppValue(key as CFString, domain as CFString) }
    return values
  }
}

public struct SystemThemeFileAccess: ThemeFileAccessing {
  public init() {}

  public func runningApplications(bundleID: String) -> [RunningApplication] {
    NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).compactMap { app in
      app.bundleURL.map { RunningApplication(pid: app.processIdentifier, bundleURL: $0) }
    }
  }

  public func installedApplicationURL(bundleID: String) -> URL? {
    NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
  }

  public func contents(of url: URL) -> Data? {
    try? Data(contentsOf: url)
  }
}

public struct RexTheme: Equatable, Sendable {
  public var id: String
  public var appearance: ColorScheme?
  public var background: RGB
  public var foreground: RGB
  public var cursor: RGB?
  public var selectionBackground: RGB?
  public var ansi: [RGB]

  init?(_ entry: [String: Any]) {
    guard let id = entry["id"] as? String else { return nil }
    let source = entry["source"] as? [String: Any] ?? entry
    guard let background = (source["background"] as? String).flatMap(parseHexColor),
      let foreground = (source["foreground"] as? String).flatMap(parseHexColor)
    else {
      guard let stored = RexTheme(id: id, appearance: entry["appearance"], palette: entry["palette"]) else {
        return nil
      }
      self = stored
      return
    }
    let ansiStrings: [String?]
    if let list = source["ansi"] as? [Any] {
      ansiStrings = list.map { $0 as? String }
    } else if let map = source["ansi"] as? [String: Any] {
      ansiStrings = (0..<TerminalColorSet.paletteSize).map { map[String($0)] as? String }
    } else {
      return nil
    }
    let ansi = ansiStrings.prefix(TerminalColorSet.paletteSize).compactMap { $0.flatMap(parseHexColor) }
    guard ansi.count == TerminalColorSet.paletteSize else { return nil }
    self.id = id
    appearance =
      switch entry["appearance"] as? String {
      case "dark": .dark
      case "light": .light
      default: nil
      }
    self.background = background
    self.foreground = foreground
    cursor = (source["cursor"] as? String).flatMap(parseHexColor)
    selectionBackground = (source["selectionBackground"] as? String).flatMap(parseHexColor)
    self.ansi = ansi
  }

  /// A theme made or imported in Rex, saved with `{red, green, blue, colorSpace}` colors under `palette` and hand-picked
  /// ANSI colors under `paletteOverrides`.
  private init?(id: String, appearance: Any?, palette: Any?) {
    guard let palette = palette as? [String: Any],
      let background = parseStoredColor(palette["background"]),
      let foreground = parseStoredColor(palette["foreground"]),
      let list = palette["ansi"] as? [Any], list.count >= TerminalColorSet.paletteSize
    else { return nil }
    let overrides = palette["paletteOverrides"] as? [String: Any] ?? [:]
    let ansi = (0..<TerminalColorSet.paletteSize).compactMap {
      parseStoredColor(overrides[String($0)]) ?? parseStoredColor(list[$0])
    }
    guard ansi.count == TerminalColorSet.paletteSize else { return nil }
    self.id = id
    self.appearance =
      switch appearance as? String {
      case "dark": .dark
      case "light": .light
      default: nil
      }
    self.background = background
    self.foreground = foreground
    cursor = parseStoredColor(palette["cursor"])
    selectionBackground = parseStoredColor(palette["selectionBackground"])
    self.ansi = ansi
  }
}

/// A color Rex stored as 0–1 channels in sRGB or Display P3, or as hex text. Display P3 is converted to sRGB.
public func parseStoredColor(_ value: Any?) -> RGB? {
  if let text = value as? String { return parseHexColor(text) }
  guard let color = value as? [String: Any],
    let red = (color["red"] as? NSNumber)?.doubleValue,
    let green = (color["green"] as? NSNumber)?.doubleValue,
    let blue = (color["blue"] as? NSNumber)?.doubleValue
  else { return nil }
  let space = (color["colorSpace"] as? String)?.lowercased() ?? ""
  let rgb = space.contains("p3") ? displayP3ToSRGB(red, green, blue) : (red, green, blue)
  func byte(_ channel: Double) -> UInt32 { UInt32((min(max(channel, 0), 1) * 255).rounded()) }
  return RGB(hex: byte(rgb.0) << 16 | byte(rgb.1) << 8 | byte(rgb.2))
}

/// Display P3 to sRGB. Both use the sRGB transfer curve, so this decodes, converts the primaries and encodes again.
/// Colors outside sRGB are clipped.
func displayP3ToSRGB(_ red: Double, _ green: Double, _ blue: Double) -> (Double, Double, Double) {
  func decode(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
  func encode(_ c: Double) -> Double {
    let c = min(max(c, 0), 1)
    return c <= 0.003_130_8 ? c * 12.92 : 1.055 * pow(c, 1 / 2.4) - 0.055
  }
  let (r, g, b) = (decode(red), decode(green), decode(blue))
  return (
    encode(1.224_940_2 * r - 0.224_940_4 * g),
    encode(-0.042_056_9 * r + 1.042_057_1 * g),
    encode(-0.019_637_6 * r - 0.078_636_1 * g + 1.098_273_5 * b)
  )
}

public func parseHexColor(_ text: String) -> RGB? {
  var digits = Substring(text.trimmingCharacters(in: .whitespaces))
  if digits.hasPrefix("#") { digits = digits.dropFirst() }
  if digits.count == 3 { digits = Substring(digits.flatMap { [$0, $0] }) }
  guard digits.count == 6, let value = UInt32(digits, radix: 16) else { return nil }
  return RGB(hex: value)
}

public func parseRexThemes(_ value: Any?) -> [RexTheme] {
  var object = value
  if let string = object as? String { object = Data(string.utf8) }
  if let data = object as? Data { object = try? JSONSerialization.jsonObject(with: data) }
  if let wrapper = object as? [String: Any] {
    object = wrapper["themes"] ?? Array(wrapper.values)
  }
  return (object as? [Any] ?? []).compactMap { ($0 as? [String: Any]).flatMap(RexTheme.init) }
}

public struct ResolvedTheme: Equatable, Sendable {
  public enum Source: Equatable, Sendable {
    case rexTheme(String)
    case rexPaletteMatch(String)
    /// The first theme with the appearance Rex is set to, when the setting names no theme that can be found.
    case rexAppearanceDefault(String)
    case rexPalette
    case terminalQuery
  }

  public enum CrossCheck: Equatable, Sendable {
    case confirmed(block: String)
    case mismatch(block: String)
    case skipped
  }

  public var colors: TerminalColorSet
  public var source: Source
  public var themePalette: [RGB]?

  public init(colors: TerminalColorSet, source: Source, themePalette: [RGB]? = nil) {
    self.colors = colors
    self.source = source
    self.themePalette = themePalette
  }

  public var palette: RenderPalette { RenderPalette(colors: colors) }

  public func note(for check: CrossCheck) -> String? {
    guard case .rexTheme(let id) = source, case .mismatch(let block) = check else { return nil }
    return "theme \(id) does not match the palette of \(block); using the theme colors"
  }
}

public struct ThemeResolver {
  public static let rexBundleIDs = ["com.superlogical.rex"]
  public static let preferencesDomain = "com.superlogical.rex"
  /// The Rex settings the theme is resolved from, which are watched for changes.
  public static let themePreferenceKeys = [
    "Workspace.appearance", "Workspace.lightThemeID", "Workspace.darkThemeID", "Workspace.customThemes",
    "Workspace.terminalUseThemePalette", "Workspace.terminalSelectionBackground",
  ]
  static let themesPath = "Contents/Resources/SuperUI_SuperDesignTokens.bundle/Contents/Resources/themes.json"
  static let shellNames: Set<String> = ["zsh", "bash", "fish", "sh", "dash", "ksh", "tcsh", "csh", "nu", "xonsh"]
  static let maximumShellProbes = 8

  public var runner: ProcessRunning
  public var preferences: PreferenceReading
  public var files: ThemeFileAccessing
  public var rexPath: String?
  public var environment: [String: String]
  public var budget: TimeInterval = 0.3
  public var crossCheckBudget: TimeInterval = 2
  /// Which Rex app shows the pane. On this Mac, its settings choose light or dark, since until the app shows the pane
  /// the terminal answers with Rex's built-in defaults. Elsewhere, the terminal's answers are followed instead.
  public var paneDisplay: @Sendable () -> RexPaneDisplay = { .local }

  public init(
    runner: ProcessRunning, preferences: PreferenceReading, files: ThemeFileAccessing, rexPath: String?,
    environment: [String: String]
  ) {
    self.runner = runner
    self.preferences = preferences
    self.files = files
    self.rexPath = rexPath
    self.environment = environment
  }

  public func resolve(inBand: TerminalColorSet, sourceBlock: String?) -> ResolvedTheme {
    guard let session = environment["REX_SESSION"] else {
      return ResolvedTheme(colors: inBand, source: .terminalQuery)
    }
    guard paneDisplay() == .local else { return ResolvedTheme(colors: inBand, source: .terminalQuery) }
    let deadline = Date().addingTimeInterval(budget)
    let custom = customThemes()
    let builtIn = builtInThemes(deadline: deadline)
    let themes = custom + builtIn
    let scheme = preferredColorScheme()
    let themeID = preference(Self.themeIDKey(scheme)) as? String

    if let theme = themes.first(where: { $0.id == themeID }) {
      var resolved = ResolvedTheme(
        colors: colors(theme, scheme), source: .rexTheme(theme.id), themePalette: theme.ansi)
      if (preference("Workspace.terminalUseThemePalette") as? Bool) == false {
        let pane = sourceBlock.flatMap { apiPalette(session: session, block: $0, deadline: deadline) }
        let terminal = pane ?? inBand.palette
        resolved.colors.palette = zip(terminal, theme.ansi).map { $0 ?? $1 }
        resolved.themePalette = nil
      }
      if let selection = colorPreference(preference("Workspace.terminalSelectionBackground")) {
        resolved.colors.selectionBackground = selection
      }
      return resolved
    }

    // The pane's light or dark answer is Rex's default until an app shows the pane, so it never picks the theme here.
    let paneBlock = sourceBlock ?? shellBlock(session: session, deadline: deadline)
    let pane = paneBlock.flatMap { apiPalette(session: session, block: $0, deadline: deadline) }
    let sameAppearance = { (theme: RexTheme) in theme.appearance == nil || theme.appearance == scheme }
    if let pane, let theme = themes.first(where: { sameAppearance($0) && matches($0.ansi, pane) }) {
      return ResolvedTheme(colors: colors(theme, scheme), source: .rexPaletteMatch(theme.id))
    }
    if let theme = (builtIn + custom).first(where: { $0.appearance == scheme }) {
      return ResolvedTheme(colors: colors(theme, scheme), source: .rexAppearanceDefault(theme.id))
    }
    guard let pane else { return ResolvedTheme(colors: inBand, source: .terminalQuery) }
    var colors = inBand
    colors.palette = pane
    return ResolvedTheme(colors: colors, source: .rexPalette)
  }

  public func crossCheck(_ resolved: ResolvedTheme, sourceBlock: String?) -> ResolvedTheme.CrossCheck {
    guard case .rexTheme = resolved.source, let expected = resolved.themePalette,
      let session = environment["REX_SESSION"]
    else { return .skipped }
    let deadline = Date().addingTimeInterval(crossCheckBudget)
    guard let block = sourceBlock ?? shellBlock(session: session, deadline: deadline),
      let pane = apiPalette(session: session, block: block, deadline: deadline)
    else { return .skipped }
    return matches(expected, pane) ? .confirmed(block: block) : .mismatch(block: block)
  }

  static func themeIDKey(_ scheme: ColorScheme) -> String {
    scheme == .dark ? "Workspace.darkThemeID" : "Workspace.lightThemeID"
  }

  /// Light or dark as Rex's settings say: its own appearance setting, else the system's.
  func preferredColorScheme() -> ColorScheme {
    switch preference("Workspace.appearance") as? String {
    case "dark": return .dark
    case "light": return .light
    default:
      let style = preferences.value(forKey: "AppleInterfaceStyle", domain: kCFPreferencesAnyApplication as String)
      return (style as? String)?.lowercased() == "dark" ? .dark : .light
    }
  }

  func customThemes() -> [RexTheme] {
    parseRexThemes(preference("Workspace.customThemes"))
  }

  func builtInThemes(deadline: Date) -> [RexTheme] {
    guard let app = rexApplicationURL(deadline: deadline),
      let data = files.contents(of: app.appendingPathComponent(Self.themesPath))
    else { return [] }
    return parseRexThemes(data)
  }

  func rexApplicationURL(deadline: Date) -> URL? {
    let running = Self.rexBundleIDs.flatMap { files.runningApplications(bundleID: $0) }
    if running.count > 1, let pid = appClientPID(deadline: deadline),
      let match = running.first(where: { $0.pid == pid })
    {
      return match.bundleURL
    }
    if let first = running.first { return first.bundleURL }
    return Self.rexBundleIDs.lazy.compactMap { files.installedApplicationURL(bundleID: $0) }.first
  }

  func appClientPID(deadline: Date) -> Int32? {
    let clients = rexJSON(["client", "ls", "--json"], deadline: deadline)?["clients"] as? [[String: Any]]
    let app = clients?.first { ($0["info"] as? [String: Any])?["kind"] as? String == "app" }
    return ((app?["principal"] as? [String: Any])?["pid"] as? NSNumber)?.int32Value
  }

  func shellBlock(session: String, deadline: Date) -> String? {
    guard
      let list = rexJSON(["block", "ls", "-s", session, "--json"], deadline: deadline)?["blocks"] as? [[String: Any]]
    else { return nil }
    let candidates = list.compactMap { block -> String? in
      guard block["creator_name"] as? String == "com.superlogical.terminal",
        let id = block["block_id"] as? String, id != environment["REX_BLOCK"]
      else { return nil }
      return id
    }
    return candidates.prefix(Self.maximumShellProbes).first { id in
      let process = rexJSON(
        ["do", "com.superlogical.terminal.process", "-s", session, "-b", id, "--json"], deadline: deadline)
      let name = (process?["foreground"] as? [String: Any])?["name"] as? String
      return name.map { Self.shellNames.contains($0) } ?? false
    }
  }

  func apiPalette(session: String, block: String, deadline: Date) -> [RGB?]? {
    let arguments = [
      "do", "com.superlogical.terminal.format", "-s", session, "-b", block, "format=vt", "extra_palette=true",
      "max_bytes=8192", "--json",
    ]
    guard let content = rexJSON(arguments, deadline: deadline)?["content"] as? String else { return nil }
    var reader = TerminalColorReplyReader(expectsPalette: true)
    reader.feed(Array(content.utf8))
    return reader.colors.palette.contains(nil) ? nil : reader.colors.palette
  }

  private func preference(_ key: String) -> Any? {
    preferences.value(forKey: key, domain: Self.preferencesDomain)
  }

  private func colorPreference(_ value: Any?) -> RGB? {
    if let string = value as? String { return parseHexColor(string) }
    if let data = value as? Data {
      let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\" \n"))
      return parseHexColor(text)
    }
    return nil
  }

  private func rexJSON(_ arguments: [String], deadline: Date) -> [String: Any]? {
    let remaining = deadline.timeIntervalSinceNow
    guard let rexPath, remaining > 0, let result = try? runner.run(rexPath, arguments, timeout: remaining),
      result.status == 0
    else { return nil }
    return try? JSONSerialization.jsonObject(with: result.stdout) as? [String: Any]
  }

  private func matches(_ expected: [RGB], _ palette: [RGB?]) -> Bool {
    expected.count == palette.count && zip(expected, palette).allSatisfy { $0.description == $1?.description }
  }

  private func colors(_ theme: RexTheme, _ scheme: ColorScheme) -> TerminalColorSet {
    TerminalColorSet(
      foreground: theme.foreground, background: theme.background, palette: theme.ansi,
      colorScheme: theme.appearance ?? scheme, cursor: theme.cursor, selectionBackground: theme.selectionBackground)
  }
}

public struct ThemeRefreshScheduler: Equatable, Sendable {
  public enum Trigger: Equatable, Sendable {
    case colorScheme
    case reload
  }

  public static let debounce: TimeInterval = 0.1
  public static let maximumLateReplyWait: TimeInterval = 10

  public private(set) var inFlight = false
  public private(set) var dueAt: TimeInterval?
  private var pendingColorScheme = false
  private var awaitingLateReplySince: TimeInterval?

  public init() {}

  public var sendsColorSchemeQuery: Bool { awaitingLateReplySince == nil }

  public mutating func request(_ trigger: Trigger, now: TimeInterval) {
    if trigger == .colorScheme {
      if let since = awaitingLateReplySince {
        guard now - since >= Self.maximumLateReplyWait else { return }
        awaitingLateReplySince = nil
      }
      if inFlight {
        pendingColorScheme = true
        return
      }
    }
    dueAt = now + Self.debounce
  }

  public mutating func start(now: TimeInterval) -> Bool {
    guard !inFlight, let dueAt, now >= dueAt else { return false }
    self.dueAt = nil
    inFlight = true
    return true
  }

  public mutating func finish(now: TimeInterval, queryTimedOut: Bool) {
    inFlight = false
    if queryTimedOut {
      awaitingLateReplySince = now
    } else {
      awaitingLateReplySince = nil
      if pendingColorScheme { dueAt = now + Self.debounce }
    }
    pendingColorScheme = false
  }

  public mutating func queryTimedOut(at now: TimeInterval) {
    awaitingLateReplySince = now
  }

  public mutating func deviceAttributesReceived() {
    awaitingLateReplySince = nil
  }
}
