import Foundation
import Testing

@testable import TermDownCore

@Suite struct RemoteMirrorTests {
  let mirror = RemoteMirror(root: URL(fileURLWithPath: "/Users/sample/Library/Caches/termdown/remote"), id: "p1")

  @Test func mapsRemotePathsUnderRoot() {
    #expect(
      mirror.localPath(forRemote: "/home/sample/my notes/plan é.md").path
        == "/Users/sample/Library/Caches/termdown/remote/p1/root/home/sample/my notes/plan é.md")
  }

  @Test func findsRelativeImagesOnceAndSkipsURLs() {
    let doc = """
      ![a](img/a.png) ![b](../shared/b.JPG "t") ![a again](img/a.png)
      ![web](https://example.net/x.png) ![data](data:image/png;base64,AA) [link](other.md)
      [ref]: img/c.webp
      <img src="img/d.svg"><picture><source srcset="img/e.png 2x, img/f.png 1x"></picture>
      ![not image](notes.txt)
      """
    #expect(
      RemoteMirror.imageReferences(in: doc, documentPath: "/home/sample/p/docs/plan.md") == [
        "/home/sample/p/docs/img/a.png", "/home/sample/p/shared/b.JPG", "/home/sample/p/docs/img/c.webp",
        "/home/sample/p/docs/img/d.svg", "/home/sample/p/docs/img/e.png",
      ])
  }

  @Test func keepsSpacesAbsolutePathsAndTheLimit() {
    let doc = "![a](<my img/a b.png>) ![b](/srv/x/b.png) ![c](my%20img/c.png#frag) ![d](#top)"
    #expect(
      RemoteMirror.imageReferences(in: doc, documentPath: "/h/p/plan é.md") == [
        "/h/p/my img/a b.png", "/srv/x/b.png", "/h/p/my img/c.png",
      ])
    let many = (0..<150).map { "![i](i\($0).png)" }.joined(separator: " ")
    #expect(RemoteMirror.imageReferences(in: many, documentPath: "/h/p.md").count == 100)
  }

  @Test func localPathNeverEscapesTheMirror() {
    #expect(mirror.localPath(forRemote: "/a/../../../etc/x").path.hasSuffix("/p1/root/etc/x"))
    for path in ["/a/../../../etc/x", "/../..", "a/./b/../../../c", "//x//y/"] {
      #expect(mirror.localPath(forRemote: path).path.hasPrefix(mirror.directory.path + "/root"))
    }
    #expect(mirror.localPath(forRemote: "/a/b\u{0}c\nd").path.hasSuffix("/p1/root/a/b_c_d"))
  }

  @Test func imageReferencesCannotEscapeOrCarryControlCharacters() {
    let doc = "![a](../../../../x/a.png) ![b](%2e%2e/%2e%2e/b.png) ![c](x%00.png) ![d](x%0A.png) ![e](x%7F.png)"
    #expect(RemoteMirror.imageReferences(in: doc, documentPath: "/h/p/plan.md") == ["/x/a.png", "/b.png"])
  }

  @Test func groupsCopiesByDirectory() {
    let server = RexServer(
      label: "build-host", endpoint: "https://build-host.example.net", instanceID: "i", hostID: nil, apiRevision: 23,
      isLocal: false)
    let argv = RemoteMirror.copyArguments(
      server: server, remotePaths: ["/h/p/img/a.png", "/h/p/b.png", "/h/p/img/c.png"], mirror: mirror)
    #expect(
      argv == [
        [
          "-S", "build-host", "cp", ":/h/p/img/a.png", ":/h/p/img/c.png",
          mirror.localPath(forRemote: "/h/p/img").path + "/",
        ],
        ["-S", "build-host", "cp", ":/h/p/b.png", mirror.localPath(forRemote: "/h/p").path + "/"],
      ])
    #expect(
      RemoteMirror.singleCopyArguments(server: server, remotePath: "/h/p/b.png", mirror: mirror)
        == ["-S", "build-host", "cp", ":/h/p/b.png", mirror.localPath(forRemote: "/h/p").path + "/"])
  }

  @Test func createsPrivateDirectoryAndRemovesIt() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mirror-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let temp = RemoteMirror(root: root, id: "p2")
    try temp.create()
    let mode = try FileManager.default.attributesOfItem(atPath: temp.directory.path)[.posixPermissions] as? Int
    #expect(mode == 0o700)
    temp.remove()
    #expect(!FileManager.default.fileExists(atPath: temp.directory.path))
  }
}
