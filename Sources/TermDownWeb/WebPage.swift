import AppKit
import TermDownCore
import WebKit

/// Where the page is scrolled, from the element keys and the wheel scroll: the window, or the inner element a page
/// that does not scroll as a whole scrolls instead. Sizes are CSS pixels.
public struct PageMetrics: Equatable, Sendable {
  public var x: CGFloat
  public var y: CGFloat
  public var height: CGFloat
  public var viewport: CGFloat
  /// The window's own scroll, which a reload restores.
  public var windowX: CGFloat
  public var windowY: CGFloat

  public init(
    x: CGFloat = 0, y: CGFloat = 0, height: CGFloat = 0, viewport: CGFloat = 0, windowX: CGFloat = 0,
    windowY: CGFloat = 0
  ) {
    self.x = x
    self.y = y
    self.height = height
    self.viewport = viewport
    self.windowX = windowX
    self.windowY = windowY
  }

  public init?(_ value: Any?) {
    guard let body = value as? [String: Any] else { return nil }
    func number(_ key: String) -> CGFloat { CGFloat((body[key] as? NSNumber)?.doubleValue ?? 0) }
    self.init(
      x: number("x"), y: number("y"), height: number("height"), viewport: number("viewport"),
      windowX: number("windowX"), windowY: number("windowY"))
  }
}

/// A key the page may want for itself (a slide deck's arrows), as a DOM key event describes it.
public struct PageKey: Equatable, Sendable {
  public var key: String
  public var code: String
  public var keyCode: Int
  public var shift: Bool

  public init(key: String, code: String, keyCode: Int, shift: Bool = false) {
    self.key = key
    self.code = code
    self.keyCode = keyCode
    self.shift = shift
  }

  public static let left = PageKey(key: "ArrowLeft", code: "ArrowLeft", keyCode: 37)
  public static let right = PageKey(key: "ArrowRight", code: "ArrowRight", keyCode: 39)
  public static let up = PageKey(key: "ArrowUp", code: "ArrowUp", keyCode: 38)
  public static let down = PageKey(key: "ArrowDown", code: "ArrowDown", keyCode: 40)
  public static let pageUp = PageKey(key: "PageUp", code: "PageUp", keyCode: 33)
  public static let pageDown = PageKey(key: "PageDown", code: "PageDown", keyCode: 34)
  public static let home = PageKey(key: "Home", code: "Home", keyCode: 36)
  public static let end = PageKey(key: "End", code: "End", keyCode: 35)
  public static let space = PageKey(key: " ", code: "Space", keyCode: 32)
  public static let enter = PageKey(key: "Enter", code: "Enter", keyCode: 13)
}

/// The anchoring of review marks in the page as it is now.
public struct MarksResult: Equatable, Sendable {
  /// The marks whose quoted text is no longer on the page.
  public var unmatched: [Int]
  /// Whether this WebKit can draw marks (the CSS Custom Highlight API).
  public var drawn: Bool

  public init(unmatched: [Int], drawn: Bool) {
    self.unmatched = unmatched
    self.drawn = drawn
  }
}

/// One local HTML page in an offscreen web view: loading and reloading it, the reviewer's pointer and keys, review
/// marks, and where it may navigate. Frames come from its `surface`.
@MainActor
public final class WebPage: NSObject, WKNavigationDelegate, WKUIDelegate {
  public static let clickGrace: TimeInterval = 1

  public let webView: WKWebView
  public let surface: WebSurface
  public private(set) var file: URL?
  public private(set) var metrics = PageMetrics()
  public private(set) var isLoaded = false
  /// True from the web content process ending until the next reload.
  public private(set) var hasStopped = false
  /// Whether WebKit's peer connections (WebRTC) could be switched off. Without the switch a script still removes
  /// them from every frame.
  public let peerConnectionsOff: Bool
  /// Whether DNS prefetching could be switched off.
  public let dnsPrefetchOff: Bool

  public var onSelection: (QuoteSelector?, String) -> Void = { _, _ in }
  public var onMetrics: (PageMetrics) -> Void = { _ in }
  public var onLoaded: (URL?) -> Void = { _ in }
  public var onFailed: (String) -> Void = { _ in }
  /// The page's web content process ended: the pane shows nothing new until `reload`.
  public var onStopped: () -> Void = {}
  public var onNavigation: (NavigationDecision, URL?) -> Void = { _, _ in }
  public var canLeave: () -> Bool = { true }
  /// Which links may open another app; read at each click.
  public var appLinks: () -> AppLinks = { .none }

  /// The folder of the file the reviewer opened: the page reads files only from here, and navigates only within it.
  public private(set) var root: URL?

