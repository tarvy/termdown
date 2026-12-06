import Foundation
import XCTest

@testable import TermDownCore

// Shared by the tests that run the remote helper against this Mac's python3.

let helperPython = "/usr/bin/python3"

func requirePython() throws {
  guard FileManager.default.isExecutableFile(atPath: helperPython) else {
    throw XCTSkip("\(helperPython) is not installed")
  }
}

/// A fresh directory to stand in for the remote user's home.
func makeHelperHome() throws -> URL {
  let home = FileManager.default.temporaryDirectory.appendingPathComponent("termdown-helper-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
  return home.resolvingSymlinksInPath()
}

/// Writes `RemoteHelper.script` to `home/.cache/termdown/<fileName>`, as termdown installs it.
@discardableResult
func writeHelper(home: URL) throws -> URL {
  let directory = home.appendingPathComponent(".cache/termdown")
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  let url = directory.appendingPathComponent(RemoteHelper.fileName)
  try Data(RemoteHelper.script.utf8).write(to: url)
  return url
}

/// Writes a token to `home/.cache/termdown/run/<id>.token` with `mode`, returning its path.
@discardableResult
func writeToken(home: URL, id: String, token: String, mode: Int = 0o600) throws -> String {
  let run = home.appendingPathComponent(".cache/termdown/run")
  try FileManager.default.createDirectory(
    at: run, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
  let path = run.appendingPathComponent("\(id).token").path
  try Data(token.utf8).write(to: URL(fileURLWithPath: path))
  try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
  return path
}

/// A listening TCP socket on `127.0.0.1` with a port the system picked.
func listen() throws -> (fd: Int32, port: Int) {
  let fd = socket(AF_INET, SOCK_STREAM, 0)
  guard fd >= 0 else { throw POSIXError(.EIO) }
  var address = sockaddr_in()
  address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
  address.sin_family = sa_family_t(AF_INET)
  address.sin_addr.s_addr = inet_addr("127.0.0.1")
  address.sin_port = 0
  var length = socklen_t(MemoryLayout<sockaddr_in>.size)
  let bound = withUnsafeMutablePointer(to: &address) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
      bind(fd, pointer, length) == 0 && Darwin.listen(fd, 16) == 0 && getsockname(fd, pointer, &length) == 0
    }
  }
  guard bound else {
    close(fd)
    throw POSIXError(.EADDRNOTAVAIL)
  }
  return (fd, Int(UInt16(bigEndian: address.sin_port)))
}

/// Accepts one connection on `listener`, or nil when none arrives before the deadline.
func acceptConnection(_ listener: Int32, deadline: TimeInterval = 5) -> Int32? {
  guard waitReadable(listener, deadline: deadline) else { return nil }
  let fd = accept(listener, nil, nil)
  return fd >= 0 ? fd : nil
}

/// The helper as a child of this process, with a pty as its stdin, stdout and stderr. The slave stays open in this
/// process until `closeChild` so that what the helper printed before it exited can still be read from the master.
struct HelperChild {
  let process: Process
  let master: Int32
  let slave: Int32
}

func spawnUnderPTY(arguments: [String], home: URL) throws -> HelperChild {
  var master: Int32 = -1
  var slave: Int32 = -1
  var size = winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0)
  guard openpty(&master, &slave, nil, nil, &size) == 0 else { throw POSIXError(.EIO) }
  _ = fcntl(master, F_SETFL, fcntl(master, F_GETFL) | O_NONBLOCK)
  let process = Process()
  process.executableURL = URL(fileURLWithPath: helperPython)
  process.arguments = [home.appendingPathComponent(".cache/termdown/\(RemoteHelper.fileName)").path] + arguments
  process.environment = [
    "HOME": home.path, "TERM": "xterm-rex", "REX_BLOCK": "block:sample-1", "PATH": "/usr/bin:/bin",
  ]
  let handle = FileHandle(fileDescriptor: slave, closeOnDealloc: false)
  process.standardInput = handle
  process.standardOutput = handle
  process.standardError = handle
  try process.run()
  return HelperChild(process: process, master: master, slave: slave)
}

