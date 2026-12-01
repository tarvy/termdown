import Foundation
import Testing

@testable import TermDownCore

@Suite struct PaneFilesTests {
  let files: Set<String> = [
    "/vault/CLAUDE.md", "/vault/lp/training/day-1/thread.md", "/vault/lp/training/day-2/run.md",
    "/vault/lp/notes.md", "/vault/other/README.md", "/home/me/plan.md",
  ]

  func rank(
    _ text: String, directories: [String] = ["/vault/lp/training", "/vault"], touched: [PaneFiles.Touched] = [],
    search: ([String], Set<String>) -> [String: String] = { _, _ in [:] }
  ) -> [PaneFile] {
    PaneFiles.rank(
      text: text, directories: directories, touched: touched, home: "/home/me", exists: { files.contains($0) },
      resolve: { $0 }, search: search)
  }

  @Test func filesNamedOnScreenComeFirstTheLastNamedOnTop() {
    let ranked = rank("Loaded ../../CLAUDE.md\nwrote day-2/run.md, then (~/plan.md).\nsee /vault/lp/notes.md")
    #expect(ranked.map(\.path) == ["/vault/lp/notes.md", "/home/me/plan.md", "/vault/lp/training/day-2/run.md", "/vault/CLAUDE.md"])
    #expect(ranked.allSatisfy { $0.why == .onScreen })
  }

  @Test func aFileNamedTwiceIsListedOnceWhereItWasNamedLast() {
    #expect(rank("day-2/run.md then /vault/lp/notes.md then day-2/run.md").map(\.path) == [
      "/vault/lp/training/day-2/run.md", "/vault/lp/notes.md",
    ])
  }

  @Test func thenWhatTheSessionEditedThenWhatItReadNewestFirst() {
    let touched = [
      PaneFiles.Touched(path: "/vault/lp/notes.md", wrote: false),
      PaneFiles.Touched(path: "/vault/lp/training/day-1/thread.md", wrote: true),
      PaneFiles.Touched(path: "/vault/CLAUDE.md", wrote: false),
      PaneFiles.Touched(path: "/vault/lp/training/day-2/run.md", wrote: true),
      PaneFiles.Touched(path: "/vault/gone.md", wrote: true),
    ]
    let ranked = rank("nothing named here", touched: touched)
    #expect(ranked == [
      PaneFile(path: "/vault/lp/training/day-2/run.md", why: .edited),
      PaneFile(path: "/vault/lp/training/day-1/thread.md", why: .edited),
      PaneFile(path: "/vault/CLAUDE.md", why: .read),
      PaneFile(path: "/vault/lp/notes.md", why: .read),
    ])
    #expect(rank("see notes.md", directories: ["/vault/lp"], touched: touched).first == PaneFile(path: "/vault/lp/notes.md", why: .onScreen))
  }

  @Test func aPartialPathMatchesATouchedFileElseIsSearchedFor() {
    let touched = [PaneFiles.Touched(path: "/vault/lp/training/day-1/thread.md", wrote: false)]
    #expect(rank("(day-1/thread.md)", directories: ["/vault"], touched: touched).map(\.path) == ["/vault/lp/training/day-1/thread.md"])
    var asked: Set<String> = []
    let found = rank("in training/day-2/run.md", directories: ["/vault"]) { _, suffixes in
      asked = suffixes
      return ["training/day-2/run.md": "/vault/lp/training/day-2/run.md"]
    }
    #expect(asked == ["training/day-2/run.md"])
    #expect(found == [PaneFile(path: "/vault/lp/training/day-2/run.md", why: .onScreen)])
  }

  @Test func aBareNameThatResolvesNowhereIsNotSearchedFor() {
    var searched = false
    let ranked = rank("see README.md and missing.md and notes.mdx", directories: ["/vault"]) { _, _ in
      searched = true
      return ["README.md": "/vault/other/README.md"]
    }
    #expect(ranked.isEmpty)
    #expect(!searched)
  }

  @Test func readsTheSessionAndItsTranscript() throws {
    let claude = FileManager.default.temporaryDirectory.appendingPathComponent("claude-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: claude) }
    let sessions = claude.appendingPathComponent("sessions")
    let project = claude.appendingPathComponent("projects/-vault")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    try #"{"pid":42,"sessionId":"abc","cwd":"/vault"}"#.write(
      to: sessions.appendingPathComponent("42.json"), atomically: true, encoding: .utf8)
    func call(_ name: String, _ path: String) -> String {
      #"{"type":"assistant","cwd":"/vault","message":{"content":[{"type":"tool_use","name":"\#(name)","input":{"file_path":"\#(path)"}}]}}"#
    }
    let lines = [
      call("Read", "/vault/a.md"), call("Write", "/vault/b.md"), call("Read", "/vault/code.swift"),
      call("Bash", "/vault/c.md"), "not json .md \"tool_use\"", call("Edit", "/vault/d.markdown"),
      #"{"type":"user","cwd":"/vault/lp/training","message":{"content":"hi"}}"#,
    ]
    try lines.joined(separator: "\n").write(
      to: project.appendingPathComponent("abc.jsonl"), atomically: true, encoding: .utf8)

    let session = try #require(PaneFiles.session(pids: [7, 42], claudeDirectory: claude))
    #expect(session.id == "abc")
    #expect(session.directory == "/vault")
    #expect(PaneFiles.session(pids: [7], claudeDirectory: claude) == nil)
    let transcript = PaneFiles.transcript(sessionID: "abc", claudeDirectory: claude)
    #expect(transcript.touched == [
      PaneFiles.Touched(path: "/vault/a.md", wrote: false), PaneFiles.Touched(path: "/vault/b.md", wrote: true),
      PaneFiles.Touched(path: "/vault/d.markdown", wrote: true),
    ])
    #expect(transcript.directory == "/vault/lp/training")
  }

  @Test func searchFindsAPartialPathUnderTheRootsAndSkipsGit() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("vault-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    for folder in ["a/day-1", ".git/day-1"] {
      try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
      try "x".write(to: root.appendingPathComponent(folder).appendingPathComponent("thread.md"), atomically: true, encoding: .utf8)
    }
    let hits = PaneFiles.search([root.path], ["day-1/thread.md", "day-9/none.md"])
    #expect(hits.count == 1)
    #expect(hits["day-1/thread.md"]?.hasSuffix("/a/day-1/thread.md") == true)
  }
}
