import Foundation
import XCTest

@testable import TermDownCore

final class RemoteHelperInstallTests: XCTestCase {
  private func fixture(_ name: String) throws -> Data {
    try Data(contentsOf: XCTUnwrap(Bundle.module.url(forResource: "Fixtures/remote/\(name)", withExtension: nil)))
  }

  private let server = RexServer(
    label: "build-host", endpoint: "https://build-host.example.net", instanceID: "i-1", hostID: nil,
    apiRevision: 23, isLocal: false)

  /// Applies `rex cp -r SRC :DEST` as revision 23 does, measured on a real host, to a local stand-in for the
  /// host's home directory: a DEST that exists as a directory gets SRC under SRC's own name (`x/.` counts as
  /// `x`), merged with what is there; a missing DEST with a trailing slash is an error; a missing DEST without
  /// one is created as a copy of SRC, if its parent exists. Modes are kept.
  final class SimulatedHost: @unchecked Sendable {
    let home: URL
    private let manager = FileManager.default

    init() throws {
      home = manager.temporaryDirectory.appendingPathComponent("termdown-test-home-\(UUID().uuidString)")
      try manager.createDirectory(at: home, withIntermediateDirectories: false)
    }

    deinit { try? FileManager.default.removeItem(at: home) }

    func copy(source: String, destination: String) -> (status: Int32, stderr: String) {
      guard destination.hasPrefix(":~/") || destination == ":~" else { return (1, "Error: unsupported test path") }
      let trailing = destination.hasSuffix("/")
      let relative = destination.dropFirst(3).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
      let target = relative.isEmpty ? home : home.appendingPathComponent(relative)
      var sourceURL = URL(fileURLWithPath: source)
      if sourceURL.lastPathComponent == "." { sourceURL.deleteLastPathComponent() }
      sourceURL = sourceURL.standardizedFileURL
      var isDirectory: ObjCBool = false
      let exists = manager.fileExists(atPath: target.path, isDirectory: &isDirectory)
      do {
        if exists && isDirectory.boolValue {
          try merge(sourceURL, into: target.appendingPathComponent(sourceURL.lastPathComponent))
        } else if exists || trailing {
          return (1, "Error: \(target.path): is not a directory")
        } else {
          let parent = target.deletingLastPathComponent()
          guard manager.fileExists(atPath: parent.path) else { return (1, "Error: not found: stat \(parent.path)") }
          try merge(sourceURL, into: target)
        }
      } catch { return (1, "Error: \(error)") }
      return (0, "")
    }

    private func merge(_ source: URL, into target: URL) throws {
      let mode = try manager.attributesOfItem(atPath: source.path)[.posixPermissions] as? Int ?? 0o755
      var isDirectory: ObjCBool = false
      manager.fileExists(atPath: source.path, isDirectory: &isDirectory)
      if isDirectory.boolValue {
        if !manager.fileExists(atPath: target.path) {
          try manager.createDirectory(
            at: target, withIntermediateDirectories: false, attributes: [.posixPermissions: mode])
        }
        for name in try manager.contentsOfDirectory(atPath: source.path) {
          try merge(source.appendingPathComponent(name), into: target.appendingPathComponent(name))
        }
      } else {
        try? manager.removeItem(at: target)
        try manager.copyItem(at: source, to: target)
        try manager.setAttributes([.posixPermissions: mode], ofItemAtPath: target.path)
      }
    }

    /// Every path under the home directory with its mode.
    func tree() throws -> [String: Int] {
      var result: [String: Int] = [:]
      for relative in try manager.subpathsOfDirectory(atPath: home.path) {
        result[relative] =
          try manager.attributesOfItem(atPath: home.appendingPathComponent(relative).path)[.posixPermissions] as? Int
      }
      return result
    }

    func contents(_ relative: String) throws -> String {
      try String(contentsOf: home.appendingPathComponent(relative), encoding: .utf8)
    }
  }

  private final class FakeRex: ProcessRunning, @unchecked Sendable {
    var listDir: Data
    var copyStatus: Int32 = 0
    var copyError = ""
    var calls: [[String]] = []
    var stagingPath: String?
    let host: SimulatedHost

    init(listDir: Data, host: SimulatedHost? = nil) throws {
      self.listDir = listDir
      self.host = try host ?? SimulatedHost()
    }

    func run(_ executable: String, _ arguments: [String], timeout: TimeInterval?) throws -> (
      status: Int32, stdout: Data, stderr: Data
    ) {
      calls.append(arguments)
      if arguments.contains("list_dir") { return (0, listDir, Data()) }
      if let index = arguments.firstIndex(of: "cp"), index + 3 < arguments.count {
        let source = arguments[index + 2]
        if let range = source.range(of: "/termdown-stage-") {
          let rest = source[range.upperBound...]
          stagingPath = String(source[..<range.upperBound]) + String(rest.prefix { $0 != "/" })
        }
        if copyStatus != 0 { return (copyStatus, Data(), Data(copyError.utf8)) }
        let result = host.copy(source: source, destination: arguments[index + 3])
        return (result.status, Data(), Data(result.stderr.utf8))
      }
      return (1, Data(), Data("no answer".utf8))
    }