func closeChild(_ child: HelperChild) {
  if child.process.isRunning { child.process.terminate() }
  _ = waitFor { !child.process.isRunning }
  close(child.master)
  close(child.slave)
}

/// Polls `condition` every 50 ms until it holds or `deadline` seconds pass.
func waitFor(_ deadline: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
  let end = Date().addingTimeInterval(deadline)
  while !condition() {
    if Date() >= end { return false }
    usleep(50_000)
  }
  return true
}

func waitReadable(_ fd: Int32, deadline: TimeInterval) -> Bool {
  var entry = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
  return poll(&entry, 1, Int32(deadline * 1000)) > 0
}

/// Reads frames from `fd` until `condition` holds for the frames read so far, or the deadline passes. Every frame read
/// is returned, including any that arrived after the condition was met.
func readFrames(
  fd: Int32, reader: inout RelayFrameReader, deadline: TimeInterval = 5, until condition: ([RelayFrame]) -> Bool
) throws -> [RelayFrame] {
  var frames: [RelayFrame] = []
  let end = Date().addingTimeInterval(deadline)
  var buffer = [UInt8](repeating: 0, count: 65_536)
  while !condition(frames) {
    let left = end.timeIntervalSinceNow
    guard left > 0, waitReadable(fd, deadline: left) else { break }
    let count = read(fd, &buffer, buffer.count)
    if count <= 0 { break }
    frames += try reader.feed(Data(buffer[0..<count]))
  }
  return frames
}

/// The first read on a new connection, which must start with HELLO.
func readFrames(fd: Int32, until condition: ([RelayFrame]) -> Bool) throws -> [RelayFrame] {
  var reader = RelayFrameReader(expectsHelloFirst: true)
  return try readFrames(fd: fd, reader: &reader, until: condition)
}

func sendFrame(_ fd: Int32, _ frame: RelayFrame) {
  writeAll(fd, frame.encoded)
}

func sendControl(_ fd: Int32, _ control: RelayControl) {
  sendFrame(fd, RelayFrame(.control, control.json))
}

func writeAll(_ fd: Int32, _ data: Data) {
  data.withUnsafeBytes { raw in
    var offset = 0
    while offset < raw.count {
      let written = write(fd, raw.baseAddress! + offset, raw.count - offset)
      if written <= 0 { return }
      offset += written
    }
  }
}

/// Reads what the helper wrote to its pty until `text` appears or the deadline passes, and returns all of it.
func readPTY(_ master: Int32, until text: String, deadline: TimeInterval = 5) -> String {
  var output = Data()
  var buffer = [UInt8](repeating: 0, count: 4096)
  _ = waitFor(deadline) {
    while true {
      let count = read(master, &buffer, buffer.count)
      if count <= 0 { break }
      output.append(contentsOf: buffer[0..<count])
    }
    return String(decoding: output, as: UTF8.self).contains(text)
  }
  return String(decoding: output, as: UTF8.self)
}

/// Runs the helper with a plain `Process` and collects its exit status and output.
func runHelper(_ arguments: [String], home: URL? = nil) throws -> (status: Int32, stdout: String, stderr: String) {
  let home = try home ?? makeHelperHome()
  let helper = try writeHelper(home: home)
  let process = Process()
  process.executableURL = URL(fileURLWithPath: helperPython)
  process.arguments = [helper.path] + arguments
  process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
  let out = Pipe()
  let err = Pipe()
  process.standardOutput = out
  process.standardError = err
  process.standardInput = FileHandle.nullDevice
  try process.run()
  let stdout = out.fileHandleForReading.readDataToEndOfFile()
  let stderr = err.fileHandleForReading.readDataToEndOfFile()
  process.waitUntilExit()
  return (process.terminationStatus, String(decoding: stdout, as: UTF8.self), String(decoding: stderr, as: UTF8.self))
}
