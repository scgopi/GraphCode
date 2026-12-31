import Foundation
import Testing

@testable import GraphcodeKit
@testable import graphcode

@Suite(.serialized)
struct SideChatTests {
  private func launch(_ id: UUID = UUID(), conversation: String? = "main-conv") -> SideChatLaunch {
    SideChatLaunch(
      id: id, parentID: UUID(), workingDirectory: NSTemporaryDirectory(),
      projectPath: "/tmp/project", engine: .copilotSDK, model: "default",
      conversationID: conversation, history: "Person: hi")
  }

  @Test
  func passesTheMainChatOnceAndThenItsOwn() {
    let launch = launch()
    let first = launch.arguments(briefPath: "/b.json", previous: nil)
    #expect(first.contains("--side-chat"))
    #expect(!first.contains("--resume"))
    #expect(!first.contains("--model"))
    let run = SideChatRun(engine: .claudeAgentSDK, model: "opus", conversationID: "side-conv")
    let next = launch.arguments(briefPath: "/b.json", previous: run)
    #expect(Array(next.suffix(4)) == ["--model", "opus", "--resume", "side-conv"])
    #expect(next.contains("claude"))
    #expect(launch.brief().fork?.conversationID == "main-conv")
  }

  @Test
  func historyKeepsTheNewestTurns() {
    let transcript = NodLog.monetization.transcript
    #expect(transcript.history(goal: "Ship").hasPrefix("The loop's goal: Ship\n\n"))
    let short = transcript.history(goal: nil, limit: 40)
    #expect(short.count < 100)
  }

  private func until(_ holds: () -> Bool) async -> Bool {
    for _ in 0..<300 {
      if holds() { return true }
      try? await Task.sleep(for: .milliseconds(50))
    }
    return holds()
  }

  @Test
  func theRuntimeRunsUnderTheLoopsNameAndEndsWithTheApp() async throws {
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("side-chat-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let script = folder.appendingPathComponent("graphcode-nod")
    try """
    #!/bin/sh
    printf '%s\\n' "$NOD_NODE_ID" "${ZMX_SESSION-none}" "$@" "direct=$NOD_DIRECT" > "$NOD_STATE/ran"
    cat > /dev/null
    touch "$NOD_STATE/ended"
    """.write(to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    NodRuntimeLocator.binaryOverride = script
    NodRuntimeLocator.rampOverride = true
    let launch = launch()
    let state = NodRuntimeLocator.stateDirectory(forNodeID: launch.id)
    defer {
      NodRuntimeLocator.binaryOverride = nil
      NodRuntimeLocator.rampOverride = nil
      try? FileManager.default.removeItem(at: folder)
      try? FileManager.default.removeItem(at: state)
    }

    let processes = SideChatProcesses()
    try processes.start(launch)
    try processes.start(launch)
    let ran = state.appendingPathComponent("ran")
    let brief = state.appendingPathComponent("side-chat.json")
    #expect(
      await until {
        (try? String(contentsOf: ran, encoding: .utf8))?.contains(brief.path + "\n") == true
      })
    let lines = try String(contentsOf: ran, encoding: .utf8).split(separator: "\n").map(String.init)
    #expect(Array(lines.prefix(2)) == [launch.parentID.uuidString, "none"])
    #expect(lines.contains(brief.path))
    #expect(lines.last == "direct=1")
    #expect(try Data(contentsOf: brief).range(of: Data("sideChat".utf8)) != nil)
    #expect(processes.isRunning(launch.id))

    processes.stop([launch.id])
    let ended = state.appendingPathComponent("ended")
    #expect(await until { FileManager.default.fileExists(atPath: ended.path) })
  }

  @Test
  func aBusyRuntimeEndsAfterItsQueueUnlessItIsOpenedAgain() async throws {
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("side-chat-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let script = folder.appendingPathComponent("graphcode-nod")
    try "#!/bin/sh\ncat > /dev/null\n".write(to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    NodRuntimeLocator.binaryOverride = script
    NodRuntimeLocator.rampOverride = true
    let launch = launch()
    let state = NodRuntimeLocator.stateDirectory(forNodeID: launch.id)
    let processes = SideChatProcesses()
    defer {
      processes.stop([launch.id])
      NodRuntimeLocator.binaryOverride = nil
      NodRuntimeLocator.rampOverride = nil
      try? FileManager.default.removeItem(at: folder)
      try? FileManager.default.removeItem(at: state)
    }
    try processes.start(launch)
    let events = state.appendingPathComponent(NodProtocol.eventsFileName)
    var log = NodLog()
    log.session()
    log.user("First", id: "u1")
    log.turn(1)
    log.user("Second", id: "u2")
    try log.jsonLines.write(to: events)
    processes.finish([launch.id], checkingEvery: .milliseconds(50))
    try await Task.sleep(for: .milliseconds(400))
    #expect(processes.isRunning(launch.id), "in the middle of a turn")

    log.endTurn(1)
    try log.jsonLines.write(to: events)
    try await Task.sleep(for: .milliseconds(400))
    #expect(processes.isRunning(launch.id), "a message still waits")

    try processes.start(launch)
    log.turn(2)
    log.endTurn(2)
    try log.jsonLines.write(to: events)
    try await Task.sleep(for: .milliseconds(400))
    #expect(processes.isRunning(launch.id), "it was opened again")

    processes.finish([launch.id], checkingEvery: .milliseconds(50))
    #expect(await until { !processes.isRunning(launch.id) })
  }

  @Test
  func aRuntimeThatCannotStartSaysWhy() async throws {
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("side-chat-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let script = folder.appendingPathComponent("graphcode-nod")
    try "#!/bin/sh\necho 'graphcode-nod: no key' >&2\nexit 1\n"
      .write(to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    NodRuntimeLocator.binaryOverride = script
    NodRuntimeLocator.rampOverride = true
    let launch = launch()
    defer {
      NodRuntimeLocator.binaryOverride = nil
      NodRuntimeLocator.rampOverride = nil
      try? FileManager.default.removeItem(at: folder)
      try? FileManager.default.removeItem(
        at: NodRuntimeLocator.stateDirectory(forNodeID: launch.id))
    }
    let processes = SideChatProcesses()
    try processes.start(launch)
    await #expect(throws: NodControlError.unreachable("graphcode-nod: no key")) {
      try await processes.waitUntilListening(launch.id)
    }
  }
}