  let world = WKContentWorld.world(name: PageScript.world)
  /// A load asked for before the network block is in place; it starts once it is.
  private var pendingLoad: URL?
  private var offline = false
  /// The link the reviewer just clicked, the only address a navigation may take as the reviewer's own.
  private var clickedLink: (url: URL, at: Date)?
  private var restoreScroll: CGPoint?

  public init(geometry: PageGeometry, dark: Bool) {
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
    // WebRTC reaches the network over UDP (ICE, STUN), where content rules never apply: no peer connections. The
    // switches are private WebKit API, used only when the preferences answer to them.
    peerConnectionsOff = PrivateSwitch.set(configuration.preferences, "_setPeerConnectionEnabled:", to: false)
    dnsPrefetchOff = PrivateSwitch.set(configuration.preferences, "_setDNSPrefetchingEnabled:", to: false)
    configuration.userContentController.addUserScript(
      WKUserScript(source: PageScript.offlineScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
    let world = WKContentWorld.world(name: PageScript.world)
    configuration.userContentController.addUserScript(
      WKUserScript(source: PageScript.source, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: world))
    let proxy = MessageProxy()
    configuration.userContentController.add(proxy, contentWorld: world, name: PageScript.handler)
    webView = WKWebView(frame: NSRect(origin: .zero, size: geometry.pointSize), configuration: configuration)
    webView.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    surface = WebSurface(webView: webView, geometry: geometry)
    super.init()
    proxy.page = self
    webView.navigationDelegate = self
    webView.uiDelegate = self
    OfflineRules.load { [weak self] rules in
      guard let self else { return }
      guard let rules else {
        pendingLoad = nil
        return onFailed("the page's network access could not be blocked, so it is not shown")
      }
      webView.configuration.userContentController.add(rules)
      offline = true
      if let url = pendingLoad {
        pendingLoad = nil
        load(url)
      }
    }
  }

  public func setDark(_ dark: Bool) {
    webView.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
  }

  /// Loads a local file. The first file loaded sets the folder the page may read; later loads never widen it.
  public func load(_ url: URL) {
    if root == nil { root = url.deletingLastPathComponent() }
    file = url
    isLoaded = false
    guard offline else {
      pendingLoad = url
      return
    }
    webView.loadFileURL(url, allowingReadAccessTo: root ?? url.deletingLastPathComponent())
    surface.loading()
  }

  /// Loads the page shown again from disk, then puts the window back where it was scrolled.
  public func reload() {
    restoreScroll = CGPoint(x: metrics.windowX, y: metrics.windowY)
    isLoaded = false
    hasStopped = false
    guard offline else { return }
    if webView.url?.isFileURL == true {
      webView.reloadFromOrigin()
    } else if let file {
      webView.loadFileURL(file, allowingReadAccessTo: root ?? file.deletingLastPathComponent())
    }
    surface.loading()
  }

  public func close() {
    webView.navigationDelegate = nil
    webView.uiDelegate = nil
    webView.stopLoading()
    webView.configuration.userContentController.removeAllScriptMessageHandlers()
    surface.stop()
  }

  // MARK: Calling the page script

  /// Calls the page script in termdown's world, with the result (a dictionary, array, number or string) or nil.
  public func call(
    _ body: String, _ arguments: [String: Any] = [:], completion: @escaping @MainActor (Any?) -> Void = { _ in }
  ) {
    webView.callAsyncJavaScript(body, arguments: arguments, in: nil, in: world) { result in
      let value = try? result.get()
      let box = ScriptResult(value: value)
      MainActor.assumeIsolated { completion(box.value) }
    }
  }

  private func reportMetrics(_ value: Any?) {
    guard let metrics = PageMetrics(value) else { return }
    self.metrics = metrics
    onMetrics(metrics)
  }

  public func scroll(dx: CGFloat, dy: CGFloat) {
    surface.busy()
    call("return __termdown.scrollBy(dx, dy)", ["dx": Double(dx), "dy": Double(dy)]) { [weak self] in
      self?.reportMetrics($0)
    }
  }

  public func scrollToEdge(bottom: Bool) {
    surface.busy()
    call("return __termdown.scrollToEdge(bottom)", ["bottom": bottom]) { [weak self] in self?.reportMetrics($0) }
  }

  public func wheel(at point: CGPoint, dx: CGFloat, dy: CGFloat) {
    surface.busy()
    call(
      "return __termdown.wheel(x, y, dx, dy)",
      ["x": Double(point.x), "y": Double(point.y), "dx": Double(dx), "dy": Double(dy)]
    ) { [weak self] in self?.reportMetrics($0) }
  }

  public func pointerDown(at point: CGPoint, clicks: Int, shift: Bool) {
    surface.busy()
    call(
      "__termdown.down(x, y, clicks, shift)",
      ["x": Double(point.x), "y": Double(point.y), "clicks": clicks, "shift": shift])
  }

  public func pointerMoved(to point: CGPoint) {
    surface.busy()
    call("__termdown.move(x, y)", ["x": Double(point.x), "y": Double(point.y)])
  }

  /// Ends a press. A press that did not move is a click on the page. The link under a click is noted first, as the one
  /// address the navigation the click starts may go to; a drag, or a page script clicking by itself, has none.
  public func pointerUp(at point: CGPoint, completion: @escaping @MainActor (_ clicked: Bool) -> Void = { _ in }) {
    surface.busy()
    let arguments: [String: Any] = ["x": Double(point.x), "y": Double(point.y)]
    call("return __termdown.clickTarget(x, y)", arguments) { [weak self] href in
      guard let self else { return }
      clickedLink = (href as? String).flatMap(URL.init(string:)).map { ($0, Date()) }
      call("return __termdown.up(x, y)", arguments) { [weak self] value in
        let body = value as? [String: Any]
        self?.reportSelection(body?["selection"])
        completion((body?["clicked"] as? Bool) == true)
      }
    }
  }

  /// Sends a key to the page in its own world; `completion` says whether the page handled it.
  public func key(_ key: PageKey, completion: @escaping @MainActor (Bool) -> Void) {
    surface.busy()
    webView.callAsyncJavaScript(
      PageScript.keyScript,
      arguments: ["key": key.key, "code": key.code, "keyCode": key.keyCode, "shift": key.shift], in: nil, in: .page
    ) { result in
      let handled = ((try? result.get()) as? Bool) == true
      MainActor.assumeIsolated { completion(handled) }
    }
  }

  /// Anchors and draws the marks, one colour per type.
  public func setMarks(
    _ marks: [QuoteMark], colors: [String: String], completion: @escaping @MainActor (MarksResult) -> Void = { _ in }
  ) {
    surface.busy()
    let list: [[String: Any]] = marks.map { mark in
      var entry = mark.selector.message
      entry["seq"] = mark.seq
      entry["type"] = mark.type
      return entry
    }
    call("return __termdown.setMarks(marks, colors)", ["marks": list, "colors": colors]) { value in
      let body = value as? [String: Any]
      let unmatched = (body?["unmatched"] as? [NSNumber])?.map(\.intValue) ?? []
      completion(MarksResult(unmatched: unmatched, drawn: (body?["supported"] as? Bool) == true))
    }
  }

  public func marksInSelection(completion: @escaping @MainActor ([Int]) -> Void) {
    call("return __termdown.marksInSelection()") { value in
      completion((value as? [NSNumber])?.map(\.intValue) ?? [])
    }
  }

  public func selectionText(completion: @escaping @MainActor (String) -> Void) {
    call("return __termdown.selectionText()") { completion($0 as? String ?? "") }
  }

  public func selectAll() {
    surface.busy()
    call("return __termdown.selectAll()") { [weak self] in self?.reportSelection($0) }
  }

  /// The reviewer's selection after their own action: a release or select-all. The page's own selection changes are
  /// never reported.
  private func reportSelection(_ value: Any?) {
    let body = value as? [String: Any]
    let selector = (body?["selector"] as? [String: Any]).flatMap(QuoteSelector.init(message:))
    onSelection(selector, body?["text"] as? String ?? "")
  }

  public func clearSelection() {
    surface.busy()
    call("__termdown.clearSelection()")
  }

  // MARK: Messages

  func received(_ body: Any) {
    guard let message = body as? [String: Any], let kind = message["kind"] as? String else { return }
    switch kind {
    case "metrics":
      reportMetrics(message["metrics"])
    default:
      break
    }
  }

  // MARK: Navigation

  /// Whether `url` is the link the reviewer just clicked. A match is used up, so it starts one navigation only.
  func takeClick(_ url: URL?) -> Bool {
    guard let link = clickedLink, let url, Date().timeIntervalSince(link.at) < Self.clickGrace,
      link.url.absoluteString == url.absoluteString
    else { return false }
    clickedLink = nil
    return true
  }

  func decide(_ url: URL?, isMainFrame: Bool) -> NavigationDecision {
    NavigationPolicy.decide(
      url, isMainFrame: isMainFrame, current: webView.url ?? file, root: root,
      userInitiated: isMainFrame && takeClick(url), canLeave: canLeave(), appLinks: appLinks())
  }

  public func webView(
    _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
    decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
  ) {
    // A navigation with no target frame asks for a new window, which `createWebViewWith` decides.
    guard let target = navigationAction.targetFrame else { return decisionHandler(.allow) }
    let decision = decide(navigationAction.request.url, isMainFrame: target.isMainFrame)
    decisionHandler(decision == .allow ? .allow : .cancel)
    if decision != .allow, decision != .cancel { onNavigation(decision, navigationAction.request.url) }
  }

  public func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
    if let url = webView.url, url.isFileURL { file = url.standardizedFileURL }
  }

  public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    isLoaded = true
    if let point = restoreScroll {
      restoreScroll = nil
      let arguments: [String: Any] = ["x": Double(point.x), "y": Double(point.y)]
      call("return __termdown.scrollTo(x, y)", arguments) { [weak self] in self?.reportMetrics($0) }
      // Images and fonts can still move things after load; put the scroll back once more when they have.
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
        MainActor.assumeIsolated {
          self?.call("return __termdown.scrollTo(x, y)", arguments) { [weak self] in self?.reportMetrics($0) }
        }
      }
    } else {
      call("return __termdown.metrics()") { [weak self] in self?.reportMetrics($0) }
    }
    surface.loaded()
    onLoaded(webView.url)
  }

  public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    failed(error)
  }

  public func webView(
    _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error
  ) {
    failed(error)
  }

  private func failed(_ error: Error) {
    let code = (error as NSError).code
    // A cancelled navigation (ours, or a newer load replacing it) is not a failure.
    guard code != NSURLErrorCancelled, code != 102 else { return }
    onFailed(error.localizedDescription)
  }

  public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    hasStopped = true
    onStopped()
  }

  // MARK: Windows and dialogs

  /// A link that asks for a new window opens where a plain link would: here, or in its own app.
  public func webView(
    _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
    for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures
  ) -> WKWebView? {
    let url = navigationAction.request.url
    let decision = decide(url, isMainFrame: true)
    if decision == .allow, let url, url.isFileURL {
      load(url)
    } else if decision != .cancel {
      onNavigation(decision, url)
    }
    return nil
  }

  /// The camera, the microphone and the screen are never the page's.
  public func webView(
    _ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
    initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
    decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void
  ) {
    decisionHandler(.deny)
  }

  /// Nor are files: a file input opens no panel.
  public func webView(
    _ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo,
    completionHandler: @escaping @MainActor ([URL]?) -> Void
  ) {
    completionHandler(nil)
  }

  /// Nobody can answer a page's alert, confirm or prompt here: they return at once, as if dismissed.
  public func webView(
    _ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
    completionHandler: @escaping @MainActor () -> Void
  ) {
    completionHandler()
  }

  public func webView(
    _ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
    completionHandler: @escaping @MainActor (Bool) -> Void
  ) {
    completionHandler(false)
  }

  public func webView(
    _ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
    initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (String?) -> Void
  ) {
    completionHandler(nil)
  }
}

