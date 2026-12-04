import Testing

@testable import TermDownCore

@Suite struct RemotePathTests {
  let home = "/home/sample"
  let directory = "/home/sample/work"

  @Test func refusesWhatALocalOpenRefuses() {
    #expect(RemotePath.refusal("/home/sample/a.md", host: "build-host") == nil)
    #expect(RemotePath.refusal("/home/sample/a.MARKDOWN", host: "build-host") == nil)
    #expect(RemotePath.refusal("/home/sample/a.pdf", host: "build-host") == nil)
    #expect(
      RemotePath.refusal("/var/log/syslog", host: "build-host")
        == "termdown: not a Markdown, PDF or HTML file: build-host:/var/log/syslog")
    #expect(
      RemotePath.refusal("/home/sample/a.txt", host: "build-host")
        == "termdown: not a Markdown, PDF or HTML file: build-host:/home/sample/a.txt")
    #expect(
      RemotePath.refusal("/home/sample/page.html", host: "build-host")
        == "termdown: HTML pages on build-host cannot be previewed yet")
  }

  func absolute(_ path: String) -> String? {
    RemotePath.absolute(path, home: home, directory: directory)
  }

  @Test func keepsAbsolutePathsAndNormalisesThem() {
    #expect(absolute("/srv/a.md") == "/srv/a.md")
    #expect(absolute("/srv//x/../a.md") == "/srv/a.md")
    #expect(absolute("/../a.md") == "/a.md")
  }

  @Test func expandsTheHome() {
    #expect(absolute("~") == "/home/sample")
    #expect(absolute("~/notes/a.md") == "/home/sample/notes/a.md")
    #expect(absolute("~/notes/../a.md") == "/home/sample/a.md")
  }

  @Test func joinsRelativePathsToTheWorkingDirectory() {
    #expect(absolute("a.md") == "/home/sample/work/a.md")
    #expect(absolute("./docs/a.md") == "/home/sample/work/docs/a.md")
    #expect(absolute("../a.md") == "/home/sample/a.md")
  }

  @Test func treatsAnotherUsersHomeAsRelative() {
    #expect(absolute("~other/a.md") == "/home/sample/work/~other/a.md")
  }

  @Test func keepsSpacesAndNonASCII() {
    #expect(absolute("~/my notes/été.md") == "/home/sample/my notes/été.md")
  }

  @Test func needsTheFactsItUses() {
    #expect(RemotePath.absolute("~/a.md", home: nil, directory: directory) == nil)
    #expect(RemotePath.absolute("a.md", home: home, directory: nil) == nil)
    #expect(RemotePath.absolute("/a.md", home: nil, directory: nil) == "/a.md")
  }
}
