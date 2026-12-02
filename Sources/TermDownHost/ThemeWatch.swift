import AppKit
import Darwin
import Foundation
import TermDownCore

public final class LeaderLock: @unchecked Sendable {
  public let url: URL
  private let lock = NSLock()
  private var descriptor: Int32 = -1
  private var released = false

  public init(url: URL) {
    self.url = url
  }

  deinit { release() }

  public var isHeld: Bool { lock.withLock { descriptor >= 0 } }

  public func tryAcquire() -> Bool {
    guard let candidate = openFile() else { return false }
    guard flock(candidate, LOCK_EX | LOCK_NB) == 0 else {
      close(candidate)
      return false
    }
    return adopt(candidate)
  }

  public func waitForLeadership(queue: DispatchQueue, onAcquired: @escaping @Sendable () -> Void) {
    let thread = Thread { [weak self] in
      guard let candidate = self?.openFile() else { return }
      while flock(candidate, LOCK_EX) != 0 {
        guard errno == EINTR else {
          close(candidate)
          return
        }
      }
      guard let self else {
        close(candidate)
        return
      }
      guard self.adopt(candidate) else { return }
      queue.async { onAcquired() }
    }
    thread.name = "termdown.theme-leader"
    thread.start()
  }

  public func release() {
    lock.withLock {
      released = true
      if descriptor >= 0 { close(descriptor) }
      descriptor = -1
    }
  }

  private func adopt(_ candidate: Int32) -> Bool {
    lock.withLock {
      guard !released, descriptor < 0 else {
        close(candidate)
        return false
      }
      descriptor = candidate
      return true
    }
  }

  private func openFile() -> Int32? {
    try? FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let candidate = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    return candidate >= 0 ? candidate : nil
  }
}

public struct ThemeWatchState: Equatable, Sendable {
  public enum Action: Equatable, Sendable {
    case startWatching
    case stopWatching
    case broadcast
  }

  public private(set) var isLeader = false
  public private(set) var rexRunning: Bool
  public private(set) var watching = false

  public init(rexRunning: Bool) {
    self.rexRunning = rexRunning
  }

  public mutating func becameLeader() -> [Action] {
    isLeader = true
    return update(broadcast: false)
  }

  public mutating func rexLaunched() -> [Action] {
    rexRunning = true
    return update(broadcast: true)
  }

  public mutating func rexTerminated() -> [Action] {
    rexRunning = false
    return update(broadcast: false)
  }

  public mutating func themeSourceChanged() -> [Action] {
    watching ? [.broadcast] : []
  }

  private mutating func update(broadcast: Bool) -> [Action] {
    let shouldWatch = isLeader && rexRunning
    guard shouldWatch != watching else { return [] }
    watching = shouldWatch
    return shouldWatch ? [.startWatching] + (broadcast ? [.broadcast] : []) : [.stopWatching]
  }
}

/// Reads a few preferences from cfprefsd on a timer and reports when any of them changes. An app's change reaches
/// cfprefsd at once but its plist on disk only seconds later, so this follows Rex faster than watching the file.
public final class PreferencePoller: @unchecked Sendable {
  public static let interval: TimeInterval = 0.25

  private let preferences: PreferenceReading
  private let domain: String
  private let keys: [String]
  private let onChange: @Sendable () -> Void
  private let queue = DispatchQueue(label: "termdown.preference-poll", qos: .utility)
  private let timer: DispatchSourceTimer
  private var last: NSDictionary

  public init(
    preferences: PreferenceReading, domain: String, keys: [String], interval: TimeInterval = PreferencePoller.interval,
    onChange: @escaping @Sendable () -> Void
  ) {
    self.preferences = preferences
    self.domain = domain
    self.keys = keys
    self.onChange = onChange
    last = Self.snapshot(preferences, domain: domain, keys: keys)
    timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(50))
    timer.setEventHandler { [weak self] in self?.poll() }
    timer.resume()
  }

  deinit { timer.cancel() }

  public func stop() { timer.cancel() }

  private func poll() {
    let now = Self.snapshot(preferences, domain: domain, keys: keys)
    guard now != last else { return }
    last = now
    onChange()
  }

  static func snapshot(_ preferences: PreferenceReading, domain: String, keys: [String]) -> NSDictionary {
    var values: [String: Any] = [:]
    for key in keys { values[key] = preferences.value(forKey: key, domain: domain) }
    return values as NSDictionary
  }
}

@MainActor
public final class ThemeWatchService {
  public static let appearanceNotification = Notification.Name("AppleInterfaceThemeChangedNotification")

