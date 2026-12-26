import Foundation
import MailroomKit

/// What a project is made of while it travels, always under the host's name for it.
///
/// It comes from another machine at one end of every journey, so nothing in it is trusted
/// before `validate`.
struct HandoverBundle: Equatable, Sendable {
  enum BundleError: Error, Equatable {
    case damaged(String)
  }

  static let mostFiles = 20_000
  static let mostBytes = 512 * 1_024 * 1_024
  private static let magic = Data("graphcode-handover-1\n".utf8)

  /// Relative path to contents.
  var files: [String: Data]

  /// Changes with any name or any byte.
  var manifest: String {
    let lines = files.keys.sorted().map { "\(GraphcodeSHA256.hex(files[$0] ?? Data())) \($0)\n" }
    return GraphcodeSHA256.hex(Data(lines.joined().utf8))
  }

  // MARK: - Checking

  func validate() throws {
    guard files.count <= Self.mostFiles else { throw BundleError.damaged("too many files") }
    guard files.values.reduce(0, { $0 + $1.count }) <= Self.mostBytes else {
      throw BundleError.damaged("too large")
    }
    guard let graph = files[HandoverFiles.graphName],
      let decoded = try? JSONDecoder().decode(LoopGraph.self, from: graph)
    else { throw BundleError.damaged(HandoverFiles.graphName) }
    if let room = files[HandoverFiles.mailroomName],
      (try? JSONDecoder().decode([MailroomPost].self, from: room)) == nil
    {
      throw BundleError.damaged(HandoverFiles.mailroomName)
    }
    if let relayed = files[HandoverFiles.relayedName] { _ = try HandoverRelayed.read(relayed) }
    let nodes = Set(decoded.nodesAtAnyDepth.map(\.id.uuidString))
    for name in files.keys
    where ![HandoverFiles.graphName, HandoverFiles.mailroomName, HandoverFiles.relayedName]
      .contains(name)
    {
      guard Self.isSafeMemoryPath(name, of: nodes) else { throw BundleError.damaged(name) }
    }
  }

  private static func isSafeMemoryPath(_ name: String, of nodes: Set<String>) -> Bool {
    let parts = name.split(separator: "/", omittingEmptySubsequences: false)
    return (3...8).contains(parts.count) && parts[0] == "memory" && nodes.contains(String(parts[1]))
      && parts[2] != NodeMemory.attachmentsDirectoryName
      && parts.dropFirst(2).allSatisfy { part in
        (1...255).contains(part.utf8.count) && !part.hasPrefix(".") && !part.contains("\\")
          && !part.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
      }
  }

  // MARK: - Names

  /// The same bundle with its graph under `side`'s names. Refused when that would lose
  /// anything: the graph has to come out the same when it is translated back.
  func renamed(to side: ProjectNames.Side, _ names: ProjectNames) throws -> HandoverBundle {
    var copy = self
    guard let data = files[HandoverFiles.graphName] else {
      throw BundleError.damaged(HandoverFiles.graphName)
    }
    copy.files[HandoverFiles.graphName] = try Self.renamed(data, to: side, names)
    return copy
  }

  static func renamed(
    _ data: Data, to side: ProjectNames.Side, _ names: ProjectNames
  ) throws -> Data {
    let graph: LoopGraph
    do {
      graph = try JSONDecoder().decode(LoopGraph.self, from: data)
    } catch {
      throw BundleError.damaged(HandoverFiles.graphName)
    }
    let encoder = JSONEncoder()
    // The manifest covers these bytes, and the order of keys differs from one time to the next.
    encoder.outputFormatting = .sortedKeys
    // A newer version's file can hold more than this one reads, and it would be gone.
    guard try isSameJSON(try encoder.encode(graph), data) else {
      throw BundleError.damaged("the graph holds something this version of GraphCode cannot read")
    }
    let there = try rename(graph, to: side, names)
    let back = try rename(there, to: side == .mac ? .host : .mac, names)
    guard withoutLabels(back) == withoutLabels(graph) else {
      throw BundleError.damaged("a project name in the graph has no equivalent on the other side")
    }
    return try encoder.encode(there)
  }

