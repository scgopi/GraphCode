import Foundation
import Testing

@testable import GraphcodeKit

/// A graph that `graphcoded` for Linux once refused to hand over, although nothing in it is lost.
/// The program that ran these lines alone never refused it, so the proof on Linux is
/// `Tools/linux/tests/handover.test.py`, with the daemon itself.
@Suite
struct RefusedGraphTests {
  private static let host = "/home/gh1/proj"

  private func refused() throws -> Data {
    let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    return try Data(
      contentsOf: repository.appendingPathComponent("Tools/linux/tests/refused-graph.json"))
  }

  @Test
  func itTravelsAndComesBackWhole() throws {
    let names = ProjectNames([.init(macName: "ssh://gh1.test\(Self.host)", hostName: Self.host)])
    let data = try refused()
    let there = try HandoverBundle.renamed(data, to: .host, names)
    let before = try JSONDecoder().decode(LoopGraph.self, from: data)
    let after = try JSONDecoder().decode(LoopGraph.self, from: there)
    #expect(after.project.path == Self.host)
    #expect(after.nodes == before.nodes && after.savedMail == before.savedMail)
    #expect(before.nodes.contains { $0.subGraph?.nodes.count == 1 } && before.savedMail != nil)
  }
}
