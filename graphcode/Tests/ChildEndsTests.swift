import Foundation
import Testing

@testable import GraphcodeKit

@Suite("A child that ends at once", .serialized)
struct ChildEndsTests {
  @Test func everyEndIsSeenAndNothingStaysOpen() async throws {
    let before = try openDescriptors()
    for round in 0..<1000 {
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
