import Foundation
import Testing

@testable import GraphcodeKit

@Suite("A child that ends at once", .serialized)
struct ChildEndsTests {
  @Test
  func everyEndIsSeenAndNothingStaysOpen() async throws {
    let before = try openDescriptors()
    // The suite's limit is 60 seconds, and a busy runner starts few children in that time.
    let end = ContinuousClock.now + .seconds(10)
    var rounds = 0
    while rounds < 50 || (rounds < 1000 && ContinuousClock.now < end) {
      let round = rounds
      rounds += 1
      let silent = try PTYProcessSession(executable: "/usr/bin/true", arguments: [])
      #expect(await withDeadline(.seconds(20)) { await silent.waitUntilFinished() } == true)
      let speaking = try PTYProcessSession(executable: "/bin/echo", arguments: ["last \(round)"])
      let result = await withDeadline(.seconds(20)) { await speaking.waitCollectingOutput() }
      #expect(result?.succeeded == true)
      #expect(result?.output.contains("last \(round)") == true)
    }
    // Other suites open files in this process at the same time.
    #expect(try openDescriptors() < before + 200)
  }

  @Test
  func aLateFirstReadStillGetsTheLastOutput() async throws {
    let before = try openDescriptors()
    for round in 0..<5 {
      let speaking = try PTYProcessSession(
        executable: "/bin/echo", arguments: ["last \(round)"],
        beforeStartingReader: { usleep(750_000) })
      let result = await withDeadline(.seconds(20)) { await speaking.waitCollectingOutput() }
      #expect(result?.succeeded == true)
      #expect(result?.output.contains("last \(round)") == true)
    }
    #expect(try openDescriptors() < before + 50)
  }

  @Test
  func aGrandchildHoldingThePTYOpenDoesNotBlockExitOrLeakDescriptors() async throws {
    let before = try openDescriptors()
    let pidFile = FileManager.default.temporaryDirectory
      .appendingPathComponent("gc-pty-grandchild-\(UUID().uuidString).pid")
    defer {
      if let text = try? String(contentsOf: pidFile, encoding: .utf8),
        let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0
      {
        _ = kill(pid, SIGKILL)
      }
      try? FileManager.default.removeItem(at: pidFile)
    }
    let session = try PTYProcessSession(
      executable: "/bin/sh",
      arguments: ["-c", "echo hello; sleep 30 & echo $! > \"\(pidFile.path)\""])
    let result = await withDeadline(.seconds(5)) { await session.waitCollectingOutput() }
    #expect(result?.succeeded == true)
    #expect(result?.output.contains("hello") == true)
    #expect(try openDescriptors() < before + 50)
  }

  @Test
  func aChildReadingInputToTheEndStillSeesEOF() async throws {
    let session = try PTYProcessSession(executable: "/bin/cat", arguments: [])
    session.sendInput("from-stdin\n\u{04}")
    let result = await withDeadline(.seconds(10)) { await session.waitCollectingOutput() }
    #expect(result?.succeeded == true)
    #expect(result?.output.contains("from-stdin") == true)
  }

  @Test
  func droppingARunningSessionClosesBothPTYDescriptors() async throws {
    let before = try openDescriptors()
    for _ in 0..<20 {
      let session = try PTYProcessSession(executable: "/bin/sleep", arguments: ["30"])
      _ = session.id
    }
    let limit = ContinuousClock.now + .seconds(5)
    while try openDescriptors() >= before + 20, ContinuousClock.now < limit {
      try await Task.sleep(for: .milliseconds(50))
    }
    #expect(try openDescriptors() < before + 20)
  }

  @Test func aProgramThatIsNotThereLeavesNothingOpen() throws {
    let before = try openDescriptors()
    for _ in 0..<1000 {
      #expect(throws: (any Error).self) {
        try PTYProcessSession(executable: "/nonexistent/graphcode", arguments: [])
      }
    }
    #expect(try openDescriptors() < before + 200)
  }

  private func openDescriptors() throws -> Int {
    try FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count
  }
}
