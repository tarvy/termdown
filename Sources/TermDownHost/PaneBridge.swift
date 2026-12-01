import Foundation
import TermDownCore

/// The IDE one Rex pane's agent connects to before any preview exists (`termdown claude` starts it and points the
/// agent at it). It shows no file. It follows every viewer its pane opens: to each it introduces the agent, by the
/// agent's own process, so the viewer pairs with that agent and can send it a review; and it passes each viewer's
/// selection on to the agent. So an agent started through the bridge never needs `/ide`.
public final class PaneBridge: @unchecked Sendable {
  public let ide: IDEBridge
  private let pane: String
  private let lockDirectory: URL
  private let log: @Sendable (String) -> Void
  private let queue = DispatchQueue(label: "termdown.pane-bridge")
  private var timer: DispatchSourceTimer?
  /// The viewers followed now, by lock port, each as the agent it was introduced as.
  private var followed: [Int: (agent: Int32, socket: URLSessionWebSocketTask)] = [:]
  private let session = URLSession(configuration: .ephemeral)

  /// How often the pane's viewers are looked for.
  public static let interval: TimeInterval = 0.5

  public init(
    pane: String, session: String?, workspaceFolders: [String], lockDirectory: URL = IDEBridge.lockDirectory,
    log: @escaping @Sendable (String) -> Void = { _ in }
  ) {
    self.pane = pane
    self.lockDirectory = lockDirectory
    self.log = log
    // `opener` pairing: only the agent in this pane gets the selection, even if another session attaches by `/ide`.
    ide = IDEBridge(
      workspaceFolders: workspaceFolders, pairing: .opener, rex: IDEBridge.RexPlacement(session: session, opener: pane),
      paneBridge: true, log: log)
  }

  public func start() {
    ide.start()
    queue.async { [self] in
      let timer = DispatchSource.makeTimerSource(queue: queue)
      timer.schedule(deadline: .now(), repeating: Self.interval)
      timer.setEventHandler { [weak self] in self?.follow() }
      timer.resume()
      self.timer = timer
    }
  }

  /// Removes the lock file and leaves every viewer. Safe to call more than once.
  public func stop() {
    queue.sync {
      timer?.cancel()
      timer = nil
      for (_, entry) in followed { entry.socket.cancel(with: .goingAway, reason: nil) }
      followed = [:]
    }
    ide.stop()
  }

  /// The agent in this pane, once it has connected and said which process it is.
  var agentPID: Int32? {
    let state = ide.agentState()
    return state.agents.first { state.recipients.contains($0.id) && $0.pid != nil && $0.block == pane }?.pid
  }

  /// Joins the pane's viewers that are not followed yet and leaves the ones that are gone, or that were told about an
  /// agent that has since left.
  private func follow() {
    let agent = agentPID
    let viewers = ViewerLocks.viewers(ViewerLocks.read(lockDirectory), openedBy: pane)
    let ports = Set(viewers.map(\.port))
    for (port, entry) in followed where !ports.contains(port) || entry.agent != agent {
      entry.socket.cancel(with: .goingAway, reason: nil)
      followed[port] = nil
    }
    guard let agent else { return }
    for viewer in viewers where followed[viewer.port] == nil {
      guard let token = viewer.authToken, let url = URL(string: "ws://127.0.0.1:\(viewer.port)") else { continue }
      var request = URLRequest(url: url)
      request.setValue(token, forHTTPHeaderField: "x-claude-code-ide-authorization")
      let socket = session.webSocketTask(with: request)
      followed[viewer.port] = (agent, socket)
      socket.resume()
      log("pane bridge: following \(viewer.ideName) on \(viewer.port) for agent \(agent)")
      // The same three messages Claude Code opens with; `ide_connected` is what names the agent to the viewer.
      for message in [
        #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05"}}"#,
        #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
        #"{"jsonrpc":"2.0","method":"ide_connected","params":{"pid":\#(agent)}}"#,
      ] {
        socket.send(.string(message)) { [weak self] error in
          if error != nil { self?.drop(viewer.port, socket) }
        }
      }
      receive(viewer.port, socket)
    }
  }

  private func receive(_ port: Int, _ socket: URLSessionWebSocketTask) {
    socket.receive { [weak self] result in
      guard let self else { return }
      switch result {
      case .failure:
        self.drop(port, socket)
      case .success(let message):
        if case .string(let text) = message,
          let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
          json["method"] as? String == "selection_changed", let params = json["params"] as? [String: Any],
          let selection = IDESelection(json: params)
        {
          self.ide.update(selection)
        }
        self.receive(port, socket)
      }
    }
  }

  /// Forgets a viewer whose connection ended, so the next look joins it again if it is still there.
  private func drop(_ port: Int, _ socket: URLSessionWebSocketTask) {
    queue.async { [self] in
      guard followed[port]?.socket === socket else { return }
      socket.cancel(with: .goingAway, reason: nil)
      followed[port] = nil
    }
  }
}
