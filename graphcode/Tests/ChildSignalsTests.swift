import Foundation
import Testing

@testable import GraphcodeKit

/// The helper every process is started with. What it does on Linux is measured there, by
/// `Tools/linux/child-signals-probe`.
@Suite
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
}
