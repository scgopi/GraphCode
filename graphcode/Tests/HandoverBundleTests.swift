import Foundation
import IdentifiedCollections
import Testing

@testable import GraphcodeKit

/// Whether a graph can be translated without losing anything it holds.
@Suite
struct HandoverBundleTests {
  private static let names = ProjectNames([
    .init(macName: "ssh://dev@box.example/srv/app", hostName: "/srv/app")
  ])

  private func same(_ one: String, _ other: String) throws -> Bool {
    try HandoverBundle.isSameJSON(Data(one.utf8), Data(other.utf8))
  }

  @Test
  func theOrderOfKeysAndTheSpellingOfANumberDoNotMatter() throws {
    #expect(
      try same(
        #"{"a":[1,2.5,{"b":null,"c":true}],"d":{"e":"\/x","f":819988761.233463}}"#,
        #"{"d":{"f":819988761.233463,"e":"/x"},"a":[1.0,2.5,{"c":true,"b":null}]}"#))
  }

  @Test(arguments: [
    (#"{"a":{"b":null}}"#, #"{"a":{}}"#), (#"{"a":true}"#, #"{"a":1}"#),
    (#"{"a":[1,2]}"#, #"{"a":[2,1]}"#), (#"{"a":1}"#, #"{"a":"1"}"#),
    (#"{"at":819988761.233463}"#, #"{"at":819988761.233464}"#),
    (#"{"n":9007199254740993}"#, #"{"n":9007199254740992}"#),
    (#"{"a":[]}"#, #"{"a":{}}"#),
  ])
  func everythingElseDoes(_ one: String, _ other: String) throws {
    #expect(try !same(one, other))
  }

  /// A composite in a composite, with dates that have a fraction.
  private func graph() throws -> Data {
    func graph(_ nodes: [LoopNode]) -> LoopGraph {
      LoopGraph(
        project: ProjectRef(path: "ssh://dev@box.example/srv/app", name: "app"),
        nodes: IdentifiedArray(uniqueElements: nodes))
    }
    var middle = LoopNode(title: "middle", backend: .claudeCode)
    middle.subGraph = graph([LoopNode(title: "inner", backend: .claudeCode)])
    var outer = LoopNode(title: "outer", backend: .claudeCode)
    outer.subGraph = graph([middle])
    outer.goalSetAt = Date(timeIntervalSinceReferenceDate: 819_988_761.233463)
    outer.heartbeatIntervalSeconds = 60
    return try JSONEncoder().encode(graph([outer]))
  }

  private static func adding(_ key: String, at path: ArraySlice<String>, to value: Any) -> Any {
    guard let next = path.first else {
      var object = value as? [String: Any] ?? [:]
      object[key] = "keep me"
      return object
    }
    if next == "0", var list = value as? [Any] {
      list[0] = adding(key, at: path.dropFirst(), to: list[0])
      return list
    }
    var object = value as? [String: Any] ?? [:]
    object[next] = object[next].map { adding(key, at: path.dropFirst(), to: $0) }
    return object
  }

  @Test(arguments: [
    "", "project", "nodes/0", "nodes/0/subGraph", "nodes/0/subGraph/nodes/0",
    "nodes/0/subGraph/nodes/0/subGraph/project", "nodes/0/subGraph/nodes/0/subGraph/nodes/0",
  ])
  func whatThisVersionCannotReadStopsTheCopyAtEveryDepth(_ place: String) throws {
    let data = try graph()
    _ = try HandoverBundle.renamed(data, to: .host, Self.names)
    let path = place.split(separator: "/").map(String.init)[...]
    let newer = try JSONSerialization.data(
      withJSONObject: Self.adding(
        "fromTheFuture", at: path, to: JSONSerialization.jsonObject(with: data)))
    #expect(String(decoding: newer, as: UTF8.self).contains("fromTheFuture"))
    #expect(throws: HandoverBundle.BundleError.self) {
      try HandoverBundle.renamed(newer, to: .host, Self.names)
    }
  }
}