  public var onLocalChange: () -> Void = {}
  public private(set) var state: ThemeWatchState
  let lock: LeaderLock
  let preferences: PreferenceReading
  let preferencePollInterval: TimeInterval
  let viewersDirectory: URL
  let ownSocket: URL?
  let isRexRunning: () -> Bool
  let workspaceCenter: NotificationCenter
  let appearanceCenter: NotificationCenter
  let isRexApplication: @Sendable (NSRunningApplication?) -> Bool
  private var poller: PreferencePoller?
  private var observers: [(NotificationCenter, NSObjectProtocol)] = []
  private let broadcastQueue = DispatchQueue(label: "termdown.theme-broadcast", qos: .utility)

  public init(
    paths: SupportPaths, ownSocket: URL?,
    preferences: PreferenceReading = SystemPreferenceReader(),
    preferencePollInterval: TimeInterval = PreferencePoller.interval,
    isRexRunning: @escaping () -> Bool = ThemeWatchService.rexIsRunning,
    workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
    appearanceCenter: NotificationCenter = DistributedNotificationCenter.default(),
    isRexApplication: @escaping @Sendable (NSRunningApplication?) -> Bool = {
      $0?.bundleIdentifier.map(ThemeResolver.rexBundleIDs.contains) ?? false
    }
  ) {
    self.workspaceCenter = workspaceCenter
    self.appearanceCenter = appearanceCenter
    self.isRexApplication = isRexApplication
    lock = LeaderLock(url: paths.root.appendingPathComponent("theme-watch.lock"))
    self.preferences = preferences
    self.preferencePollInterval = preferencePollInterval
    viewersDirectory = paths.viewersDirectory
    self.ownSocket = ownSocket
    self.isRexRunning = isRexRunning
    state = ThemeWatchState(rexRunning: isRexRunning())
  }

  public nonisolated static func rexIsRunning() -> Bool {
    ThemeResolver.rexBundleIDs.contains { !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty }
  }

  public func start() {
    observeRexApp()
    if lock.tryAcquire() {
      perform(state.becameLeader())
    } else {
      lock.waitForLeadership(queue: .main) { [weak self] in
        MainActor.assumeIsolated {
          guard let self else { return }
          self.perform(self.state.becameLeader())
        }
      }
    }
  }

  public func stop() {
    poller?.stop()
    poller = nil
    for (center, observer) in observers { center.removeObserver(observer) }
    observers = []
    lock.release()
  }

  func perform(_ actions: [ThemeWatchState.Action]) {
    for action in actions {
      switch action {
      case .startWatching: startWatching()
      case .stopWatching: stopWatching()
      case .broadcast: broadcast()
      }
    }
  }

  private func observeRexApp() {
    let center = workspaceCenter
    let isRexApplication = isRexApplication
    for (name, launched) in [
      (NSWorkspace.didLaunchApplicationNotification, true), (NSWorkspace.didTerminateApplicationNotification, false),
    ] {
      let observer = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
        let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        guard isRexApplication(app) else { return }
        MainActor.assumeIsolated {
          guard let self else { return }
          if launched {
            self.perform(self.state.rexLaunched())
          } else if !self.isRexRunning() {
            self.perform(self.state.rexTerminated())
          }
        }
      }
      observers.append((center, observer))
    }
  }

  private func startWatching() {
    poller = PreferencePoller(
      preferences: preferences, domain: ThemeResolver.preferencesDomain, keys: ThemeResolver.themePreferenceKeys,
      interval: preferencePollInterval
    ) { [weak self] in
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          guard let self else { return }
          self.perform(self.state.themeSourceChanged())
        }
      }
    }
    let center = appearanceCenter
    let observer = center.addObserver(forName: Self.appearanceNotification, object: nil, queue: .main) {
      [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.perform(self.state.themeSourceChanged())
      }
    }
    observers.append((center, observer))
  }

  private func stopWatching() {
    poller?.stop()
    poller = nil
    let appearance = appearanceCenter
    for (center, observer) in observers where center === appearance { center.removeObserver(observer) }
    observers.removeAll { $0.0 === appearance }
  }

  private func broadcast() {
    onLocalChange()
    let targets = Self.peerSockets(in: viewersDirectory, excluding: ownSocket)
    broadcastQueue.async {
      for socket in targets { _ = ViewerSocketClient.sendTheme(to: socket) }
    }
  }

  nonisolated static func peerSockets(in directory: URL, excluding own: URL?) -> [URL] {
    let ownPath = own?.standardizedFileURL.path
    let sockets = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
    return sockets.filter { $0.pathExtension == "sock" && $0.standardizedFileURL.path != ownPath }
  }
}
