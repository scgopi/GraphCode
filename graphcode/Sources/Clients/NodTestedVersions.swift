import Foundation
import GraphcodeKit

/// Versions of Codex and Antigravity that a trial was run with after this build, from
/// `https://graphcode.app/nod-versions.json`. The runtime reads the copy kept here at each
/// start. It can only add single versions to those the runtime was built with; a file that is
/// missing or not as expected leaves the last good copy.
struct NodTestedVersions: Codable, Equatable {
  var codex: [String]?
  var antigravity: [String]?

  static let url = URL(string: "https://graphcode.app/nod-versions.json")!
  static var copy: URL { SupportDirectory.url.appendingPathComponent("nod/tested-versions.json") }

  init?(from data: Data) {
    guard data.count <= 65_536, let read = try? JSONDecoder().decode(Self.self, from: data) else {
      return nil
    }
    for versions in [read.codex, read.antigravity].compactMap({ $0 }) {
      guard versions.count <= 100, versions.allSatisfy(Self.isVersion) else { return nil }
    }
    self = read
  }

  private static func isVersion(_ text: String) -> Bool {
    text.wholeMatch(of: #/(0|[1-9][0-9]{0,4})(\.(0|[1-9][0-9]{0,4})){2}/#) != nil
  }

  static func refresh(
    copy: URL = copy, isNeeded: Bool = NodEngine.offered.contains(where: \.isInstalledProgram),
    fetch: (URLRequest) async throws -> (Data, URLResponse) = {
      try await URLSession.shared.data(for: $0)
    }
  ) async {
    guard isNeeded else { return }
    var request = URLRequest(url: url)
    request.cachePolicy = .reloadIgnoringLocalCacheData
    request.timeoutInterval = 10
    guard let (data, response) = try? await fetch(request),
      (response as? HTTPURLResponse)?.statusCode == 200,
      let versions = Self(from: data), let kept = try? JSONEncoder().encode(versions)
    else { return }
    try? FileManager.default.createDirectory(
      at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? kept.write(to: copy, options: .atomic)
  }
}
