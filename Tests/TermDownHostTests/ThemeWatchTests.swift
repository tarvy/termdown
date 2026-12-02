import AppKit
import Foundation
import TermDownCore
import XCTest

@testable import TermDownHost

final class LeaderLockTests: XCTestCase {
  func testOneLeaderAndTakeoverWhenTheLeaderLetsGo() throws {
    let directory = try TestDirectory()
    let url = directory.url.appendingPathComponent("support/theme-watch.lock")
    let first = LeaderLock(url: url)
    let second = LeaderLock(url: url)
    XCTAssertTrue(first.tryAcquire())
    XCTAssertFalse(second.tryAcquire(), "only one viewer leads")
    let tookOver = expectation(description: "takeover")
    second.waitForLeadership(queue: .global()) { tookOver.fulfill() }
    Thread.sleep(forTimeInterval: 0.1)
    XCTAssertFalse(second.isHeld)
    first.release()
    wait(for: [tookOver], timeout: 3)
    XCTAssertTrue(second.isHeld)
    let third = LeaderLock(url: url)
    XCTAssertFalse(third.tryAcquire())
    second.release()
    XCTAssertTrue(third.tryAcquire())
    third.release()
  }

  func testLockFileIsPrivate() throws {
    let directory = try TestDirectory()
    let url = directory.url.appendingPathComponent("theme-watch.lock")
    let lock = LeaderLock(url: url)
    XCTAssertTrue(lock.tryAcquire())
    let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    XCTAssertEqual(mode, 0o600)
    lock.release()
  }
}

final class ThemeWatchStateTests: XCTestCase {
  func testWatchesOnlyAsLeaderWhileRexRuns() {
    var state = ThemeWatchState(rexRunning: false)
    XCTAssertEqual(state.themeSourceChanged(), [])
    XCTAssertEqual(state.becameLeader(), [], "no watching while Rex is not running")
    XCTAssertEqual(state.rexLaunched(), [.startWatching, .broadcast], "resume with one re-resolve")
    XCTAssertEqual(state.themeSourceChanged(), [.broadcast])
    XCTAssertEqual(state.rexLaunched(), [], "a second launch notice changes nothing")
    XCTAssertEqual(state.rexTerminated(), [.stopWatching])
    XCTAssertEqual(state.themeSourceChanged(), [], "paused")
    XCTAssertEqual(state.rexTerminated(), [])
  }

  func testFollowersNeverWatch() {
    var state = ThemeWatchState(rexRunning: true)
    XCTAssertEqual(state.rexLaunched(), [])
    XCTAssertEqual(state.themeSourceChanged(), [])
    XCTAssertEqual(state.becameLeader(), [.startWatching], "taking over starts watching")
  }
}

final class FakeRexPreferences: PreferenceReading, @unchecked Sendable {
  private let lock = NSLock()
  private var values: [String: Any] = [:]

  subscript(key: String) -> Any? {
    get { lock.withLock { values[key] } }
    set { lock.withLock { values[key] = newValue } }
  }

  func value(forKey key: String, domain: String) -> Any? {
    lock.withLock {
      domain == ThemeResolver.preferencesDomain ? values[key] : nil
    }
  }
}

@MainActor
final class PreferencePollerTests: XCTestCase {
  private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
  }

  func testReportsEachChangeToAWatchedKeyOnly() {
    let preferences = FakeRexPreferences()
    preferences["Workspace.appearance"] = "dark"
    let changes = Counter()
    let poller = PreferencePoller(
      preferences: preferences, domain: ThemeResolver.preferencesDomain, keys: ThemeResolver.themePreferenceKeys,
      interval: 0.02
    ) { changes.increment() }
    defer { poller.stop() }
    spin(0.1)
    XCTAssertEqual(changes.value, 0, "the values it starts with are not a change")

    preferences["Workspace.appearance"] = "light"
    spin(until: { changes.value == 1 })
    XCTAssertEqual(changes.value, 1)

    preferences["Workspace.sidebarCollapsed"] = true
    spin(0.1)
    XCTAssertEqual(changes.value, 1, "a key the theme does not use is ignored")

    preferences["Workspace.customThemes"] = Data("[]".utf8)
    spin(until: { changes.value == 2 })
    preferences["Workspace.customThemes"] = nil
    spin(until: { changes.value == 3 })
    XCTAssertEqual(changes.value, 3, "a key that appears or goes away counts")
  }

  func testStoppedPollerStaysSilent() {
    let preferences = FakeRexPreferences()
    let changes = Counter()
    let poller = PreferencePoller(
      preferences: preferences, domain: ThemeResolver.preferencesDomain, keys: ["Workspace.darkThemeID"],
      interval: 0.02
    ) { changes.increment() }
    poller.stop()
    preferences["Workspace.darkThemeID"] = "other"
    spin(0.15)
    XCTAssertEqual(changes.value, 0)
  }
}

@MainActor
final class ThemeWatchServiceTests: XCTestCase {
  private final class Flags: @unchecked Sendable {
    var rexRunning = true
  }