/// The content rule list that keeps pages off the network: every request to a web, socket or FTP address is blocked,
/// whatever loads it (an image, a fetch, a frame, a WebSocket). Compiled once per process into a temporary store.
@MainActor
enum OfflineRules {
  static let source = """
    [
      {"trigger": {"url-filter": "^https?://"}, "action": {"type": "block"}},
      {"trigger": {"url-filter": "^wss?://"}, "action": {"type": "block"}},
      {"trigger": {"url-filter": "^ftp://"}, "action": {"type": "block"}}
    ]
    """
  private static var compiled: WKContentRuleList?
  private static var waiting: [@MainActor (WKContentRuleList?) -> Void] = []

  static func load(_ completion: @escaping @MainActor (WKContentRuleList?) -> Void) {
    if let compiled { return completion(compiled) }
    waiting.append(completion)
    guard waiting.count == 1 else { return }
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
      "termdown-rules-\(getpid())", isDirectory: true)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let store: WKContentRuleListStore? = WKContentRuleListStore(url: folder)
    guard let store else { return finish(nil, folder: folder) }
    store.compileContentRuleList(forIdentifier: "termdown-offline", encodedContentRuleList: source) { list, _ in
      let box = RulesResult(list: list)
      MainActor.assumeIsolated { finish(box.list, folder: folder) }
    }
  }

  /// Hands the list to everyone waiting. The compiled file is mapped into memory by now, so its folder can go.
  private static func finish(_ list: WKContentRuleList?, folder: URL) {
    compiled = list
    let callbacks = waiting
    waiting = []
    try? FileManager.default.removeItem(at: folder)
    for callback in callbacks { callback(list) }
  }
}

private struct RulesResult: @unchecked Sendable {
  var list: WKContentRuleList?
}

struct ScriptResult: @unchecked Sendable {
  var value: Any?
}

/// Holds the page weakly, since the content controller keeps its handlers alive.
private final class MessageProxy: NSObject, WKScriptMessageHandler {
  weak var page: WebPage?

  func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
    let body = ScriptResult(value: message.body)
    MainActor.assumeIsolated { page?.received(body.value as Any) }
  }
}
