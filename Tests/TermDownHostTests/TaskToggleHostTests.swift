import Foundation
import TermDownCore
import TermDownDocument
import TermDownInteraction
import TermDownLayout
import XCTest

@testable import TermDownHost

@MainActor
final class TaskToggleHostTests: XCTestCase {
  private func request(_ fixture: HostFixture, box index: Int) throws -> TaskToggleRequest {
    let page = try XCTUnwrap(fixture.host.interaction.layout)
    let boxes = page.targets.compactMap { area -> SourcePosition? in
      if case .task(_, _, let box) = area.target { return box }
      return nil
    }
    let shown = Array(page.prepared.source.utf8)
    let toggle = try XCTUnwrap(TaskToggle(source: shown, box: boxes[index]))
    return TaskToggleRequest(file: fixture.file, toggle: toggle, shown: shown)
  }

  private func disk(_ fixture: HostFixture) throws -> Data { try Data(contentsOf: fixture.file) }

  func testTheWriteChangesOnlyTheBoxAndTheWatcherRedraws() throws {
    let markdown = "# Tasks\r\n\r\n- [ ] one\r\n- [ ] two"
    let fixture = try HostFixture(markdown)
    try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: fixture.file.path)
    fixture.host.perform(.toggleTask(try request(fixture, box: 1)))
    XCTAssertEqual(try disk(fixture), Data("# Tasks\r\n\r\n- [ ] one\r\n- [x] two".utf8))
    let mode = try FileManager.default.attributesOfItem(atPath: fixture.file.path)[.posixPermissions] as? Int
    XCTAssertEqual(mode, 0o640, "the atomic replace keeps the file's permissions")
    XCTAssertEqual(fixture.host.interaction.source, markdown, "nothing redraws until the watcher reports the write")
    fixture.host.fileChanged()
    XCTAssertEqual(fixture.host.interaction.source, "# Tasks\r\n\r\n- [ ] one\r\n- [x] two")
    let leftovers = try FileManager.default.contentsOfDirectory(atPath: fixture.directory.url.path)
      .filter { $0.contains(".termdown-") }
    XCTAssertEqual(leftovers, [], "no temporary file is left beside it")
  }

  func testAFileChangedUnderTheBoxIsNotOverwritten() throws {
    let fixture = try HostFixture("- [ ] one\n- [ ] two\n")
    let pending = try request(fixture, box: 0)
    try Data("- [ ] one, being typed\n- [ ] two\n".utf8).write(to: fixture.file)
    fixture.host.perform(.toggleTask(pending))
    XCTAssertEqual(try disk(fixture), Data("- [ ] one, being typed\n- [ ] two\n".utf8))
    XCTAssertEqual(fixture.host.interaction.status.message?.text, ViewerInteraction.taskChangedMessage)
  }

  func testAMissingFileSaysSo() throws {
    let fixture = try HostFixture("- [ ] one\n")
    let pending = try request(fixture, box: 0)
    try FileManager.default.removeItem(at: fixture.file)
    fixture.host.perform(.toggleTask(pending))
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.file.path), "a toggle never recreates the file")
    XCTAssertEqual(fixture.host.interaction.status.message?.text, ViewerHost.cannotRead(fixture.file))
  }
}