    var copies: [[String]] { calls.filter { $0.contains("cp") } }
  }

  /// The fixture's one entry renamed to `name`.
  private func listing(entry name: String) throws -> Data {
    var object = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture("list-dir.json")) as? [String: Any])
    object["entries"] = [["name": name, "file": true]]
    return try JSONSerialization.data(withJSONObject: object)
  }

  func testLaunchGoesThroughTheLoginShellWithNoSecret() {
    let argv = RemoteHelper.launchCommand(
      mode: "relay", arguments: ["--id", "p1", "--port", "41234", "--file", "/h/a b.md"])
    XCTAssertEqual(argv.first, "sh")
    XCTAssertEqual(argv[3], "termdown-helper")
    XCTAssertEqual(argv[4], "relay")
    XCTAssertEqual(argv.last, "/h/a b.md")
    XCTAssertFalse(argv.joined().contains("token"))
    XCTAssertTrue(argv[2].contains("$HOME/.cache/termdown/\(RemoteHelper.fileName)"))
  }

  func testStagingSetsModes() throws {
    let token = String(repeating: "ab", count: 32)
    let staging = try RemoteHelper.stage(token: token, id: "p1", includeHelper: true)
    defer { try? FileManager.default.removeItem(at: staging) }
    func mode(_ path: String) throws -> Int {
      try XCTUnwrap(
        FileManager.default.attributesOfItem(atPath: staging.appendingPathComponent(path).path)[.posixPermissions]
          as? Int)
    }
    XCTAssertEqual(try mode(""), 0o700)
    XCTAssertEqual(try mode(".cache"), 0o700)
    XCTAssertEqual(try mode(".cache/termdown"), 0o700)
    XCTAssertEqual(try mode(".cache/termdown/run"), 0o700)
    XCTAssertEqual(try mode(".cache/termdown/run/p1.token"), 0o600)
    XCTAssertEqual(try mode(".cache/termdown/\(RemoteHelper.fileName)"), 0o644)
    XCTAssertEqual(
      try String(contentsOf: staging.appendingPathComponent(".cache/termdown/run/p1.token"), encoding: .utf8), token)
    XCTAssertEqual(
      try String(
        contentsOf: staging.appendingPathComponent(".cache/termdown/\(RemoteHelper.fileName)"), encoding: .utf8),
      RemoteHelper.script)

    let bare = try RemoteHelper.stage(token: nil, id: "p2", includeHelper: false)
    defer { try? FileManager.default.removeItem(at: bare) }
    XCTAssertEqual(
      try FileManager.default.subpathsOfDirectory(atPath: bare.path).sorted(), [".cache", ".cache/termdown"])
    XCTAssertEqual(
      RemoteHelper.uploadArguments(server: server, staging: bare),
      ["-S", "build-host", "cp", "-r", bare.path + "/.cache/termdown", ":~/.cache/"])
    XCTAssertEqual(
      RemoteHelper.uploadArgumentsCreatingCache(server: server, staging: bare),
      ["-S", "build-host", "cp", "-r", bare.path + "/.cache", ":~/"])
  }

  /// The upload lands at `~/.cache/termdown` on the first run (no install directory yet), on later runs (it
  /// exists), and on a host with no `~/.cache`, with the modes kept and nothing nested.
  func testUploadLandsInTheInstallDirectoryEveryTime() throws {
    let host = try SimulatedHost()
    try FileManager.default.createDirectory(
      at: host.home.appendingPathComponent(".cache"), withIntermediateDirectories: false)
    let first = String(repeating: "1a", count: 32)
    let second = String(repeating: "2b", count: 32)

    let fresh = try FakeRex(listDir: try fixture("list-dir.json"), host: host)
    try RemoteHelper.installIfNeeded(
      rex: "rex", server: server, anchor: "block:sample-1", session: "session:sample-1", runner: fresh,
      token: first, id: "p1")
    XCTAssertEqual(fresh.copies.count, 1)
    var freshTree = try host.tree()
    XCTAssertNotNil(freshTree.removeValue(forKey: ".cache"))
    XCTAssertEqual(
      freshTree,
      [
        ".cache/termdown": 0o700,
        ".cache/termdown/\(RemoteHelper.fileName)": 0o644, ".cache/termdown/run": 0o700,
        ".cache/termdown/run/p1.token": 0o600,
      ])
    XCTAssertEqual(try host.contents(".cache/termdown/run/p1.token"), first)
    XCTAssertEqual(try host.contents(".cache/termdown/\(RemoteHelper.fileName)"), RemoteHelper.script)

    let again = try FakeRex(listDir: try listing(entry: RemoteHelper.fileName), host: host)
    try RemoteHelper.installIfNeeded(
      rex: "rex", server: server, anchor: "block:sample-1", session: "session:sample-1", runner: again,
      token: second, id: "p2")
    XCTAssertEqual(again.copies.count, 1)
    let tree = try host.tree()
    XCTAssertEqual(
      Set(tree.keys),
      [
        ".cache", ".cache/termdown", ".cache/termdown/\(RemoteHelper.fileName)", ".cache/termdown/run",
        ".cache/termdown/run/p1.token", ".cache/termdown/run/p2.token",
      ])
    XCTAssertEqual(tree[".cache/termdown/run/p2.token"], 0o600)
    XCTAssertEqual(try host.contents(".cache/termdown/run/p2.token"), second)
    XCTAssertFalse(again.calls.flatMap { $0 }.contains { $0.contains(second) })

    let bareHost = try SimulatedHost()
    let noCache = try FakeRex(listDir: Data(), host: bareHost)
    try RemoteHelper.installIfNeeded(
      rex: "rex", server: server, anchor: "block:sample-1", session: "session:sample-1", runner: noCache,
      token: first, id: "p3")
    XCTAssertEqual(noCache.copies.count, 2)
    XCTAssertEqual(
      try bareHost.tree(),
      [
        ".cache": 0o700, ".cache/termdown": 0o700, ".cache/termdown/\(RemoteHelper.fileName)": 0o644,
        ".cache/termdown/run": 0o700, ".cache/termdown/run/p3.token": 0o600,
      ])
    XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(noCache.stagingPath)))
  }

  /// Only the wording `rex cp` gives for a missing or non-directory `~/.cache` starts the fallback copy; a session or
  /// block that is not found is a different failure and is reported as it is.
  func testOnlyAMissingCacheStartsTheFallback() {
    XCTAssertTrue(RemoteHelper.saysCacheIsMissing("Error: not found: stat /home/sample/.cache"))
    XCTAssertTrue(RemoteHelper.saysCacheIsMissing("Error: /home/sample/.cache: is not a directory"))
    XCTAssertFalse(RemoteHelper.saysCacheIsMissing(#"Error: session target "session:x" not found"#))
    XCTAssertFalse(RemoteHelper.saysCacheIsMissing("Error: block not found"))
  }

  func testInstalledCheckReadsListDir() throws {
    XCTAssertTrue(RemoteHelper.isInstalled(listDirJSON: try listing(entry: RemoteHelper.fileName)))
    XCTAssertFalse(RemoteHelper.isInstalled(listDirJSON: try fixture("list-dir.json")))
    XCTAssertFalse(RemoteHelper.isInstalled(listDirJSON: Data("nonsense".utf8)))
  }

  func testCheckResults() {
    XCTAssertEqual(
      RemoteHelper.interpretCheck(status: 0, output: "python 3.12.3\n", host: "build-host"), .success("3.12.3"))
    XCTAssertEqual(
      RemoteHelper.interpretCheck(status: 127, output: "", host: "build-host"),
      .failure(.pythonMissing("build-host")))
    XCTAssertEqual(
      RemoteHelper.interpretCheck(
        status: 3, output: "termdown: this host has Python 3.6.9; termdown needs Python 3.8 or later",
        host: "build-host"),
      .failure(.pythonTooOld("build-host", "3.6.9")))
    XCTAssertEqual(
      RemoteHelper.interpretCheck(
        status: 1, output: "  File \"…\", line 40\nSyntaxError: invalid syntax", host: "build-host"),
      .failure(.pythonTooOld("build-host", "unknown")))
    XCTAssertEqual(
      RemoteHelperError.pythonTooOld("build-host", "3.6.9").description,
      "termdown: build-host has Python 3.6.9; previews of its panes need 3.8 or later")
    XCTAssertEqual(
      RemoteHelperError.pythonMissing("build-host").description,
      "termdown: python3 was not found on build-host. Previews of its panes need Python 3.8 or later on the login shell's PATH."
    )
  }

  func testOtherCheckFailuresCarryTheirOutput() {
    XCTAssertEqual(
      RemoteHelper.interpretCheck(
        status: 1, output: "python3: can't open file 'x.py': Permission denied\nmore", host: "build-host"),
      .failure(.checkFailed("build-host", "python3: can't open file 'x.py': Permission denied")))
    XCTAssertEqual(
      RemoteHelper.interpretCheck(status: 137, output: "  \n", host: "build-host"),
      .failure(.checkFailed("build-host", "no output")))
    XCTAssertEqual(
      RemoteHelper.interpretCheck(status: 0, output: "pyth", host: "build-host"),
      .failure(.checkFailed("build-host", "pyth")))
    XCTAssertEqual(
      RemoteHelperError.checkFailed("build-host", "no output").description,
      "termdown: the helper could not start on build-host: no output")
  }

  func testUploadsWhatIsMissingAndAlwaysTheToken() throws {
    let token = String(repeating: "0f", count: 32)

    let installed = try FakeRex(listDir: try listing(entry: RemoteHelper.fileName))
    try FileManager.default.createDirectory(
      at: installed.host.home.appendingPathComponent(".cache"), withIntermediateDirectories: false)
    try RemoteHelper.installIfNeeded(
      rex: "rex", server: server, anchor: "block:sample-1", session: "session:sample-1", runner: installed,
      token: token, id: "p1")
    XCTAssertEqual(installed.copies.count, 1)
    var tree = try installed.host.tree()
    XCTAssertEqual(
      Set(tree.keys), [".cache", ".cache/termdown", ".cache/termdown/run", ".cache/termdown/run/p1.token"])
    XCTAssertEqual(try installed.host.contents(".cache/termdown/run/p1.token"), token)
    XCTAssertEqual(tree[".cache/termdown/run/p1.token"], 0o600)
    XCTAssertEqual(tree[".cache/termdown/run"], 0o700)
    XCTAssertTrue(installed.calls[0].starts(with: ["-S", "build-host", "block", "call", "-s", "session:sample-1"]))
    XCTAssertFalse(installed.calls.flatMap { $0 }.contains { $0.contains(token) })
    XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(installed.stagingPath)))

    let bare = try FakeRex(listDir: try listing(entry: RemoteHelper.fileName))
    try RemoteHelper.installIfNeeded(
      rex: "rex", server: server, anchor: "block:sample-1", session: "session:sample-1", runner: bare,
      token: nil, id: "p1")
    XCTAssertEqual(bare.copies.count, 0)

    let missing = try FakeRex(listDir: try fixture("list-dir.json"))
    try FileManager.default.createDirectory(
      at: missing.host.home.appendingPathComponent(".cache"), withIntermediateDirectories: false)
    try RemoteHelper.installIfNeeded(
      rex: "rex", server: server, anchor: "block:sample-1", session: "session:sample-1", runner: missing,
      token: token, id: "p1")
    XCTAssertEqual(missing.copies.count, 1)
    tree = try missing.host.tree()
    XCTAssertEqual(
      Set(tree.keys),
      [
        ".cache", ".cache/termdown", ".cache/termdown/run", ".cache/termdown/run/p1.token",
        ".cache/termdown/\(RemoteHelper.fileName)",
      ])
    XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(missing.stagingPath)))
  }

  func testTheCallerIsToldTheStagingDirectoryBeforeTheCopy() throws {
    let fake = try FakeRex(listDir: try fixture("list-dir.json"))
    var reported: URL?
    var existed = false
    try RemoteHelper.installIfNeeded(
      rex: "rex", server: server, anchor: "block:sample-1", session: "session:sample-1", runner: fake,
      token: String(repeating: "0f", count: 32), id: "p1",
      staged: {
        reported = $0
        existed = FileManager.default.fileExists(atPath: $0.path)
      })
    XCTAssertTrue(existed)
    XCTAssertEqual(reported?.path, fake.stagingPath)
  }

  func testUploadFailuresAreNamed() throws {
    let failing = try FakeRex(listDir: try fixture("list-dir.json"))
    failing.copyStatus = 1
    failing.copyError = "rex: permission denied"
    XCTAssertThrowsError(
      try RemoteHelper.installIfNeeded(
        rex: "rex", server: server, anchor: "b", session: "s", runner: failing, token: nil, id: "p1")
    ) { error in
      XCTAssertEqual(
        error as? RemoteHelperError, .uploadFailed("build-host", "rex: permission denied"))
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(failing.stagingPath)))

    failing.copyError = "rex: read-only file system"
    XCTAssertThrowsError(
      try RemoteHelper.installIfNeeded(
        rex: "rex", server: server, anchor: "b", session: "s", runner: failing, token: nil, id: "p1")
    ) { XCTAssertEqual($0 as? RemoteHelperError, .uploadFailed("build-host", "rex: read-only file system")) }

    failing.copyError = "rex: the fs block is disabled on this server (--no-fs)"
    XCTAssertThrowsError(
      try RemoteHelper.installIfNeeded(
        rex: "rex", server: server, anchor: "b", session: "s", runner: failing, token: nil, id: "p1")
    ) { XCTAssertEqual($0 as? RemoteHelperError, .noFileCopy("build-host")) }
    XCTAssertEqual(failing.copies.count, 3, "only a missing ~/.cache is retried")
  }
}
