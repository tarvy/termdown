import Foundation
import TermDownCore

func locateExecutable(_ name: String) -> String? {
  let directories = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":")
  return directories.map { "\($0)/\(name)" }.first {
    FileManager.default.isExecutableFile(atPath: $0)
  }
}

func ownExecutable() -> URL {
  Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
}

func currentPaths() -> SupportPaths {
  SupportPaths(home: FileManager.default.homeDirectoryForCurrentUser)
}

func systemInstaller() -> Installer {
  Installer(
    paths: currentPaths(), registry: SystemHandlerRegistry(), types: markdownContentTypes(),
    notify: { FileHandle.standardError.write(Data(($0 + "\n").utf8)) })
}

enum SetupCommand {
  static func setup() async -> Never {
    guard let rex = locateExecutable("rex") else { fail("rex not found in PATH", status: 1) }
    guard
      let bundled = bundledAppCandidates(executable: ownExecutable()).first(where: {
        FileManager.default.fileExists(atPath: $0.path)
      })
    else { fail("TermDown.app not found next to termdown", status: 1) }
    do {
      try await systemInstaller().install(
        bundledApp: bundled, rexPath: rex, termdownPath: ownExecutable().path)
    } catch let error as HandlerTimeoutError {
      fail("setup failed: \(error). Approve the macOS prompt, then rerun termdown setup.", status: 1)
    } catch {
      fail("setup failed: \(error)", status: 1)
    }
    print("termdown is now the default Markdown handler. Run termdown doctor to verify.")
    updateFindBinding(rex: rex, install: true)
    print(
      EditorSetup.apply(
        paths: currentPaths(), ownEnvironment: ProcessInfo.processInfo.environment,
        isExecutable: { FileManager.default.isExecutableFile(atPath: $0) }))
    AgentsCommand.offerInstall()
    HookCommand.offerInstall()
    exit(0)
  }

  static func uninstall() async -> Never {
    AgentsCommand.removeQuietly()
    HookCommand.removeQuietly()
    let rex = (try? ConfigStore.load(currentPaths()))?.rexPath ?? locateExecutable("rex")
    do {
      let failures = try await uninstallThenRemoveFindBinding(
        restore: { try await systemInstaller().uninstall() },
        removeFindBinding: { updateFindBinding(rex: rex, install: false) })
      for failure in failures { FileHandle.standardError.write(Data((failure + "\n").utf8)) }
      if failures.isEmpty {
        print("termdown removed and previous handlers restored.")
        exit(0)
      }
      FileHandle.standardError.write(
        Data("uninstall incomplete; the app and config were kept so you can retry.\n".utf8))
      exit(1)
    } catch {
      fail("uninstall failed: \(error)", status: 1)
    }
  }

  static func updateFindBinding(rex: String?, install: Bool) {
    let config = RexFindBinding.configFile(
      environment: ProcessInfo.processInfo.environment, home: FileManager.default.homeDirectoryForCurrentUser)
    let editor = RexFindBinding.Editor(rexPath: rex)
    do {
      let changed = install ? try editor.install(at: config) : try editor.remove(at: config)
      guard changed else { return }
      if let rex { _ = try? ProcessRunner(timeout: 10).run(rex, ["config", "reload", "--autostart=false"]) }
      print(
        install
          ? "Cmd-F in termdown panes now opens termdown's find (\(config.path))."
          : "Removed the termdown Cmd-F binding from \(config.path).")
    } catch {
      FileHandle.standardError.write(
        Data("Left \(config.path) unchanged because \(error). Cmd-F was not \(install ? "set up" : "removed").\n".utf8))
    }
  }
}
