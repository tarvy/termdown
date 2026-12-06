import Foundation
import TermDownCore
import TermDownHost

func fail(_ message: String, status: Int32) -> Never {
  FileHandle.standardError.write(Data((message + "\n").utf8))
  exit(status)
}

let arguments = Array(CommandLine.arguments.dropFirst())

// Rex sets REX_BLOCK in a pane but not REX_SESSION, which every command that splits, reads or finds a pane needs.
if let session = RexSession.missing(
  environment: ProcessInfo.processInfo.environment, rex: { OpenCommand.rexExecutable() }, runner: ProcessRunner())
{
  setenv("REX_SESSION", session, 1)
}

switch arguments.first {
case nil, "--help", "-h":
  print(commandUsage)
case "-v", "--version":
  print("termdown \(termDownVersion)")
case "open":
  switch OpenArguments.parse(
    Array(arguments.dropFirst()), knownHosts: OpenCommand.knownHosts(for: arguments))
  {
  case .success(let open): OpenCommand.run(open)
  case .failure(let error): fail(error.description, status: 64)
  }
case "edit":
  EditCommand.run(Array(arguments.dropFirst()))
case "review":
  ReviewCommand.run(Array(arguments.dropFirst()))
case "config":
  ConfigCommand.run(Array(arguments.dropFirst()))
case "setup":
  await SetupCommand.setup()
case "uninstall":
  await SetupCommand.uninstall()
case "agents":
  AgentsCommand.run(Array(arguments.dropFirst()))
case "claude":
  ClaudeCommand.run(Array(arguments.dropFirst()))
case PaneFilesCommand.command:
  PaneFilesCommand.run(Array(arguments.dropFirst()))
case BridgeCommand.command:
  await BridgeCommand.run(Array(arguments.dropFirst()))
case RemotePreviewCommand.command:
  RemotePreviewCommand.run(Array(arguments.dropFirst()))
case "agent-guide":
  switch arguments.count > 1 ? arguments[1] : nil {
  case nil: print(agentGuide, terminator: "")
  case "review": print(reviewGuide(), terminator: "")
  case let topic?:
    fail("unknown topic: \(topic)\nusage: termdown agent-guide [\(agentGuideTopics.joined(separator: "|"))]", status: 64)
  }
case "doctor":
  DoctorCommand.run()
case "view":
  guard let view = ViewArguments(Array(arguments.dropFirst())) else {
    fail("usage: termdown view [--theme-source-block <block>] [--opener-block <block>] <file>", status: 64)
  }
  await ViewCommand.run(view)
case SVGRenderProcess.command:
  exit(SVGRenderProcess.serve(arguments: Array(arguments.dropFirst())))
case let file? where arguments.count == 1 && [.pdf, .html].contains(DocumentKind(url: URL(fileURLWithPath: file))):
  // `termdown file.pdf` or `termdown page.html` views it here, as `termdown view` does.
  guard FileManager.default.fileExists(atPath: file) else { fail("no such file: \(file)", status: 66) }
  await ViewCommand.run(ViewArguments([file])!)
case let command?:
  fail("unknown command: \(command)\n\n\(commandUsage)", status: 64)
}
