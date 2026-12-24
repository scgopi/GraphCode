import Foundation
import Testing

@testable import GraphcodeKit

@Suite
struct SessionStartPresenceTests {
  private func sessionStartHooks() throws -> [[String: Any]] {
    let json = try #require(PresenceHooks.json(forBackend: .claudeCode, zmxPath: "/opt/zmx"))
    let parsed = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
    let hooks = try #require(parsed?["hooks"] as? [String: Any])
    return try #require(hooks["SessionStart"] as? [[String: Any]])
  }

  /// The presence commands `SessionStart` runs for one `source`, matched as Claude Code does.
  private func presenceOnSessionStart(source: String) throws -> [String] {
    let matchers = try sessionStartHooks()
    return matchers.filter { group in
      guard let matcher = group["matcher"] as? String else { return true }
      return matcher.split(separator: "|").contains { $0 == source }
    }
    .flatMap { $0["hooks"] as? [[String: Any]] ?? [] }
    .compactMap { $0["command"] as? String }
    .filter { $0.contains("presence=") }
  }

  @Test(arguments: ["startup", "resume", "clear", "fork"])
  func openingASessionIsNotATurn(source: String) throws {
    let reports = try presenceOnSessionStart(source: source)

    #expect(reports.count == 1)
    #expect(reports.first?.contains("presence=idle") == true)
  }

  @Test
  func compactingLeavesPresenceAsItWas() throws {
    #expect(try presenceOnSessionStart(source: "compact").isEmpty)
  }

  @Test
  func theSessionIDIsStillBankedWhateverOpenedTheSession() throws {
    let matchers = try sessionStartHooks()
    let unconditional = matchers.filter { $0["matcher"] == nil }
      .flatMap { $0["hooks"] as? [[String: Any]] ?? [] }
      .compactMap { $0["command"] as? String }

    #expect(unconditional.contains { $0.contains("CLAUDE_CODE_SESSION_ID") })
  }
}
