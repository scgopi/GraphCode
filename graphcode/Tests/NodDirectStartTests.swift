import Foundation
import Testing

@testable import GraphcodeKit
@testable import graphcode

@Suite
struct NodDirectStartTests {
  private let binary = URL(fileURLWithPath: "/Apps/Graph Code.app/nod/graphcode-nod")
  private let node = LoopNode(
    title: "Cap", loopType: .sketch, firstInstruction: "first line\nit's \"two\"", backend: .nod)

  private func here<T>(isPossible: Bool = true, _ work: () throws -> T) rethrows -> T {
    try NodRuntimeLocator.$rampHere.withValue(true) {
      try NodRuntimeLocator.$binaryHere.withValue(binary) {
        try NodDirectStart.$isPossibleHere.withValue(isPossible) { try work() }
      }
    }
  }

  private func folder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("direct-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
  }

  // MARK: The daemon's launch

  @Test
  func everyStartOfNodGoesWithoutAShell() throws {
    try here {
      let settings = GraphcodeSettings()
      let quiet = LoopNode(title: "Chat", loopType: .sketch, backend: .nod)
      for command in [
        try #require(ZmxSessionLauncher.arguments(forNode: node, settings: settings)),
        try #require(ZmxSessionLauncher.arguments(forNode: quiet, settings: settings)),
        try #require(
          ZmxSessionLauncher.resumeArguments(forNode: node, sessionID: "c", settings: settings)),
      ] {
        #expect(Array(command[2...5]) == ["-d", "--exec", "/usr/bin/env", "NOD_DIRECT=1"])
        #expect(command.contains(binary.path))
        #expect(command.contains { $0.hasPrefix("NOD_STATE=/") })
        #expect(!command.contains { $0.contains("zsh") || $0.hasPrefix("NOD_VARIABLES") })
      }
    }
  }

  @Test
  func theFirstMessageIsPassedAsWritten() throws {
    let command = try here {
      try #require(ZmxSessionLauncher.arguments(forNode: node, settings: GraphcodeSettings()))
    }
    #expect(command.contains { $0.contains("first line\nit's \"two\"") })
  }

  @Test
  func anOlderZmxStartsNodFromTheLoginShellAsBefore() throws {
    let command = try here(isPossible: false) {
      try #require(ZmxSessionLauncher.arguments(forNode: node, settings: GraphcodeSettings()))
    }
    #expect(!command.contains("--exec"))
    #expect(Array(command[4...6]) == ["-i", "-l", "-c"])
    #expect(!command.contains { $0.contains("NOD_DIRECT") })
  }

  @Test
  func terminalLoopsKeepTheirLoginShell() throws {
    for backend in [CLISessionBackendKind.claudeCode, .copilotCLI, .codex] {
      let loop = LoopNode(title: "T", loopType: .sketch, firstInstruction: "go", backend: backend)
      let command = try here {
        try #require(ZmxSessionLauncher.arguments(forNode: loop, settings: GraphcodeSettings()))
      }
      #expect(Array(command[4...6]) == ["-i", "-l", "-c"])
    }
  }

  @Test
  func aLongCommandNeedsNoTerminalLine() {
    let long = String(repeating: "x", count: 5000)
    let typed = ["run", "s", "-d", "/bin/zsh", long]
    let direct = ["run", "s", "-d", "--exec", "/usr/bin/env", long]
    #expect(!ZmxSessionLauncher.fitsInATypedCommandLine(typed))
    #expect(ZmxSessionLauncher.fitsInATypedCommandLine(direct))
    #expect(
      !ZmxSessionLauncher.fitsInATypedCommandLine(
        direct + [String(repeating: "x", count: NodDirectStart.mostBytes)]))
  }

  @Test
  func aNodThatDiedWithoutAShellLeavesNothingBehind() {
    typealias Launcher = ZmxSessionLauncher
    #expect(Launcher.resumeRanAndDied(launched: true, state: .absent, leavesShell: false))
    #expect(!Launcher.resumeRanAndDied(launched: false, state: .absent, leavesShell: false))
    #expect(!Launcher.resumeRanAndDied(launched: true, state: .unknown, leavesShell: false))
    #expect(!Launcher.resumeRanAndDied(launched: true, state: .absent))
  }

  @Test
  func theOptionIsLookedForInTheProgramAndAgainAfterAnUpdate() throws {
    let folder = try folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let zmx = folder.appendingPathComponent("zmx")
    let ability = ZmxAbility()
    #expect(!ability.canExec(zmx.path))
    try Data("usage: run <name> -d [command]".utf8).write(to: zmx)
    #expect(!ability.canExec(zmx.path))
    try Data("\u{0}\u{1}[r]un <name> -d --exec <path> [args...]".utf8).write(to: zmx)
    #expect(ability.canExec(zmx.path))
  }

  // MARK: The pane

  @Test
  func thePaneStartsNodWithoutALoginShell() throws {
    let id = UUID()
    func surface(_ backend: CLISessionBackendKind) -> GhosttyTerminalView {
      GhosttyTerminalView(
        surfaceID: id, sessionName: SurfaceRef(id: id, launchesClaudeCode: true).zmxSessionName,
        launchesClaudeCode: true, backend: backend, loopType: .turnBased, initialPrompt: "go",
        workingDirectory: nil, projectPath: "/tmp/proj", onProcessExited: { _ in })
    }
    try here {
      let settings = GraphcodeSettings()
      let fresh = try #require(surface(.nod).agentCommand(settings: settings))
      let resumed = try #require(
        surface(.nod).resumeCommand(settings: settings, remoteSettingsPath: nil))
      for command in [fresh, resumed] {
        #expect(Array(command.prefix(2)) == ["/bin/sh", "-c"])
        #expect(command.last?.hasPrefix("exec env NOD_CONTEXT='' NOD_DIRECT='1' ") == true)
      }
      let claude = try #require(surface(.claudeCode).agentCommand(settings: settings))
      #expect(Array(claude.prefix(4)) == ["/bin/zsh", "-i", "-l", "-c"])
    }
  }

  // MARK: The variables

  private func unpacked(_ environment: [String: String]) -> [String: String]? {
    environment["NOD_VARIABLES"].flatMap { Data(base64Encoded: $0) }
      .flatMap { try? JSONDecoder().decode([String: String].self, from: $0) }
  }

  @Test
  func whatTheShellSaidIsHandedOn() async {
    let variables = NodLoginVariables {
      Data("a word first\n{\"PATH\":\"/a\",\"KEY\":\"k\"}\n".utf8)
    }
    #expect(variables.environment.isEmpty)
    await variables.read()
    #expect(unpacked(variables.environment) == ["PATH": "/a", "KEY": "k"])
  }

  @Test
  func itSaysWhenTheShellSaidThemAndAFailureLaterDoesNotMakeThemYounger() async throws {
    let answers = Answers(["{\"PATH\":\"/a\"}", nil])
    let variables = NodLoginVariables { answers.next() }
    #expect(variables.environment["NOD_VARIABLES_AT"] == nil)
    let before = Int(Date().timeIntervalSince1970)
    await variables.read()
    let said = try #require(variables.environment["NOD_VARIABLES_AT"])
    let at = try #require(Int(said))
    #expect((before...Int(Date().timeIntervalSince1970)).contains(at))
    try await Task.sleep(for: .milliseconds(1100))
    await variables.read()
    #expect(answers.asked == 2)
    #expect(variables.environment["NOD_VARIABLES_AT"] == said)
  }

  @Test
  func aShellThatFailsLeavesWhatWasKnown() async {
    for bad in [nil, "", "oops", "{\"A\":\"no path\"}", "{\"PATH\":\"\"}"] as [String?] {
      let answers = Answers(["{\"PATH\":\"/good\"}", bad])
      let variables = NodLoginVariables { answers.next() }
      await variables.read()
      await variables.read()
      #expect(unpacked(variables.environment) == ["PATH": "/good"])
    }
  }

  @Test
  func moreThanOneVariableHoldsIsNotHandedOn() {
    let long = String(repeating: "x", count: NodLoginVariables.mostBytes)
    #expect(NodLoginVariables.packed(Data("{\"PATH\":\"\(long)\"}".utf8)) == nil)
  }

  @Test
  func aLaunchNeverWaitsAndAsksOnlyWhenTheAnswerIsOld() async throws {
    let answers = Answers(Array(repeating: "{\"PATH\":\"/a\"}", count: 5))
    let variables = NodLoginVariables {
      try? await Task.sleep(for: .milliseconds(200))
      return answers.next()
    }
    let began = ContinuousClock.now
    for _ in 0..<3 { variables.renew() }
    #expect(ContinuousClock.now - began < .milliseconds(150))
    #expect(variables.environment.isEmpty)
    for _ in 0..<200 where variables.environment.isEmpty {
      try await Task.sleep(for: .milliseconds(20))
    }
    #expect(answers.asked == 1)
    variables.renew()
    try await Task.sleep(for: .milliseconds(400))
    #expect(answers.asked == 1)
    variables.renew(now: Date().addingTimeInterval(NodLoginVariables.renewAfter + 1))
    for _ in 0..<200 where answers.asked < 2 { try await Task.sleep(for: .milliseconds(20)) }
    #expect(answers.asked == 2)
  }

  @Test
  func theAnswerOfAProgramIsReadWholeAndAHangingOneIsEnded() async throws {
    let sh = URL(fileURLWithPath: "/bin/sh")
    let long = await NodLoginVariables.output(
      of: sh, ["-c", "head -c 90000 /dev/zero | tr '\\\\0' x"], limit: .seconds(20))
    #expect(long?.count == 90_000)
    #expect(
      await NodLoginVariables.output(of: sh, ["-c", "echo x; exit 3"], limit: .seconds(20)) == nil)
    let began = ContinuousClock.now
    #expect(
      await NodLoginVariables.output(of: sh, ["-c", "exec sleep 30"], limit: .milliseconds(300))
        == nil)
    #expect(ContinuousClock.now - began < .seconds(10))
  }
}

private final class Answers: @unchecked Sendable {
  private let lock = NSLock()
  private var left: [String?]
  private(set) var asked = 0
  init(_ answers: [String?]) { left = answers }
  func next() -> Data? {
    lock.withLock {
      asked += 1
      return left.isEmpty ? nil : left.removeFirst().map { Data($0.utf8) }
    }
  }
}
