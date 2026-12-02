import XCTest

@testable import TermDownCore

final class RexPaneDisplayTests: XCTestCase {
  private final class FakeRex: ProcessRunning, @unchecked Sendable {
    var clients: [String: Any]? = ["clients": []]
    /// One `block ls` answer per call; the last repeats.
    var blockAnswers: [[String: Any]?] = []
    var calls: [[String]] = []
    var timeouts: [TimeInterval?] = []

    func run(_ executable: String, _ arguments: [String], timeout: TimeInterval?) throws -> (
      status: Int32, stdout: Data, stderr: Data
    ) {
      calls.append(arguments)
      timeouts.append(timeout)
      let answer: [String: Any]?
      if arguments.starts(with: ["client", "ls"]) {
        answer = clients
      } else if arguments.starts(with: ["block", "ls"]) {
        let index = calls.filter { $0.starts(with: ["block", "ls"]) }.count - 1
        answer = blockAnswers.isEmpty ? nil : blockAnswers[min(index, blockAnswers.count - 1)]
      } else {
        answer = nil
      }
      guard let answer else { return (1, Data(), Data()) }
      return (0, try JSONSerialization.data(withJSONObject: answer), Data())
    }
  }

  private let environment = ["REX_SESSION": "session:1", "REX_BLOCK": "block:mine"]

  private func client(_ id: String, kind: String, transport: String) -> [String: Any] {
    ["client_id": id, "info": ["kind": kind], "principal": ["transport": transport]]
  }

  /// A remote host's session: another Mac's app (over the network) and the host's own app are both attached.
  private var bothApps: [String: Any] {
    [
      "clients": [
        client("client:host-app", kind: "app", transport: "unix"),
        client("client:mac-app", kind: "app", transport: "tailscale"),
      ]
    ]
  }

  private func blocks(_ entries: [(block: String, window: String?, owner: String?)]) -> [String: Any] {
    [
      "blocks": entries.map { entry -> [String: Any] in
        ["block_id": entry.block, "window_id": entry.window ?? NSNull(), "owner": entry.owner ?? NSNull()]
      }
    ]
  }

  private func probe(_ rex: FakeRex, environment: [String: String]? = nil, sleeps: Box? = nil) -> RexPaneDisplayProbe {
    let probe = RexPaneDisplayProbe(
      runner: rex, rexPath: "/opt/rex", environment: environment ?? self.environment,
      sleep: { sleeps?.value += $0 })
    probe.retryInterval = 0
    return probe
  }

  private final class Box: @unchecked Sendable { var value: TimeInterval = 0 }

  func testOnlyLocalAppsMeanThePaneIsShownHere() {
    let rex = FakeRex()
    rex.clients = [
      "clients": [
        client("client:app", kind: "app", transport: "unix"),
        client("client:cli", kind: "cli", transport: "tailscale"),
      ]
    ]
    let subject = probe(rex)
    XCTAssertEqual(subject.display(), .local)
    XCTAssertEqual(subject.display(), .local)
    XCTAssertEqual(rex.calls, [["client", "ls", "--json"]], "asked once, and a remote CLI is not an app")
    XCTAssertEqual(rex.timeouts, [1])
  }

  func testTheOwnerOfThePaneOrItsWindowDecides() {
    let rex = FakeRex()
    rex.clients = bothApps
    rex.blockAnswers = [
      blocks([
        ("block:agent", "window:w", "client:mac-app"), ("block:mine", "window:w", nil),
        ("block:host", "window:x", "client:host-app"),
      ])
    ]
    XCTAssertEqual(probe(rex).display(), .elsewhere, "not owned yet: its window's owner shows it")
    XCTAssertEqual(
      rex.calls.last, ["block", "ls", "-s", "session:1", "--json", "--short=false"])

    rex.blockAnswers = [blocks([("block:mine", "window:x", "client:host-app")])]
    XCTAssertEqual(probe(rex).display(), .local)
  }

  func testAnUnclaimedPaneIsAskedAboutAgainUntilTheWaitRunsOut() {
    let rex = FakeRex()
    rex.clients = bothApps
    rex.blockAnswers = [
      blocks([("block:mine", "window:w", nil)]), blocks([("block:mine", "window:w", "client:host-app")]),
    ]
    XCTAssertEqual(probe(rex).display(), .local, "claimed on the second look")

    rex.calls = []
    rex.blockAnswers = [blocks([("block:mine", nil, nil)])]
    let sleeps = Box()
    let waiting = probe(rex, sleeps: sleeps)
    waiting.claimWait = 0.05
    waiting.retryInterval = 0.01
    XCTAssertEqual(waiting.display(), .elsewhere, "still unclaimed: the terminal is followed")
    XCTAssertGreaterThan(rex.calls.count, 2)
    XCTAssertGreaterThan(sleeps.value, 0)
  }

  func testWhenRexCannotBeAskedThisMacsSettingsAreUsed() {
    let rex = FakeRex()
    rex.clients = nil
    XCTAssertEqual(probe(rex).display(), .local)
    rex.clients = bothApps
    rex.blockAnswers = [nil]
    XCTAssertEqual(probe(rex).display(), .local)
    let outside = FakeRex()
    XCTAssertEqual(probe(outside, environment: [:]).display(), .local)
    XCTAssertEqual(probe(outside, environment: ["REX_SESSION": "", "REX_BLOCK": "block:1"]).display(), .local)
    XCTAssertTrue(outside.calls.isEmpty, "outside Rex nothing is asked")
  }
}
