import Testing

@testable import TermDownCore

@Suite struct RemotePaneFactsTests {
  @Test func requestCarriesTokensOnce() {
    let request = RemotePaneFacts.request(
      text: "see docs/plan.md and docs/plan.md, ~/n.md", pids: [7], directories: ["/home/sample/p"],
      home: "/home/sample")
    #expect(request.tokens == ["docs/plan.md", "~/n.md"])
    #expect(request.transcriptTail == PaneFiles.transcriptTail)
  }

  @Test func ranksLikeALocalPane() {
    let result = RemoteProbeResult(
      sessionID: "abc", sessionDirectory: "/home/sample/p", transcriptDirectory: "/home/sample/p",
      touched: [
        .init(path: "/home/sample/p/edited.md", wrote: true), .init(path: "/home/sample/p/read.md", wrote: false),
      ],
      directories: ["/home/sample/p"],
      files: [
        "/home/sample/p/docs/plan.md": "/home/sample/p/docs/plan.md", "/home/sample/n.md": "/home/sample/n.md",
        "/home/sample/p/edited.md": "/home/sample/p/edited.md", "/home/sample/p/read.md": "/home/sample/p/read.md",
        "/home/sample/p/x/day-1/t.md": "/home/sample/p/x/day-1/t.md",
      ],
      search: ["day-1/t.md": "/home/sample/p/x/day-1/t.md"])
    let ranked = RemotePaneFacts.rank(text: "docs/plan.md\n./day-1/t.md\n~/n.md", result: result, home: "/home/sample")
    #expect(
      ranked.map(\.path) == [
        "/home/sample/n.md", "/home/sample/p/x/day-1/t.md", "/home/sample/p/docs/plan.md",
        "/home/sample/p/edited.md", "/home/sample/p/read.md",
      ])
    #expect(ranked.map(\.why) == [.onScreen, .onScreen, .onScreen, .edited, .read])
  }

  /// A file the helper did not find is left out, even when the pane names it or the transcript touched it.
  @Test func filesTheHostLacksAreLeftOut() {
    let result = RemoteProbeResult(
      sessionID: "abc", sessionDirectory: "/home/sample/p", transcriptDirectory: nil,
      touched: [.init(path: "/home/sample/p/gone.md", wrote: true)], directories: ["/home/sample/p"],
      files: ["/home/sample/p/here.md": "/home/sample/p/here.md"], search: [:])
    let ranked = RemotePaneFacts.rank(text: "here.md missing.md", result: result, home: "/home/sample")
    #expect(ranked.map(\.path) == ["/home/sample/p/here.md"])
  }

  /// Only the search hits for suffixes the ranking asks about are used; a stray key in the answer is not.
  @Test func searchHitsAreLimitedToTheSuffixesAskedFor() {
    let result = RemoteProbeResult(
      sessionID: nil, sessionDirectory: nil, transcriptDirectory: nil, touched: [], directories: ["/home/sample/p"],
      files: [
        "/home/sample/p/a/day-1/t.md": "/home/sample/p/a/day-1/t.md",
        "/home/sample/p/b/other/u.md": "/home/sample/p/b/other/u.md",
      ],
      search: ["day-1/t.md": "/home/sample/p/a/day-1/t.md", "other/u.md": "/home/sample/p/b/other/u.md"])
    let ranked = RemotePaneFacts.rank(text: "day-1/t.md", result: result, home: "/home/sample")
    #expect(ranked.map(\.path) == ["/home/sample/p/a/day-1/t.md"])
  }
}
