import Foundation
import Testing

@testable import GraphcodeKit
@testable import graphcode

/// Codex opens on an "Update available" menu when a newer release exists, before it loads
/// the conversation. After a reboot every Codex loop sat there reported as running, with
/// "Update now" selected for whatever text was delivered next.
@Suite
struct CodexUpdateMenuTests {
  private static let flag = "check_for_update_on_startup=false"
  private let settings = GraphcodeSettings()

  private func node(_ backend: CLISessionBackendKind) -> LoopNode {
    LoopNode(
      title: "Ship it", loopType: .goalBased, goal: GoalSpec(summary: "Tests pass"),
      backend: backend, state: .running)
  }

  private func pane(_ backend: CLISessionBackendKind) -> GhosttyTerminalView {
    let id = UUID()
    return GhosttyTerminalView(
      surfaceID: id,
      sessionName: SurfaceRef(id: id, launchesClaudeCode: true).zmxSessionName,
      launchesClaudeCode: true, backend: backend, loopType: .goalBased,
      initialPrompt: "ship it", workingDirectory: "/tmp/widget", projectPath: "/tmp/widget",
      onProcessExited: { _ in })
  }

  private func everyLaunch(_ backend: CLISessionBackendKind) throws -> [String: String] {
    let node = node(backend)
    let remote = RemoteProjectLocation(
      user: "dev", host: "build-box", remotePath: "/home/dev/widget")
    return [
      "daemon fresh": try #require(
        ZmxSessionLauncher.arguments(
          forNode: node, projectPath: "/tmp/widget", settings: settings)
      ).joined(separator: " "),
      "daemon resume": try #require(
        ZmxSessionLauncher.resumeArguments(
          forNode: node, sessionID: "abc", projectPath: "/tmp/widget", settings: settings)
      ).joined(separator: " "),
      "remote ensure": try #require(
        ZmxSessionLauncher.remoteEnsureInvocation(forNode: node, at: remote)?.last),
      "pane fresh": try #require(pane(backend).agentCommand(settings: settings)?.last),
      "pane resume": try #require(
        pane(backend).resumeCommand(
          settings: settings, briefingPath: nil, hooksFile: nil, remoteSettingsPath: nil)?.last),
    ]
  }

  @Test
  func everyCodexLaunchSkipsTheUpdateMenu() throws {
    for (path, command) in try everyLaunch(.codex) {
      #expect(command.contains(Self.flag), "\(path)")
    }
  }

  @Test
  func theFlagPrecedesTheResumeSubcommand() throws {
    let arguments = try #require(
      ZmxSessionLauncher.resumeArguments(
        forNode: node(.codex), sessionID: "abc", projectPath: "/tmp/widget", settings: settings)
    ).joined(separator: " ")
    let flag = try #require(arguments.range(of: Self.flag))
    let resume = try #require(arguments.range(of: "resume", options: .backwards))
    #expect(flag.upperBound < resume.lowerBound)
  }

  @Test
  func noOtherBackendIsGivenACodexSetting() throws {
    for backend in [CLISessionBackendKind.claudeCode, .copilotCLI, .openCode, .pi, .antigravity] {
      for (path, command) in try everyLaunch(backend) {
        #expect(!command.contains(Self.flag), "\(backend) \(path)")
      }
    }
  }
}
