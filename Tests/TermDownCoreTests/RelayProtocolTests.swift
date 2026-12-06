import Foundation
import Testing

@testable import TermDownCore

@Suite struct RelayProtocolTests {
  @Test func encodesTypeLengthPayload() {
    #expect(RelayFrame(.input, Data([0x61, 0x62])).encoded == Data([0x10, 0, 0, 0, 2, 0x61, 0x62]))
  }

  @Test func readsAFrameSplitAtEveryOffset() throws {
    let bytes = RelayFrame(.hello, Data("{}".utf8)).encoded + RelayFrame(.input, Data("abc".utf8)).encoded
    for cut in 0...bytes.count {
      var reader = RelayFrameReader(expectsHelloFirst: true)
      let frames = try reader.feed(bytes.prefix(cut)) + reader.feed(bytes.dropFirst(cut))
      #expect(frames == [RelayFrame(.hello, Data("{}".utf8)), RelayFrame(.input, Data("abc".utf8))])
    }
  }

  @Test func rejectsUnknownTypeOversizeAndNonHelloFirst() {
    var a = RelayFrameReader(expectsHelloFirst: false)
    #expect(throws: RelayFrameError.unknownType(0x7f)) { try a.feed(Data([0x7f, 0, 0, 0, 0])) }
    var b = RelayFrameReader(expectsHelloFirst: false)
    #expect(throws: RelayFrameError.tooLarge(1_048_577)) { try b.feed(Data([0x10, 0, 0x10, 0, 0x01])) }
    var c = RelayFrameReader(expectsHelloFirst: true)
    #expect(throws: RelayFrameError.notHelloFirst) { try c.feed(RelayFrame(.input, Data()).encoded) }
    var d = RelayFrameReader(expectsHelloFirst: true)
    #expect(throws: RelayFrameError.helloTooLarge(4097)) { try d.feed(Data([0x01, 0, 0, 0x10, 0x01])) }
  }

  /// The limits themselves are allowed: a payload of exactly 1 MiB, a HELLO of exactly 4096 bytes.
  @Test func acceptsFramesAtTheLimits() throws {
    var a = RelayFrameReader(expectsHelloFirst: false)
    let full = Data(repeating: 0x61, count: RelayProtocol.maxPayload)
    #expect(try a.feed(RelayFrame(.output, full).encoded) == [RelayFrame(.output, full)])
    var b = RelayFrameReader(expectsHelloFirst: true)
    let hello = Data(repeating: 0x20, count: RelayProtocol.helloLimit)
    #expect(try b.feed(RelayFrame(.hello, hello).encoded) == [RelayFrame(.hello, hello)])
  }

  @Test func aProbeResultWithNoSessionCarriesNull() throws {
    let result = RemoteProbeResult(
      sessionID: nil, sessionDirectory: nil, transcriptDirectory: nil, touched: [], directories: [], files: [:],
      search: [:])
    let json = RelayControl.probeResult(result).json
    #expect(String(decoding: json, as: UTF8.self).contains(#""session":null"#))
    #expect(try RelayControl(json: json) == .probeResult(result))
    let fromHelper = Data(
      #"{"type":"probe-result","session":null,"touched":[],"directories":[],"files":{},"search":{}}"#.utf8)
    #expect(try RelayControl(json: fromHelper) == .probeResult(result))
  }

  @Test func rejectsAnUnknownControlType() {
    #expect(throws: DecodingError.self) { try RelayControl(json: Data(#"{"type":"reboot"}"#.utf8)) }
  }

  @Test func chunksDataAt64KiB() {
    let frames = RelayProtocol.dataFrames(.output, Data(repeating: 7, count: 65_536 * 2 + 1))
    #expect(frames.map(\.payload.count) == [65_536, 65_536, 1])
    #expect(frames.allSatisfy { $0.type == .output })
  }

  @Test func helloChecks() throws {
    let json =
      #"{"protocol":1,"role":"relay","id":"p1","token":"aa","helper":"1a2b3c4d","python":"3.12.3","rows":48,"cols":120,"xpx":1680,"ypx":1344,"term":"xterm-rex","rex_block":"block:sample-1","home":"/home/sample","file":{"path":"/home/sample/a.md","exists":true,"size":10,"mtime_ns":5}}"#
    let hello = try JSONDecoder().decode(RelayHello.self, from: Data(json.utf8))
    #expect(hello.rexBlock == "block:sample-1" && hello.file?.mtimeNs == 5)
    #expect(RelayExpectation(id: "p1", role: "relay", token: "aa").check(hello) == nil)
    #expect(RelayExpectation(id: "p1", role: "relay", token: "ab").check(hello) == .token)
    #expect(RelayExpectation(id: "p2", role: "relay", token: "aa").check(hello) == .id)
    #expect(RelayExpectation(id: "p1", role: "probe", token: "aa").check(hello) == .role)
    var old = hello
    old.protocolVersion = 2
    #expect(RelayExpectation(id: "p1", role: "relay", token: "aa").check(old) == .protocolVersion)
  }

  @Test func controlMessagesUseFlatJSONWithType() throws {
    let resize = RelayControl.resize(rows: 10, cols: 20, xpx: 30, ypx: 40)
    let object = try JSONSerialization.jsonObject(with: resize.json) as? [String: Any]
    #expect(object?["type"] as? String == "resize" && object?["cols"] as? Int == 20)
    let all: [RelayControl] = [
      resize, .watch(paths: ["/home/sample/a b.md"]), .changed(path: "/a", size: 3, mtimeNs: 9), .gone(path: "/a"),
      .ping(seq: 1), .pong(seq: 1), .bye(reason: "quit", message: nil),
      .probe(
        RemoteProbeRequest(
          pids: [4], directories: ["/d"], home: "/home/sample", tokens: ["a.md"], claudeDir: nil, searchTime: 1,
          transcriptTail: 12_000_000)),
      .probeResult(
        RemoteProbeResult(
          sessionID: "s", sessionDirectory: "/d", transcriptDirectory: nil,
          touched: [.init(path: "/d/a.md", wrote: true)],
          directories: ["/d"], files: ["/d/a.md": "/d/a.md"], search: [:])),
    ]
    for message in all { #expect(try RelayControl(json: message.json) == message) }
    let probeResult = try JSONSerialization.jsonObject(with: all.last!.json) as? [String: Any]
    #expect(probeResult?["type"] as? String == "probe-result")
    #expect((probeResult?["session"] as? [String: Any])?["id"] as? String == "s")
  }
}
