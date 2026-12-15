import AppKit
import Darwin
import TermDownCore
import TermDownDisplay
import TermDownHost
import TermDownInteraction
import TermDownMermaid
import TermDownRender

@MainActor
enum ViewCommand {
  private static var retained: [AnyObject] = []

  static func run(_ arguments: ViewArguments) async -> Never {
    let url = URL(fileURLWithPath: arguments.file).standardizedFileURL
    if DocumentKind(url: url) == .html { await HTMLViewCommand.run(arguments, url: url) }
    guard isatty(STDIN_FILENO) == 1, isatty(STDOUT_FILENO) == 1 else {
      fail("termdown view must run in a terminal", status: 1)
    }
    guard let size = Terminal.size() else { fail("could not read the terminal size", status: 1) }

    let paths = SupportPaths(home: FileManager.default.homeDirectoryForCurrentUser)
    let rexPath = (try? ConfigStore.load(paths))?.rexPath ?? locateExecutable("rex")
    let remote = arguments.remote
    let status = ViewerStatus(
      file: url, opener: arguments.origin.opener, remoteHost: remote?.host, remotePath: remote?.path)
    let control = ViewerControl()
    let server = startControlSocket(control, status: status, paths: paths)
    if let server { retained.append(server) }
    let log = ViewerLog(url: paths.viewerLog)
    let application = NSApplication.shared
    application.setActivationPolicy(.prohibited)
    Terminal.installRestoreHandlers()
    guard Terminal.enterViewerMode() else { fail("could not configure the terminal", status: 1) }

    let source = arguments.origin.themeSourceBlock
    let resolved = Terminal.resolveTheme(themeSourceBlock: source)
    Terminal.write(TerminalSequences.enableViewerModes + TerminalSequences.queryInBandResizeReports)
    logTheme(resolved.theme, timedOut: resolved.queryTimedOut, log: log)
    Terminal.crossCheckTheme(resolved.theme, themeSourceBlock: source) { log.write($0) }

    var trace: (@Sendable (String) -> Void)?
    if ProcessInfo.processInfo.environment["TERMDOWN_TRACE"] == "1" { trace = { log.write("trace " + $0) } }
    let gate = GatedTerminalOutput(FileDescriptorOutput())
    let stagers = FrameStaging.preferred()
    if let problem = FrameStaging.overrideProblem(environment: ProcessInfo.processInfo.environment) {
      log.write("display: \(problem)")
    }
    let media = ([stagers.primary] + stagers.fallbacks).map(\.name)
    log.write("display: frames go by \(media.joined(separator: ", then "))")
    // Built once: it loads the config and searches PATH for rex, and it is used on every theme check.
    nonisolated(unsafe) let resolver = Terminal.themeResolver()
    let services = HostServices(
      output: gate, stagers: stagers,
      environment: InteractionEnvironment(
        openURL: { NSWorkspace.shared.open($0) },
        appLinks: { AppLinks.system(SettingsStore.load(paths).linkSchemes) }),
      highlighter: SyntaxHighlighter(), mermaid: MermaidRenderer(),
      resolveTheme: { resolver.resolve(inBand: $0, sourceBlock: source) },
      crossCheck: { $0.note(for: resolver.crossCheck($0, sourceBlock: source)) },
      log: { log.write($0) },
      trace: trace,
      screenScale: NSScreen.main?.backingScaleFactor,
      reduceMotion: { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion })
    let host = ViewerHost(
      size: size, theme: resolved.theme, themeQueryTimedOut: resolved.queryTimedOut, services: services)
    host.remote = remote
    host.paneTarget = PaneNudge.Target(environment: ProcessInfo.processInfo.environment, rexPath: rexPath)
    host.onQuit = { quit(host) }
    host.onRestart = { restart(host) }
    Terminal.onRestartSignal = { host.flushEdits(); restart(host) }
    Terminal.installRestartHandler()
    let workspaceFolders = IDEBridge.workspaceFolders(
      file: url, openerDirectory: openerDirectory(arguments.origin.opener, environment: ProcessInfo.processInfo.environment, paths: paths),
      launchDirectory: FileManager.default.currentDirectoryPath)
    host.workspaceFolders = workspaceFolders
    let settings = SettingsStore.load(paths)
    host.agentCommand = settings.agent
    host.reviewStyleSetting = { SettingsStore.load(paths).reviewStyle }
    host.onDocumentShown = { status.show($0) }
    host.setEditMode(settings.editMode)
    // A file mirrored from another host has no local editor, agents or IDE bridge: the interaction gates those.
    var ide: IDEBridge?
    var editor: EditorCoordinator?
    if remote == nil {
      let rexEnvironment = ProcessInfo.processInfo.environment
      let bridge = IDEBridge(
        workspaceFolders: workspaceFolders, file: url, pairing: settings.agentPairing,
        rex: IDEBridge.RexPlacement(
          session: rexEnvironment["REX_SESSION"], block: rexEnvironment["REX_BLOCK"], opener: arguments.origin.opener),
        log: { log.write($0) })
      bridge.onAgentsChanged = {
        MainActor.assumeIsolated {
          let agents = bridge.agentState().agents
          status.connectedAgents(agents.compactMap(\.block), pids: agents.compactMap(\.pid))
          host.agentsChanged()
        }
      }
      host.ide = bridge
      bridge.start()
      ide = bridge
      let coordinator = EditorCoordinator(
        context: EditorContext(
          paths: paths, rexPath: rexPath,
          session: rexEnvironment["REX_SESSION"], block: rexEnvironment["REX_BLOCK"], previewSocket: server?.path,
          ownEnvironment: rexEnvironment, opener: arguments.origin.opener),
        system: EditorSystem(log: { log.write($0) }))
      bridge.setPaneLocator { coordinator.locatePane($0) }
      host.attachEditor(coordinator)
      control.onEditorMessage = { host.receiveEditor($0) }
      control.onLiveFollow = { coordinator.liveFollow(token: $0, file: $1) }
      editor = coordinator
    } else if let remote {
      log.write("remote: previewing \(remote.host):\(remote.path)")
    }
    Terminal.beforeExit = {
      host.flushEdits()
      host.clearProgramStatus()
      ide?.stop()
    }
    host.start(file: url, windowSize: size)
    if let notice = arguments.notice { host.showNotice(notice) }
    // Asked after the first frame, since rex can take a while to say. Another machine's Rex app holds the pane's theme,
    // so the terminal is followed from then on, asking every few seconds.
    Terminal.paneDisplay.detectInBackground { display in
      guard display == .elsewhere else { return }
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          log.write("theme: another machine's Rex app shows this pane; following the terminal's colors")
          host.followTerminalTheme(every: 2)
          host.themeChanged()
        }
      }
    }
    control.attach(host)
    let input = startInput(host)
    retained.append(input)
    let handoff = HandoffController(
      host: host, control: control, gate: gate, terminal: Handoff(input: input, inputQueue: inputQueue))
    retained.append(handoff)
    editor?.onHandoff = { handoff.start($0, statuses: $1) }
    retained.append(startResizeSignal(host))
    let themeWatch = ThemeWatchService(paths: paths, ownSocket: server?.path)
    themeWatch.onLocalChange = { host.themeChanged() }
    themeWatch.start()
    retained.append(themeWatch)

    RunLoop.main.perform {
      MainActor.assumeIsolated {
        application.run()
        quit(host)
      }
    }
    await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in }
    exit(0)
  }

  /// The working directory of the pane that opened this preview (where Claude Code runs), asked of Rex.
  static func openerDirectory(_ opener: String?, environment: [String: String], paths: SupportPaths) -> String? {
    guard let opener, !opener.isEmpty, let session = environment["REX_SESSION"],
      let rex = (try? ConfigStore.load(paths))?.rexPath ?? locateExecutable("rex")
    else { return nil }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: rex)
    process.arguments = ["block", "call", "pwd", "{}", "-s", session, "-b", opener, "--timeout", "2s"]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    guard (try? process.run()) != nil else { return nil }
    process.waitUntilExit()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    guard let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let pwd = body["pwd"] as? String,
      let url = URL(string: pwd), !url.path.isEmpty
    else { return nil }
    return url.path
  }

  /// Replaces this process with the same command line, so the pane keeps its place and the new binary loads.
  static func restart(_ host: ViewerHost) -> Never {
    for case let server as ViewerSocketServer in retained { server.close() }
    for case let watch as ThemeWatchService in retained { watch.stop() }
    host.shutdown()
    Terminal.restore()
    let path = ownExecutable().path
    var argv: [UnsafeMutablePointer<CChar>?] = CommandLine.arguments.map { strdup($0) }
    argv[0] = strdup(path)
    argv.append(nil)
    execv(path, argv)
    exit(0)
  }

  static func quit(_ host: ViewerHost) -> Never {
    for case let server as ViewerSocketServer in retained { server.close() }
    for case let watch as ThemeWatchService in retained { watch.stop() }
    host.shutdown()
    Terminal.restore()
    exit(0)
  }

  private static func logTheme(_ theme: ResolvedTheme, timedOut: Bool, log: ViewerLog) {
    log.write("theme: \(theme.source)")
    if timedOut { log.write("theme: the terminal did not answer the color query in time") }
    if theme.colors.background == nil || theme.colors.foreground == nil {
      log.write("theme: no page colors from Rex or the terminal; using the built-in fallback")
    }
  }

  nonisolated private static let inputQueue = DispatchQueue(label: "termdown.stdin", qos: .userInteractive)

  nonisolated private static func startInput(_ host: ViewerHost) -> DispatchSourceRead {
    let input = DispatchSource.makeReadSource(fileDescriptor: STDIN_FILENO, queue: inputQueue)
    input.setEventHandler {
      var buffer = [UInt8](repeating: 0, count: 16_384)
      let count = read(STDIN_FILENO, &buffer, buffer.count)
      if count < 0, errno == EINTR || errno == EAGAIN { return }
      let bytes = count > 0 ? Array(buffer[0..<count]) : nil
      if bytes == nil { input.cancel() }
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          if let bytes { host.receive(bytes) } else { quit(host) }
        }
      }
    }
    input.resume()
    return input
  }

  private static func startResizeSignal(_ host: ViewerHost) -> DispatchSourceSignal {
    signal(SIGWINCH, SIG_IGN)
    let resize = DispatchSource.makeSignalSource(signal: SIGWINCH, queue: .main)
    resize.setEventHandler {
      MainActor.assumeIsolated {
        if let size = Terminal.size() { host.windowChanged(size) }
      }
    }
    resize.resume()
    return resize
  }

  private static func startControlSocket(
    _ control: ViewerControl, status: ViewerStatus, paths: SupportPaths
  ) -> ViewerSocketServer? {
    guard let block = ProcessInfo.processInfo.environment["REX_BLOCK"], !block.isEmpty else { return nil }
    return try? control.listen(
      on: paths.viewerSocket(block: block), status: status, buffersDirectory: paths.buffersDirectory)
  }
}
