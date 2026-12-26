import Foundation
import Testing

@testable import GraphcodeKit

/// What the Mac makes of a host's answers.
@Suite
struct HandoverOnHostTests {
  private struct Runner: ProcessRunner {
    let reply: @Sendable (_ command: String) -> ProcessResult

    func run(_ request: ProcessRequest, timeout: Duration?) async throws -> ProcessResult {
      reply(request.arguments.last ?? "")
    }
  }

  private struct NoFiles: HostFiles {
    let version = "0.1.92"
    func contents(of name: String) async throws -> Data {
      throw HostSetupError.filesUnavailable(name)
    }
  }

  private static func result(_ output: Data, _ code: Int32 = 0) -> ProcessResult {
    ProcessResult(exitCode: code, standardOutput: output, standardError: Data())
  }

  private func host(_ reply: @escaping @Sendable (String) -> ProcessResult) -> HandoverOnHost {
    let nowhere = URL(fileURLWithPath: "/tmp/gc-none")
    let runner = Runner(reply: reply)
    return HandoverOnHost(
      supportDirectory: nowhere, files: NoFiles(), runner: runner,
      leftovers: HandoverLeftovers(
        supportDirectory: nowhere, runner: runner, retry: .seconds(1),
        apply: { _ in .applied }, onRefused: { _, _ in }, onGivenUp: { _ in }),
      missingSettings: { _ in nil }, followHosts: {},
      onDetached: { _ in })
  }

  private func record(_ direction: HandoverRecord.Direction = .toHost) -> HandoverRecord {
    var record = HandoverRecord(direction: direction, macName: "ssh://dev@box.example/srv/app")
    record.hostPath = "/srv/app"
    return record
  }

  private static let ownerNow = Data(
    "gc:number=7\ngc:owner=host\ngc:path=/srv/app\ngc:done=yes\n".utf8)

  @Test(arguments: [
    (HandoverAnswer.Refusal.busy, HandoverFailure.unreachable("why")),
    (.over, .refused("why")), (.version, .refused("why")), (.failed, .refused("why")),
    (.thawed, .ownerChanged(HandoverOwner(number: 7, owner: .host, by: nil))),
  ])
  func aRefusalSaysWhetherToWait(
    _ refusal: HandoverAnswer.Refusal, _ failure: HandoverFailure
  ) async throws {
    let answer = try HandoverAnswer(refusal: refusal, reason: "why").encoded()
    let host = host { command in
      Self.result(command.contains("handover-call") ? answer : Self.ownerNow)
    }
    await #expect(throws: failure) { try await host.freeze(record()) }
  }

  @Test
  func anAnswerThatWasCutShortIsNoAnswer() async throws {
    let whole = try HandoverAnswer().encoded(body: Data("a bundle".utf8))
    let host = host { _ in Self.result(whole.dropLast(3)) }
    await #expect(throws: HandoverFailure.unreachable("the host gave no answer")) {
      try await host.bundle(record())
    }
  }

  @Test
  func whatIsGoneFromTheHostNeedsNoCleaningThere() async throws {
    let host = host { _ in Self.result(Data(), HandoverOnHost.absentCode) }
    try await host.discard(record())
    try await host.close(record())
    await #expect(throws: HandoverFailure.self) { try await host.freeze(record()) }
  }

  @Test(arguments: [
    (HandoverRecord.Direction.toHost, "installed"), (.toMac, "healthy"),
  ])
  func aCallGoesToTheVersionThatIsCertainToBeThere(
    _ direction: HandoverRecord.Direction, _ version: String
  ) async throws {
    let answer = try HandoverAnswer().encoded()
    let host = host { command in
      command.contains("s/^\(version)=") ? Self.result(answer) : Self.result(Data())
    }
    try await host.freeze(record(direction))
  }

  @Test
  func aSetupThatEndedWithoutAWordIsTriedAgain() {
    for code in ["busy", "no-answer"] {
      guard case .unreachable = HandoverOnHost.failure(.failed(.init(code: code))) else {
        Issue.record("\(code) ends the handover")
        continue
      }
    }
    guard case .refused = HandoverOnHost.failure(.failed(.init(code: "disk-full"))) else {
      Issue.record("a full disk is waited for")
      return
    }
  }

  @Test
  func theHostsPathsAreShownWithoutControlCharacters() async throws {
    let found = try JSONEncoder().encode(
      HostInspection(otherProjects: ["/srv/\u{1B}[31mred"], foreignGraph: nil))
    let answer = try HandoverAnswer().encoded(body: found)
    let host = host { command in
      if command.contains("handover-call") { return Self.result(answer) }
      if command.components(separatedBy: " graphcode-host-setup ").last?.contains("owner") == true {
        return Self.result(Self.ownerNow)
      }
      return Self.result(
        Data(
          """
          gc:system=Linux
          gc:machine=aarch64
          gc:glibc=2.39
          gc:free_kb=9000000
          gc:writable=yes
          gc:systemd=yes
          gc:healthy=0.1.92-0badc0de
          gc:done=yes

          """.utf8))
    }
    let state = try await RemoteDaemons.$rampOverride.withValue(true) {
      try await host.inspect(record())
    }
    #expect(state.refusal == nil && state.otherProjects.count == 1)
    #expect(state.otherProjects.allSatisfy { !$0.contains("\u{1B}") })
  }
}