  func testLeaderBroadcastsToPeersAndPausesWhileRexIsClosed() throws {
    let home = URL(fileURLWithPath: "/tmp/mdvt-\(UUID().uuidString.prefix(6))")
    defer { try? FileManager.default.removeItem(at: home) }
    let paths = SupportPaths(home: home)
    let preferences = FakeRexPreferences()
    preferences["Workspace.darkThemeID"] = "1"
    let own = paths.viewerSocket(block: "own")
    let peer = paths.viewerSocket(block: "peer")
    var ownMessages = 0
    var peerMessages = 0
    let ownServer = try ViewerSocketServer(
      socket: own, onOpen: { _ in },
      onTheme: { DispatchQueue.main.async { MainActor.assumeIsolated { ownMessages += 1 } } })
    let peerServer = try ViewerSocketServer(
      socket: peer, onOpen: { _ in },
      onTheme: { DispatchQueue.main.async { MainActor.assumeIsolated { peerMessages += 1 } } })
    defer {
      ownServer.close()
      peerServer.close()
    }
    let flags = Flags()
    let workspace = NotificationCenter()
    let appearance = NotificationCenter()
    let app = NSRunningApplication.current
    let service = ThemeWatchService(
      paths: paths, ownSocket: own, preferences: preferences, preferencePollInterval: 0.02,
      isRexRunning: { flags.rexRunning },
      workspaceCenter: workspace, appearanceCenter: appearance, isRexApplication: { $0 === app })
    var local = 0
    service.onLocalChange = { local += 1 }
    service.start()
    defer { service.stop() }
    XCTAssertTrue(service.state.watching)

    preferences["Workspace.darkThemeID"] = "2"
    spin(until: { peerMessages == 1 && local == 1 })
    XCTAssertEqual(peerMessages, 1)
    XCTAssertEqual(local, 1, "the leader re-resolves itself directly")
    spin(0.2)
    XCTAssertEqual(ownMessages, 0, "its own socket is skipped")

    appearance.post(name: ThemeWatchService.appearanceNotification, object: nil)
    spin(until: { peerMessages == 2 })
    XCTAssertEqual(peerMessages, 2)

    flags.rexRunning = false
    workspace.post(
      name: NSWorkspace.didTerminateApplicationNotification, object: nil,
      userInfo: [NSWorkspace.applicationUserInfoKey: app])
    XCTAssertFalse(service.state.watching, "paused while Rex is closed")
    preferences["Workspace.darkThemeID"] = "3"
    appearance.post(name: ThemeWatchService.appearanceNotification, object: nil)
    spin(0.5)
    XCTAssertEqual(peerMessages, 2)

    flags.rexRunning = true
    workspace.post(
      name: NSWorkspace.didLaunchApplicationNotification, object: nil,
      userInfo: [NSWorkspace.applicationUserInfoKey: app])
    XCTAssertTrue(service.state.watching)
    spin(until: { peerMessages == 3 })
    XCTAssertEqual(peerMessages, 3, "relaunch triggers one re-resolve")
    XCTAssertEqual(local, 3)
  }

  func testOnlyTheLeaderWatches() throws {
    let home = try TestDirectory()
    let paths = SupportPaths(home: home.url)
    let first = ThemeWatchService(
      paths: paths, ownSocket: nil, isRexRunning: { true }, workspaceCenter: NotificationCenter(),
      appearanceCenter: NotificationCenter())
    let second = ThemeWatchService(
      paths: paths, ownSocket: nil, isRexRunning: { true }, workspaceCenter: NotificationCenter(),
      appearanceCenter: NotificationCenter())
    first.start()
    second.start()
    XCTAssertTrue(first.state.watching)
    XCTAssertFalse(second.state.watching)
    first.stop()
    spin(until: { second.state.watching })
    XCTAssertTrue(second.state.watching, "the waiting viewer takes over")
    second.stop()
  }

  func testPeerSocketsExcludeTheViewersOwn() throws {
    let directory = try TestDirectory()
    for name in ["a.sock", "b.sock", "notes.txt"] { try Data().write(to: directory.url.appendingPathComponent(name)) }
    let peers = ThemeWatchService.peerSockets(
      in: directory.url, excluding: directory.url.appendingPathComponent("a.sock"))
    XCTAssertEqual(peers.map(\.lastPathComponent), ["b.sock"])
  }

  func testNeovimSocketsAndSidecarsStayOutOfPeerSockets() throws {
    let directory = try TestDirectory()
    let paths = SupportPaths(home: directory.url)
    try FileManager.default.createDirectory(at: paths.viewersDirectory, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: paths.neovimSocketsDirectory, withIntermediateDirectories: true)
    try Data().write(to: paths.viewerSocket(block: "block:a"))
    try Data().write(to: paths.neovimControlSocket(id: "abc"))
    try Data().write(to: paths.neovimFiles(id: "abc"))
    XCTAssertFalse(
      paths.neovimSocketsDirectory.standardizedFileURL.path.hasPrefix(
        paths.viewersDirectory.standardizedFileURL.path + "/"))
    let peers = ThemeWatchService.peerSockets(in: paths.viewersDirectory, excluding: nil)
    XCTAssertEqual(peers.map(\.lastPathComponent), [paths.viewerSocket(block: "block:a").lastPathComponent])
  }
}