  private static func rename(
    _ graph: LoopGraph, to side: ProjectNames.Side, _ names: ProjectNames
  ) throws -> LoopGraph {
    guard case .graphChanged(let renamed) = try names.translate(.graphChanged(graph), to: side)
    else { throw BundleError.damaged(HandoverFiles.graphName) }
    return openedAsLast(graph, renamed)
  }

  /// A new path takes the time a project was last opened with it.
  private static func openedAsLast(_ graph: LoopGraph, _ renamed: LoopGraph) -> LoopGraph {
    var copy = renamed
    if case .project(var project) = renamed.scope {
      project.lastOpenedAt = graph.project.lastOpenedAt
      copy.scope = .project(project)
    }
    for index in copy.nodes.indices {
      guard let before = graph.nodes[id: copy.nodes[index].id]?.subGraph else { continue }
      copy.nodes[index].subGraph = copy.nodes[index].subGraph.map { openedAsLast(before, $0) }
    }
    return copy
  }

  /// Each side derives a project's label from its path.
  private static func withoutLabels(_ graph: LoopGraph) -> LoopGraph {
    var copy = graph
    if case .project(var project) = graph.scope {
      project.name = ""
      copy.scope = .project(project)
    }
    for index in copy.nodes.indices {
      copy.nodes[index].subGraph = copy.nodes[index].subGraph.map(withoutLabels)
    }
    return copy
  }

  static func isSameJSON(_ one: Data, _ other: Data) throws -> Bool {
    let decoder = JSONDecoder()
    return try decoder.decode(Value.self, from: one) == decoder.decode(Value.self, from: other)
  }

  /// Any JSON. What `JSONSerialization` returns takes `true` for the same as 1.
  private indirect enum Value: Decodable, Equatable {
    case null
    case bool(Bool)
    case integer(Int64)
    case number(Double)
    case text(String)
    case list([Value])
    case object([String: Value])

    init(from decoder: any Decoder) throws {
      let value = try decoder.singleValueContainer()
      if value.decodeNil() {
        self = .null
      } else if let bool = try? value.decode(Bool.self) {
        self = .bool(bool)
      } else if let integer = try? value.decode(Int64.self) {
        self = .integer(integer)
      } else if let number = try? value.decode(Double.self) {
        self = .number(number)
      } else if let text = try? value.decode(String.self) {
        self = .text(text)
      } else if let list = try? value.decode([Value].self) {
        self = .list(list)
      } else {
        self = .object(try value.decode([String: Value].self))
      }
    }
  }

  // MARK: - On the way

  private struct Entry: Codable {
    let name: String
    let bytes: Int
  }

  /// One header line with the names and sizes, then the contents in that order.
  func encoded() throws -> Data {
    let names = files.keys.sorted()
    let entries = names.map { Entry(name: $0, bytes: files[$0]?.count ?? 0) }
    var data = Self.magic
    data.append(try JSONEncoder().encode(entries))
    data.append(UInt8(ascii: "\n"))
    for name in names { data.append(files[name] ?? Data()) }
    return data
  }

  init(files: [String: Data]) {
    self.files = files
  }

  init(encoded data: Data) throws {
    let data = Data(data)
    guard data.count <= Self.mostBytes + 8 * 1_024 * 1_024, data.starts(with: Self.magic),
      let end = data[Self.magic.count...].firstIndex(of: UInt8(ascii: "\n")),
      let entries = try? JSONDecoder().decode([Entry].self, from: data[Self.magic.count..<end]),
      entries.count <= Self.mostFiles
    else { throw BundleError.damaged("not a handover") }
    var files: [String: Data] = [:]
    var start = end + 1
    for entry in entries {
      guard entry.bytes >= 0, entry.bytes <= data.count - start, files[entry.name] == nil else {
        throw BundleError.damaged("it did not arrive whole")
      }
      files[entry.name] = data.subdata(in: start..<(start + entry.bytes))
      start += entry.bytes
    }
    guard start == data.count else { throw BundleError.damaged("it did not arrive whole") }
    self.files = files
  }
}
