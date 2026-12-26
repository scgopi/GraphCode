import Foundation
import MailroomKit
import Testing

@testable import GraphcodeKit

/// Moves a project's real files between two support directories on this disk.
@Suite struct HandoverFilesTests {
  private static let macName = "ssh://dev@host/srv/link"

  /// Two machines in one throwaway folder. The host's path is a real folder, because the host
  /// keys its files by the path with every link resolved.
  private struct Rig {
    let root: URL
    let hostName: String
    let names: ProjectNames
    let id = UUID()

    init() throws {
      root = URL(fileURLWithPath: "/tmp/gc-files-\(UUID().uuidString.prefix(8))")
      let folder = root.appendingPathComponent("srv/app")
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      hostName = try #require(ProjectOwnership.realPath(folder.path))
      names = ProjectNames([.init(macName: HandoverFilesTests.macName, hostName: hostName)])
    }

    var macSupport: URL { root.appendingPathComponent("mac") }
    var hostSupport: URL { root.appendingPathComponent("host") }

    var mac: HandoverFiles {
      HandoverFiles(supportDirectory: macSupport, project: HandoverFilesTests.macName, id: id)
    }
    var host: HandoverFiles {
      HandoverFiles(supportDirectory: hostSupport, project: hostName, id: id)
    }

    func macGraph() -> LoopGraph? {
      ProjectPersistence(baseDirectory: macSupport).loadGraph(path: HandoverFilesTests.macName)
    }
    func hostGraph() -> LoopGraph? {
      ProjectPersistence(baseDirectory: hostSupport).loadGraph(path: hostName)
    }

    /// Every file of a machine outside `handover`.
    func files(in support: URL) throws -> [String: Data] {
      var files: [String: Data] = [:]
      for name in try FileManager.default.subpathsOfDirectory(atPath: support.path)
      where !name.hasPrefix("handover") {
        let url = support.appendingPathComponent(name)
        var isFolder: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder)
        if !isFolder.boolValue { files[name] = try Data(contentsOf: url) }
      }
      return files
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
  }

