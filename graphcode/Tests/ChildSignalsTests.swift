import Foundation
import Testing

@testable import GraphcodeKit

/// The helper processes are started with. What it does on Linux is measured there, by
/// `Tools/linux/child-signals-probe`.
@Suite(.serialized)
struct ChildSignalsTests {
  private func child(_ start: (Process) throws -> Void) throws -> String {
    let process = Process()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = [
      "-c", "printf '%s|' \"$0\" \"$@\"; pwd; env | sort; ps -o blocked=,ignored= -p $$",
      "name", "two words", "", "$HOME",
    ]
    process.environment = ["PATH": "/usr/bin:/bin", "GC_VALUE": "a b", "GC_EMPTY": ""]
    process.currentDirectoryURL = URL(fileURLWithPath: "/usr")
    process.standardOutput = output
    try start(process)
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
  }

  @Test func onAMacAChildGetsWhatAPlainRunGivesIt() async throws {
    let plain = try child { try $0.run() }
    #expect(plain.contains("name|two words||$HOME|/usr\n"))
    #expect(plain.contains("GC_EMPTY=\n") && plain.contains("GC_VALUE=a b\n"))
    #expect(try child { try $0.runWithOpenSignals() } == plain)
    let fromATask = try await Task.detached { try child { try $0.runWithOpenSignals() } }.value
    #expect(fromATask == plain)
  }

  @Test func aProcessThatCannotStartStillThrows() {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/nowhere/program")
    #expect(throws: (any Error).self) { try process.runWithOpenSignals() }
  }

  /// The handler belongs to the whole process, so these tests must not overlap.
  /// Counts instead of dying, so that a missing protection is a red test and not a dead host.
  nonisolated(unsafe) private static var brokenPipes: sig_atomic_t = 0

  @Test(arguments: [(0, "SUCCEEDED"), (3, "FAILED")] as [(Int32, String)])
  func inputForAChildThatHasEndedRaisesNoSignal(code: Int32, word: String) async throws {
    Self.brokenPipes = 0
    let before = signal(SIGPIPE) { _ in ChildSignalsTests.brokenPipes += 1 }
    defer { signal(SIGPIPE, before) }
    let result = try await FoundationProcessRunner().run(
      ProcessRequest(
        executable: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", "exec 0<&-; echo \(word); exit \(code)"],
        standardInput: Data(count: 3_000_000)),
      timeout: .seconds(20))
    #expect(result.exitCode == code)
    #expect(String(decoding: result.standardOutput, as: UTF8.self) == word + "\n")
    #expect(Self.brokenPipes == 0)
  }

  @Test func aChildDoesNotInheritAnIgnoredBrokenPipe() async throws {
    let before = signal(SIGPIPE, SIG_IGN)
    defer { signal(SIGPIPE, before) }
    let result = try await FoundationProcessRunner().run(
      ProcessRequest(
        executable: URL(fileURLWithPath: "/usr/bin/perl"),
        arguments: ["-e", "print $SIG{PIPE} // 'DEFAULT'"]),
      timeout: .seconds(20))
    #expect(String(decoding: result.standardOutput, as: UTF8.self) == "DEFAULT")
  }
}
