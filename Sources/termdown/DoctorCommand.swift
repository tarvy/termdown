import Foundation
import TermDownCore
import TermDownMermaid
import TermDownRender

enum DoctorCommand {
  static func run() -> Never {
    let paths = currentPaths()
    let registry = SystemHandlerRegistry()
    let config = try? ConfigStore.load(paths)
    var allPassed = true

    func report(_ passed: Bool, _ message: String) {
      if !passed { allPassed = false }
      print("\(passed ? "ok  " : "FAIL") \(message)")
    }

    let rex = config?.rexPath ?? locateExecutable("rex")
    if let rex, FileManager.default.isExecutableFile(atPath: rex) {
      let result = try? ProcessRunner().run(rex, ["whoami", "--json"])
      report(result?.status == 0, "rex at \(rex) responds to whoami")
    } else {
      report(false, "rex executable not found")
    }

    let installed = FileManager.default.fileExists(atPath: paths.installedApp.path)
    report(installed, "app installed at \(paths.installedApp.path)")
    let registered = applicationURLs(forBundleID: HandlerIdentity.bundleID)
    report(!registered.isEmpty, "app registered with Launch Services")

    for type in markdownContentTypes() {
      let handler = registry.defaultHandler(for: type)
      report(
        handler == HandlerIdentity.bundleID, "default handler for \(type) is \(handler ?? "none")")
    }

    let previous = config?.previousHandlers ?? [:]
    report(!previous.isEmpty, "previous handlers recorded")
    for (type, bundleID) in previous.sorted(by: { $0.key < $1.key }) {
      let resolvable = !applicationURLs(forBundleID: bundleID).isEmpty
      report(resolvable, "previous handler \(bundleID) for \(type) is installed")
    }

    let highlight = SyntaxHighlighter.locateScript()
    report(
      highlight != nil,
      "\(SyntaxHighlighter.bundleName) \(highlight.map { "at \($0.deletingLastPathComponent().path)" } ?? "not found")")
    let mermaid = MermaidRenderer.locatePage()
    report(
      mermaid != nil,
      "\(MermaidRenderer.bundleName) \(mermaid.map { "at \($0.deletingLastPathComponent().deletingLastPathComponent().path)" } ?? "not found")"
    )

    let settings = SettingsStore.load(paths)
    let editorLines = EditorDoctor.lines(
      settings: settings, resolution: systemEditorResolver(settings: settings).resolve(),
      neovimVersion: { NeovimVersion.probe(executable: $0, runner: ProcessRunner()) })
    for line in editorLines {
      switch line.level {
      case .ok: report(true, line.text)
      case .fail: report(false, line.text)
      case .info: print("info \(line.text)")
      }
    }

    let dead = RemotePreviewRecord.loadAll(in: paths.remoteRecordsDirectory).filter { !$0.isAlive }
    let remote = RemoteDoctor.report(
      records: dead, cache: RexServerCache.load(paths.serverCache),
      forward: { forwardListing($0, rex: rex) }, isRunning: RemotePreviewRecord.isRunning)
    for record in remote.finished {
      record.discard(in: paths.remoteRecordsDirectory, mirrorRoot: paths.mirrorRoot)
    }
    for line in remote.lines {
      switch line.level {
      case .ok: report(true, line.text)
      case .fail: report(false, line.text)
      case .info: print("info \(line.text)")
      }
    }

    for line in agentStatusLines(AgentSkills(home: paths.home).status()) {
      print("info \(line)")
    }

    exit(allPassed ? 0 : 1)
  }

  /// Asks the record's host what it lists for the record's forward. Read-only: `forward ls` changes nothing.
  private static func forwardListing(_ record: RemotePreviewRecord, rex: String?) -> RexForward.Listing {
    guard let forward = record.forward, let session = forward.session else { return .gone }
    guard let rex,
      let result = try? ProcessRunner().run(
        rex, ["-S", record.server, "--timeout", "3s", "forward", "ls", "-s", session, "--json"], timeout: 6)
    else { return .noAnswer }
    return RexForward.listing(
      status: result.status, stdout: result.stdout, stderr: result.stderr, remotePort: forward.port,
      localPort: forward.localPort)
  }
}
