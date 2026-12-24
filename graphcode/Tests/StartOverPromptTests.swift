import Foundation
import Testing

@testable import GraphcodeKit
@testable import graphcode

/// Opening a loop whose conversation had been deleted relaunched it on its first prompt with
/// nobody asking for that, so finished work was started again. These run the pane's script
/// against a `zmx` whose every attach dies at once, as a resume of a deleted conversation does.
@Suite
struct StartOverPromptTests {
  private struct Outcome {
    var attaches: [String]
    var keptID: Bool
    var output: String
  }

  private func open(answering input: String, sessionAppears: Bool = false) throws -> Outcome {
    let nodeID = UUID()
    let name = SurfaceRef(id: nodeID, launchesClaudeCode: true).zmxSessionName
    let view = GhosttyTerminalView(
      surfaceID: nodeID, sessionName: name, launchesClaudeCode: true, backend: .claudeCode,
      loopType: .sketch, initialPrompt: "the prompt", workingDirectory: "/tmp",
      projectPath: "/tmp", onProcessExited: { _ in })
    SessionIDStore.save("dead-id", forNodeID: nodeID)
    defer { SessionIDStore.remove(forNodeID: nodeID) }
    let script = try #require(
      view.localResumeOrFreshCommand(agentLaunch: ["claude", "the prompt"])?.last)

    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("start-over-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let zmx = root.appendingPathComponent("zmx")
    let calls = root.appendingPathComponent("calls")
    try """
    #!/bin/sh
    if [ "$1" = get ]; then \(sessionAppears ? "[ -s '\(calls.path)' ]" : "false"); exit; fi
    echo "$*" >> '\(calls.path)'
    exit 1
    """.write(to: zmx, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: zmx.path)

    let shell = Process()
    shell.executableURL = URL(fileURLWithPath: "/bin/sh")
    shell.arguments = [
      "-c", script.replacingOccurrences(of: ZmxLocator.binaryURL.path, with: zmx.path),
    ]
    let stdin = Pipe()
    let transcript = root.appendingPathComponent("output")
    FileManager.default.createFile(atPath: transcript.path, contents: nil)
    shell.standardInput = stdin
    shell.standardOutput = try FileHandle(forWritingTo: transcript)
    try shell.run()
    stdin.fileHandleForWriting.write(Data(input.utf8))
    try stdin.fileHandleForWriting.close()
    shell.waitUntilExit()

    return Outcome(
      attaches: ((try? String(contentsOf: calls, encoding: .utf8)) ?? "")
        .split(separator: "\n").map(String.init),
      keptID: SessionIDStore.load(forNodeID: nodeID) != nil,
      output: (try? String(contentsOf: transcript, encoding: .utf8)) ?? "")
  }

  @Test
  func closingThePaneStartsNothingAndKeepsTheSavedID() throws {
    let outcome = try open(answering: "")
    #expect(outcome.output.contains(StartOverPrompt.notice))
    #expect(outcome.attaches.count == 1)
    #expect(outcome.attaches.first?.contains("--resume") == true)
    #expect(outcome.keptID)
  }

  @Test
  func anythingButYesStartsNothing() throws {
    let outcome = try open(answering: "\nn\nhello there\n")
    #expect(outcome.attaches.count == 1)
    #expect(outcome.keptID)
  }

  @Test
  func yesStartsOverOnTheFirstPrompt() throws {
    let outcome = try open(answering: "y\n")
    #expect(outcome.attaches.count == 2)
    #expect(outcome.attaches.last?.contains("the prompt") == true)
    #expect(!outcome.keptID)
  }

  @Test
  func aSessionThatAppearedWhileAskingIsJoined() throws {
    let outcome = try open(answering: "y\n", sessionAppears: true)
    #expect(outcome.attaches.count == 2)
    #expect(outcome.attaches.last?.contains("the prompt") == false)
    #expect(outcome.keptID)
  }

  @Test
  func theRemotePaneAsksBeforeItDropsTheIDOrLaunches() throws {
    let nodeID = UUID()
    let location = RemoteProjectLocation(user: "dev", host: "box", remotePath: "/home/dev/widget")
    let view = GhosttyTerminalView(
      surfaceID: nodeID,
      sessionName: SurfaceRef(id: nodeID, launchesClaudeCode: true).zmxSessionName,
      launchesClaudeCode: true, backend: .claudeCode, loopType: .sketch,
      initialPrompt: "the prompt", workingDirectory: nil, projectPath: location.projectPath,
      onProcessExited: { _ in })
    let script = try #require(view.remoteCommand(at: location, settings: GraphcodeSettings()).last)
    let asked = try #require(script.range(of: "read -r gc_yes || exit 255"))
    let dropped = try #require(script.range(of: "\(nodeID.uuidString).id \"$gc_ran\""))
    let launched = try #require(script.range(of: "connect fresh"))
    #expect(asked.upperBound < dropped.lowerBound)
    #expect(dropped.upperBound < launched.lowerBound)
  }
}
