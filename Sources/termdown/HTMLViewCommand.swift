import AppKit
import Darwin
import TermDownCore
import TermDownDisplay
import TermDownHost
import TermDownInteraction

/// `termdown view` for an HTML page: the page is rendered by WebKit offscreen and drawn into the pane. It shares the
/// terminal setup, theme, display transport, agent connection and review store with the Markdown viewer.
@MainActor
enum HTMLViewCommand {
  private static var retained: [AnyObject] = []

  static func run(_ arguments: ViewArguments, url: URL) async -> Never {
    guard isatty(STDIN_FILENO) == 1, isatty(STDOUT_FILENO) == 1 else {
      fail("termdown view must run in a terminal", status: 1)
    }
    guard FileManager.default.isReadableFile(atPath: url.path) else {
      fail("cannot read \(url.path)", status: 1)
    }
    guard let size = Terminal.size() else { fail("could not read the terminal size", status: 1) }

    let paths = SupportPaths(home: FileManager.default.homeDirectoryForCurrentUser)
    let rexPath = (try? ConfigStore.load(paths))?.rexPath ?? locateExecutable("rex")
    let log = ViewerLog(url: paths.viewerLog)
    let application = NSApplication.shared
    application.setActivationPolicy(.prohibited)
    Terminal.installRestoreHandlers()
    guard Terminal.enterViewerMode() else { fail("could not configure the terminal", status: 1) }

    let themeSource = arguments.origin.themeSourceBlock
    let resolved = Terminal.resolveTheme(themeSourceBlock: themeSource)
    Terminal.write(TerminalSequences.enableViewerModes + TerminalSequences.queryInBandResizeReports)

    var trace: (@Sendable (String) -> Void)?
    if ProcessInfo.processInfo.environment["TERMDOWN_TRACE"] == "1" { trace = { log.write("trace " + $0) } }
    let services = HostServices(
      output: GatedTerminalOutput(FileDescriptorOutput()), stagers: FrameStaging.preferred(),
      environment: InteractionEnvironment(
        openURL: { NSWorkspace.shared.open($0) },
        appLinks: { AppLinks.system(SettingsStore.load(paths).linkSchemes) }),
      log: { log.write($0) }, trace: trace, screenScale: NSScreen.main?.backingScaleFactor)
    let host = HTMLViewerHost(size: size, theme: resolved.theme, file: url, services: services)
    host.onQuit = { quit(host) }
    host.onRestart = { restart(host) }
    Terminal.onRestartSignal = { restart(host) }
    Terminal.installRestartHandler()

    let environment = ProcessInfo.processInfo.environment
    let workspaceFolders = IDEBridge.workspaceFolders(
      file: url,
      openerDirectory: ViewCommand.openerDirectory(arguments.origin.opener, environment: environment, paths: paths),
      launchDirectory: FileManager.default.currentDirectoryPath)
    let settings = SettingsStore.load(paths)
    let ide = IDEBridge(
      workspaceFolders: workspaceFolders, file: url, pairing: settings.agentPairing,
      rex: IDEBridge.RexPlacement(
        session: environment["REX_SESSION"], block: environment["REX_BLOCK"], opener: arguments.origin.opener),
      log: { log.write($0) })
    host.ide = ide
    // Answers `termdown open` and `review` at once, so they never wait for this pane, which takes no other file.
    let status = ViewerStatus(file: url, opener: arguments.origin.opener)
    if let block = environment["REX_BLOCK"], !block.isEmpty,
      let server = try? ViewerSocketServer.pageViewer(socket: paths.viewerSocket(block: block), status: status)
    {
      retained.append(server)
    }
    ide.onAgentsChanged = {
      MainActor.assumeIsolated {
        let agents = ide.agentState().agents
        status.connectedAgents(agents.compactMap(\.block), pids: agents.compactMap(\.pid))
        host.agentsChanged()
      }
    }
    ide.start()
    Terminal.beforeExit = { ide.stop() }
    let editor = EditorCoordinator(
      context: EditorContext(
        paths: paths, rexPath: rexPath, session: environment["REX_SESSION"], block: environment["REX_BLOCK"],
        previewSocket: nil, ownEnvironment: environment, opener: arguments.origin.opener),
      system: EditorSystem(log: { log.write($0) }))
    ide.setPaneLocator { editor.locatePane($0) }
    host.editor = editor
    host.start(windowSize: size)
    retained.append(startInput(host))
    retained.append(startResizeSignal(host))

    RunLoop.main.perform {
      MainActor.assumeIsolated {
        application.run()
        quit(host)
      }
    }
    await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in }
    exit(0)
  }

  static func quit(_ host: HTMLViewerHost) -> Never {
    host.shutdown()
    Terminal.restore()
    exit(0)
  }

  /// Replaces this process with the same command line, so the pane keeps its place and the new binary loads.
  static func restart(_ host: HTMLViewerHost) -> Never {
    host.shutdown()
    Terminal.restore()
    let path = ownExecutable().path
    var argv: [UnsafeMutablePointer<CChar>?] = CommandLine.arguments.map { strdup($0) }
    argv[0] = strdup(path)
    argv.append(nil)
    execv(path, argv)
    exit(0)
  }

  nonisolated private static let inputQueue = DispatchQueue(label: "termdown.html.stdin", qos: .userInteractive)

  nonisolated private static func startInput(_ host: HTMLViewerHost) -> DispatchSourceRead {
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

  private static func startResizeSignal(_ host: HTMLViewerHost) -> DispatchSourceSignal {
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
}
