import CryptoKit
import Foundation

public struct SupportPaths: Sendable {
  public let home: URL

  public init(home: URL) {
    self.home = home
  }

  public var root: URL {
    home.appendingPathComponent("Library/Application Support/termdown", isDirectory: true)
  }

  public var cachesRoot: URL {
    home.appendingPathComponent("Library/Caches/termdown", isDirectory: true)
  }

  public var configFile: URL { root.appendingPathComponent("config.json") }
  public var handlerLog: URL { root.appendingPathComponent("handler.log") }
  public var viewersDirectory: URL { root.appendingPathComponent("viewers", isDirectory: true) }
  public var viewerLog: URL { root.appendingPathComponent("viewer.log") }
  public var openLock: URL { root.appendingPathComponent("open.lock") }
  public var configLock: URL { root.appendingPathComponent("config.lock") }
  public var editLock: URL { root.appendingPathComponent("edit.lock") }
  public var serverCache: URL { cachesRoot.appendingPathComponent("servers.json") }
  public var serverCacheLock: URL { root.appendingPathComponent("servers.lock") }
  public var mirrorRoot: URL { cachesRoot.appendingPathComponent("remote", isDirectory: true) }
  public var remoteRecordsDirectory: URL { root.appendingPathComponent("remote", isDirectory: true) }
  public var buffersDirectory: URL { root.appendingPathComponent("buffers", isDirectory: true) }
  public var reviewsDirectory: URL { root.appendingPathComponent("reviews", isDirectory: true) }
  public var editorsDirectory: URL { root.appendingPathComponent("editors", isDirectory: true) }
  public var neovimPlugin: URL { root.appendingPathComponent("nvim/termdown.lua") }
  public var neovimSocketsDirectory: URL { root.appendingPathComponent("nvim-sockets", isDirectory: true) }

  public var installedApp: URL {
    home.appendingPathComponent("Applications/TermDown.app", isDirectory: true)
  }

  public func viewerSocket(block: String) -> URL {
    let digest = SHA256.hash(data: Data(block.utf8))
    let name = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    return viewersDirectory.appendingPathComponent("\(name).sock")
  }

  public func neovimControlSocket(id: String) -> URL {
    neovimSocketsDirectory.appendingPathComponent("\(id).sock")
  }

  public func neovimFiles(id: String) -> URL {
    neovimSocketsDirectory.appendingPathComponent("\(id).files")
  }
}
