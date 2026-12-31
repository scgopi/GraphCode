import Dependencies
import Foundation
import GraphcodeKit

/// The state of the pull requests an answer links to, for the word beside each link.
struct NodPullRequests: Sendable {
  var read: @Sendable ([String]) async -> [String: String]

  static let most = 12

  /// `https://github.com/owner/name/pull/12` for each one named, the newest first.
  static func named(in transcript: NodTranscript) -> [String] {
    var found: [String] = []
    for turn in transcript.turns.suffix(30).reversed() {
      for case .text(let message) in turn.items where message.isFinal {
        for match in message.text.matches(
          of: /https:\/\/github\.com\/[A-Za-z0-9_.\-]+\/[A-Za-z0-9_.\-]+\/pull\/\d+/)
        where !found.contains(String(match.0)) {
          found.append(String(match.0))
          if found.count == most { return found }
        }
      }
    }
    return found
  }

  static func address(_ url: URL) -> String? {
    let parts = url.pathComponents
    guard url.host() == "github.com", parts.count >= 5, parts[3] == "pull", Int(parts[4]) != nil
    else { return nil }
    return "https://github.com/" + parts[1...4].joined(separator: "/")
  }

  static func word(_ data: Data) -> String? {
    struct Answer: Decodable {
      var state: String
      var isDraft: Bool
    }
    guard let answer = try? JSONDecoder().decode(Answer.self, from: data) else { return nil }
    switch answer.state {
    case "MERGED": return "Merged"
    case "CLOSED": return "Closed"
    case "OPEN": return answer.isDraft ? "Draft" : "Open"
    default: return nil
    }
  }
}

extension NodPullRequests: DependencyKey {
  static let liveValue = NodPullRequests { addresses in
    guard GhLocator.isInstalled else { return [:] }
    var found: [String: String] = [:]
    for address in addresses {
      let answer = try? await LocalGit.gitHub(
        ["pr", "view", address, "--json", "state,isDraft"], in: NSHomeDirectory())
      if let answer { found[address] = word(Data(answer.utf8)) }
    }
    return found
  }
  static let testValue = NodPullRequests { _ in [:] }
}

extension DependencyValues {
  var nodPullRequests: NodPullRequests {
    get { self[NodPullRequests.self] }
    set { self[NodPullRequests.self] = newValue }
  }
}
