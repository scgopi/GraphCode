import Foundation
import Testing

@testable import graphcode

@Suite
struct NodTestedVersionsTests {
  private let copy = FileManager.default.temporaryDirectory
    .appendingPathComponent("nod-versions-\(UUID().uuidString)/nod/tested-versions.json")

  private func refresh(_ json: String, status: Int = 200, isNeeded: Bool = true) async {
    await NodTestedVersions.refresh(copy: copy, isNeeded: isNeeded) { request in
      let url = try #require(request.url)
      let response = HTTPURLResponse(
        url: url, statusCode: status, httpVersion: nil, headerFields: nil)
      return (Data(json.utf8), try #require(response))
    }
  }

  private var kept: NodTestedVersions? {
    (try? Data(contentsOf: copy)).flatMap(NodTestedVersions.init(from:))
  }

  @Test
  func aNewListReplacesTheOldOne() async throws {
    await refresh(#"{"codex": ["0.180.0", "0.181.0"], "antigravity": ["1.6.4"]}"#)
    #expect(kept?.codex == ["0.180.0", "0.181.0"])
    #expect(kept?.antigravity == ["1.6.4"])
    await refresh(#"{"codex": ["0.180.0"]}"#)
    #expect(kept?.codex == ["0.180.0"])
    #expect(kept?.antigravity == nil)
  }

  @Test(arguments: [
    "", "<html></html>", "[]", #"{"codex": "0.181.0"}"#, #"{"codex": ["0.181"]}"#,
    #"{"codex": ["0.181.x"]}"#, #"{"codex": [">=0.181.0"]}"#, #"{"codex": ["*"]}"#,
    #"{"codex": ["0.181.0", 7]}"#, #"{"codex": ["0.181.0-alpha.1"]}"#,
    #"{"codex": ["0.181.0"], "antigravity": ["1.6.5 "]}"#,
  ])
  func anOddListChangesNothing(json: String) async {
    await refresh(json)
    #expect(!FileManager.default.fileExists(atPath: copy.path))
    await refresh(#"{"codex": ["0.182.0"]}"#)
    await refresh(json)
    #expect(kept?.codex == ["0.182.0"])
  }

  @Test
  func aListThatDoesNotArriveChangesNothing() async {
    await refresh(#"{"codex": ["0.182.0"]}"#)
    await refresh(#"{"codex": ["0.183.0"]}"#, status: 404)
    await NodTestedVersions.refresh(copy: copy, isNeeded: true) { _ in
      throw URLError(.notConnectedToInternet)
    }
    #expect(kept?.codex == ["0.182.0"])
  }

  @Test
  func onlyTheVersionsAreKept() async throws {
    await refresh(#"{"codex": ["0.182.0"], "args": ["--yolo"], "opencode": ["9.9.9"]}"#)
    let text = try String(contentsOf: copy, encoding: .utf8)
    #expect(text == #"{"codex":["0.182.0"]}"#)
  }

  @Test
  func nothingIsAskedWhileBothAreOff() async {
    await refresh(#"{"codex": ["0.182.0"]}"#, isNeeded: false)
    #expect(!FileManager.default.fileExists(atPath: copy.path))
  }

  @Test
  func theListOnTheWebsiteCanBeRead() throws {
    let file = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("docs/nod-versions.json")
    #expect(NodTestedVersions(from: try Data(contentsOf: file))?.codex?.isEmpty == false)
  }
}
