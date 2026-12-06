import Foundation
import TermDownCore

/// How long `termdown review` keeps trying while a freshly opened preview starts listening.
let reviewDeliveryWindow: TimeInterval = 5

enum ReviewCommand {
  static func run(_ arguments: [String]) -> Never {
    switch ReviewArguments.parse(arguments, knownHosts: OpenCommand.knownHosts(for: arguments)) {
    case .failure(let error):
      fail(error.description, status: 64)
    case .success(let review) where review.check:
      let file = URL(fileURLWithPath: review.file).standardizedFileURL
      let environment = ProcessInfo.processInfo.environment
      let caller = CallerPane.locate(environment: environment, rex: OpenCommand.rexExecutable())
      let ownTab = ownTabPreview(
        file: file.path, previews: OpenCommand.callerTabPreviews(callerBlock: caller?.block),
        callerBlock: caller?.block, callerProcesses: caller?.processes ?? [])
      let check = ReviewCheck(
        file: file.path, fileExists: FileManager.default.fileExists(atPath: file.path),
        rexSession: environment["REX_SESSION"], reviewIsLive: ReviewStore(draft: file).reviewIsLive(),
        previewHere: ownTab.here, connected: ownTab.connected, pane: caller?.block, staleBlock: caller?.staleBlock)
      print(check.text, terminator: "")
      exit(check.status)
    case .success(let review) where review.speedy && DocumentKind(url: URL(fileURLWithPath: review.file)) == .pdf:
      fail("termdown review --speedy takes Markdown drafts: review \(review.file) without --speedy", status: 64)
    case .success(let review) where review.remote.server != nil:
      do {
        // The preview opens without review, and its bar says so.
        let open = OpenArguments(
          file: review.file, server: review.remote.server, block: review.remote.block, session: review.remote.session)
        if try OpenCommand.openRemote(open, notice: RemoteOrigin.reviewNotice(host: review.remote.server ?? "")) {
          exit(0)
        }
        // This Mac's own server: the ordinary local review.
        runLocal(ReviewArguments(file: review.file, speedy: review.speedy))
      } catch {
        fail("\(error)", status: 1)
      }
    case .success(let review):
      runLocal(review)
    }
  }

  private static func runLocal(_ review: ReviewArguments) -> Never {
    if DocumentKind(url: URL(fileURLWithPath: review.file)) == .html {
      // The HTML viewer takes no messages, so review cannot be started in it from outside.
      fail(
        "termdown review does not take HTML pages yet: open the page with `termdown \(review.file)` and press m",
        status: 64)
    }
    do {
      let paths = currentPaths()
      let prepared = try OpenCommand.prepare(OpenArguments(file: review.file))
      let delivery = try openAndDeliverEdit(
        lock: paths.openLock, open: { try OpenCommand.open(prepared, requiresBlock: true) },
        deliver: { block in
          deliverWithRetry(window: reviewDeliveryWindow) {
            ViewerSocketClient.sendReview(
              path: prepared.file.path, speedy: review.speedy, to: paths.viewerSocket(block: block))
          }
        })
      switch delivery {
      case .noPreview: fail("could not find the preview block for \(review.file)", status: 1)
      case .unreachable: fail("could not reach the preview to start the review", status: 1)
      case .delivered: exit(0)
      }
    } catch {
      fail("\(error)", status: 1)
    }
  }
}