  /// A composite with a loop inside, posts, and memory with a playbook that was rewritten.
  private func makeProject(_ rig: Rig) throws -> LoopGraph {
    let inner = LoopNode(title: "inner", backend: .claudeCode)
    var outer = LoopNode(title: "outer", backend: .claudeCode)
    outer.subGraph = LoopGraph(
      project: ProjectRef(path: Self.macName, name: "app"), nodes: [inner])
    var graph = LoopGraph(
      project: ProjectRef(path: Self.macName, name: "app"),
      nodes: [LoopNode(title: "plain", backend: .codex), outer])
    graph.mailroom = [
      MailroomPost(
        id: 7, at: Date(timeIntervalSince1970: 1_000), authorID: outer.id, author: "outer",
        topic: nil,
        body: "It's at \(Self.macName), don't rename me")
    ]
    ProjectPersistence(baseDirectory: rig.macSupport).saveGraph(graph)
    for node in graph.nodesAtAnyDepth {
      NodeMemory.append(
        "learned by \(node.title)", projectPath: Self.macName, nodeID: node.id,
        baseURL: rig.macSupport)
    }
    for text in ["first", "second"] {
      #expect(
        NodeMemory.refinePlaybook(
          text, projectPath: Self.macName, nodeID: inner.id, baseURL: rig.macSupport))
    }
    NodeMemory.recordFirstPass(
      "session-1", projectPath: Self.macName, nodeID: outer.id, baseURL: rig.macSupport)
    return graph
  }

  private func handOver(_ rig: Rig) throws -> HandoverBundle {
    let bundle = try rig.mac.bundle().renamed(to: .host, rig.names)
    let arrived = try HandoverBundle(encoded: try bundle.encoded())
    #expect(arrived == bundle)
    try rig.host.stage(arrived)
    #expect(try rig.host.stagedBundle()?.manifest == bundle.manifest)
    try rig.host.install()
    return bundle
  }

  @Test
  func aProjectArrivesWholeAndComesBackWithWhatTheHostAdded() throws {
    let rig = try Rig()
    defer { rig.remove() }
    let graph = try makeProject(rig)
    let before = try rig.files(in: rig.macSupport)
    _ = try handOver(rig)
    try rig.host.discard()

    var there = try #require(rig.hostGraph())
    #expect(there.project.path == rig.hostName)
    #expect(there.nodesAtAnyDepth.map(\.id) == graph.nodesAtAnyDepth.map(\.id))
    #expect(there.mailroom == graph.mailroom)
    #expect(there.project.lastOpenedAt == graph.project.lastOpenedAt)
    #expect(there.nodes[1].subGraph?.project.path == rig.hostName)
    let inner = try #require(graph.nodesAtAnyDepth.last)
    let playbook = NodeMemory.playbook(
      forProjectPath: rig.hostName, nodeID: inner.id, baseURL: rig.hostSupport)
    #expect(playbook == "second")
    #expect(
      NodeMemory.rollbackPlaybook(
        projectPath: rig.hostName, nodeID: inner.id, baseURL: rig.hostSupport))
    #expect(try rig.files(in: rig.macSupport) == before)

    let added = LoopNode(title: "made on the host", backend: .claudeCode)
    there.nodes.append(added)
    ProjectPersistence(baseDirectory: rig.hostSupport).saveGraph(there)
    NodeMemory.append(
      "on the host", projectPath: rig.hostName, nodeID: added.id, baseURL: rig.hostSupport)
    let back = HandoverFiles(supportDirectory: rig.macSupport, project: Self.macName, id: UUID())
    try back.stage(try rig.host.bundle())
    try back.install { try HandoverBundle.renamed($0, to: .mac, rig.names) }

    let here = try #require(rig.macGraph())
    #expect(here.project.path == Self.macName)
    #expect(here.nodes.map(\.title) == ["plain", "outer", "made on the host"])
    #expect(here.mailroom == graph.mailroom)
    let log = NodeMemory.entries(
      forProjectPath: Self.macName, nodeID: added.id, baseURL: rig.macSupport)
    #expect(log.count == 1)
    // Rolled back on the host, so the snapshot it used up must be gone here too.
    #expect(
      NodeMemory.playbook(
        forProjectPath: Self.macName, nodeID: inner.id, baseURL: rig.macSupport) == "first")
    #expect(
      !NodeMemory.rollbackPlaybook(
        projectPath: Self.macName, nodeID: inner.id, baseURL: rig.macSupport))
  }

  @Test
  func putBackLeavesEveryFileAsItWas() throws {
    let rig = try Rig()
    defer { rig.remove() }
    let graph = try makeProject(rig)
    let node = try #require(graph.nodes.first)
    // An earlier handover's copy, and things of the person that no handover may touch.
    ProjectPersistence(baseDirectory: rig.hostSupport).saveGraph(
      LoopGraph(project: ProjectRef(path: rig.hostName, name: "app"), nodes: [node]))
    NodeMemory.append(
      "old", projectPath: rig.hostName, nodeID: node.id, baseURL: rig.hostSupport)
    let folder = NodeMemory.directory(
      forProjectPath: rig.hostName, nodeID: node.id, baseURL: rig.hostSupport)
    try Data("notes".utf8).write(to: folder.appendingPathComponent("OWN.txt"))
    let attachments = folder.appendingPathComponent("attachments")
    try FileManager.default.createDirectory(at: attachments, withIntermediateDirectories: true)
    try Data("image".utf8).write(to: attachments.appendingPathComponent("a.png"))
    let before = try rig.files(in: rig.hostSupport)

    _ = try handOver(rig)
    let image = attachments.appendingPathComponent("a.png")
    #expect(FileManager.default.fileExists(atPath: image.path))
    #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("OWN.txt").path))
    // Repeated, as after a lost answer: it must not take its own files for the earlier ones.
    try rig.host.install()
    try rig.host.putBack()
    #expect(try rig.files(in: rig.hostSupport) == before)
    try rig.host.putBack()
    try rig.host.discard()
    #expect(try rig.files(in: rig.hostSupport) == before)
  }

  @Test
  func aFirstHandoverPutBackLeavesNoFiles() throws {
    let rig = try Rig()
    defer { rig.remove() }
    _ = try makeProject(rig)
    _ = try handOver(rig)
    #expect(try !rig.files(in: rig.hostSupport).isEmpty)
    try rig.host.putBack()
    #expect(try rig.files(in: rig.hostSupport).isEmpty)
  }

  @Test
  func whatWasReplacedIsKeptAfterTheHandover() throws {
    let rig = try Rig()
    defer { rig.remove() }
    _ = try makeProject(rig)
    let earlier = LoopGraph(project: ProjectRef(path: rig.hostName, name: "app"))
    ProjectPersistence(baseDirectory: rig.hostSupport).saveGraph(earlier)
    _ = try handOver(rig)
    try rig.host.discard()
    #expect(try rig.host.stagedBundle() == nil)
    let kept = rig.hostSupport.appendingPathComponent(
      "handover/\(rig.id.uuidString)/replaced/graph.json")
    let graph = try JSONDecoder().decode(LoopGraph.self, from: Data(contentsOf: kept))
    #expect(graph.id == earlier.id)
  }

  /// Late, after the undo has removed what was staged, it must not put anything in place.
  @Test
  func anInstallWithNothingStagedChangesNothing() throws {
    let rig = try Rig()
    defer { rig.remove() }
    _ = try makeProject(rig)
    _ = try handOver(rig)
    try rig.host.putBack()
    try rig.host.discard()
    #expect(throws: HandoverFiles.FilesError.notStaged) { try rig.host.install() }
    #expect(try rig.files(in: rig.hostSupport).isEmpty)
  }

  @Test
  func attachmentsThatAreNotOnTheHostAreNamed() throws {
    let rig = try Rig()
    defer { rig.remove() }
    var graph = try makeProject(rig)
    let there = rig.root.appendingPathComponent("there.png").path
    let gone = rig.root.appendingPathComponent("gone.png").path
    try Data("image".utf8).write(to: URL(fileURLWithPath: there))
    graph.nodes[1].subGraph?.nodes[0].attachments = [
      PromptAttachment(path: there), PromptAttachment(path: gone),
    ]
    ProjectPersistence(baseDirectory: rig.macSupport).saveGraph(graph)
    try rig.host.stage(try rig.mac.bundle().renamed(to: .host, rig.names))
    #expect(try rig.host.missingAttachments() == [gone])
  }

  @Test
  func aLinkInMemoryIsNotFollowed() throws {
    let rig = try Rig()
    defer { rig.remove() }
    let graph = try makeProject(rig)
    let secret = rig.root.appendingPathComponent("secret")
    try Data("secret".utf8).write(to: secret)
    let folder = NodeMemory.directory(
      forProjectPath: Self.macName, nodeID: try #require(graph.nodes.first).id,
      baseURL: rig.macSupport)
    try FileManager.default.createSymbolicLink(
      at: folder.appendingPathComponent("LINK.txt"), withDestinationURL: secret)
    let bundle = try rig.mac.bundle()
    #expect(!bundle.files.keys.contains { $0.hasSuffix("LINK.txt") })
    #expect(!bundle.files.values.contains(Data("secret".utf8)))
  }

  /// The engine reads the project twice and takes a difference for work that went on meanwhile.
  @Test
  func readingAnUnchangedProjectAgainGivesTheSameBundle() throws {
    let rig = try Rig()
    defer { rig.remove() }
    _ = try makeProject(rig)
    var manifests: Set<String> = []
    for _ in 0..<200 {
      manifests.insert(try rig.mac.bundle().renamed(to: .host, rig.names).manifest)
    }
    #expect(manifests.count == 1)
  }

  @Test
  func aBundleWithForeignFilesIsRefused() throws {
    let rig = try Rig()
    defer { rig.remove() }
    let graph = try makeProject(rig)
    let bundle = try rig.mac.bundle().renamed(to: .host, rig.names)
    let node = try #require(graph.nodes.first).id.uuidString
    let names = [
      "memory/\(node)/../../../settings.json", "../settings.json", "/etc/passwd", "settings.json",
      "memory/\(UUID().uuidString)/LOG.txt", "memory/\(node)/.hidden", "memory/\(node)//LOG.txt",
      "memory/\(node)/attachments/a.png", "memory/\(node)", "memory/\(node)/a\nb",
    ]
    for name in names {
      var bad = bundle
      bad.files[name] = Data("x".utf8)
      #expect(throws: HandoverBundle.BundleError.damaged(name)) { try rig.host.stage(bad) }
    }
    #expect(try rig.host.stagedBundle() == nil)
    for name in ["graph.json", "mailroom.json"] {
      var bad = bundle
      bad.files[name] = Data("{".utf8)
      #expect(throws: HandoverBundle.BundleError.damaged(name)) { try rig.host.stage(bad) }
    }
  }

  @Test
  func aBundleThatIsCutShortIsRefused() throws {
    let rig = try Rig()
    defer { rig.remove() }
    _ = try makeProject(rig)
    let whole = try rig.mac.bundle().encoded()
    for length in stride(from: 0, to: whole.count, by: 97) {
      #expect(throws: HandoverBundle.BundleError.self) {
        try HandoverBundle(encoded: whole.prefix(length))
      }
    }
    #expect(throws: HandoverBundle.BundleError.self) {
      try HandoverBundle(encoded: whole + Data("x".utf8))
    }
  }

  /// Why a freeze writes the graph again even when nothing changed.
  @Test
  func aGraphLastWrittenByAnOlderVersionGoesOnceItIsSavedAgain() throws {
    let rig = try Rig()
    defer { rig.remove() }
    _ = try makeProject(rig)
    let folder = rig.macSupport.appendingPathComponent("projects")
    let name = try #require(
      try FileManager.default.contentsOfDirectory(atPath: folder.path)
        .first { !$0.contains("mailroom") })
    let url = folder.appendingPathComponent(name)
    var object = try #require(
      try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    var nodes = try #require(object["nodes"] as? [[String: Any]])
    #expect(nodes[0].removeValue(forKey: "pausesBeforeWritesOnly") != nil)
    object["nodes"] = nodes
    try JSONSerialization.data(withJSONObject: object).write(to: url)
    #expect(throws: HandoverBundle.BundleError.self) {
      try rig.mac.bundle().renamed(to: .host, rig.names)
    }
    ProjectPersistence(baseDirectory: rig.macSupport).saveGraph(try #require(rig.macGraph()))
    _ = try rig.mac.bundle().renamed(to: .host, rig.names)
  }

  @Test
  func aGraphFromANewerVersionIsNotCopiedWithLosses() throws {
    let rig = try Rig()
    defer { rig.remove() }
    _ = try makeProject(rig)
    var bundle = try rig.mac.bundle()
    let graph = try #require(bundle.files["graph.json"])
    var object = try #require(try JSONSerialization.jsonObject(with: graph) as? [String: Any])
    object["fromTheFuture"] = ["keep": "me"]
    bundle.files["graph.json"] = try JSONSerialization.data(withJSONObject: object)
    #expect(throws: HandoverBundle.BundleError.self) {
      try bundle.renamed(to: .host, rig.names)
    }
  }
}
