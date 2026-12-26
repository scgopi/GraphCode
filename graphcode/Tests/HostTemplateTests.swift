import Foundation
import Testing

@testable import GraphcodeKit

/// The templates a Mac sends for loops that follow them on a host: which go, what the host
/// refuses, and where it looks.
@Suite
struct HostTemplateTests {
  private let project = "/data/widget"

  private func withDirectory(host: Bool = true, _ body: (URL) throws -> Void) throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("htp-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    if host { try Data().write(to: RemoteDaemons.hostMark(in: directory)) }
    try body(directory)
  }

  private func storage(in directory: URL) -> TemplateStorage {
    TemplateStorage(
      homeDirectory: directory.appendingPathComponent("templates", isDirectory: true),
      projectDirectory: { _ in directory.appendingPathComponent("project", isDirectory: true) })
  }

  private func file(
    _ template: PromptTemplate, id: UUID? = nil, name: String? = nil, sha256: String? = nil
  ) -> FollowedTemplate {
    let text = TemplateFileCodec.encode(template)
    return FollowedTemplate(
      id: id ?? template.id, fileName: name ?? template.fileName, text: text,
      sha256: sha256 ?? GraphcodeSHA256.hex(Data(text.utf8)))
  }

  private func follower(_ id: UUID) -> LoopNode {
    var node = LoopNode(title: "Nightly", loopType: .timeBased)
    node.templateFollow = TemplateFollow(id: id, name: "Nightly")
    return node
  }

  private func stored(in directory: URL) -> [String] {
    let folder = directory.appendingPathComponent(HostTemplateStore.directoryName)
    return (FileManager.default.subpaths(atPath: folder.path) ?? []).filter { $0.contains("/") }
      .map { ($0 as NSString).lastPathComponent }.sorted()
  }

  // MARK: - What goes

  @Test
  func onlyTheHomeTemplatesThatLoopsFollowAreSent() throws {
    try withDirectory { directory in
      let storage = storage(in: directory)
      let top = try storage.save(
        PromptTemplate(name: "Nightly", body: "Sweep"), to: .home, projectPath: nil
      ).template
      let nested = try storage.save(
        PromptTemplate(name: "Inner", body: "Look"), to: .home, projectPath: nil
      ).template
      _ = try storage.save(
        PromptTemplate(name: "Private", body: "hunter2"), to: .home, projectPath: nil)

      var composite = LoopNode(title: "All", loopType: .composite)
      let ref = ProjectRef(path: project, name: "widget")
      composite.subGraph = LoopGraph(project: ref, nodes: [follower(nested.id)])
      let graph = LoopGraph(
        project: ref, nodes: [follower(top.id), follower(top.id), follower(UUID()), composite])

      let sent = try FollowedTemplates(followedIn: graph, storage: storage)
      #expect(sent.projectPath == project)
      #expect(Set(sent.files.map(\.id)) == [top.id, nested.id])
      #expect(sent.files.count == 2)
      #expect(
        !String(decoding: try JSONEncoder().encode(sent), as: UTF8.self).contains("hunter2"))
      #expect(try FollowedTemplates(followedIn: graph, storage: storage) == sent)

      try HostTemplateStore(directory: directory).save(sent)
      #expect(stored(in: directory).count == 2)
    }
  }

  @Test
  func aSetTooLargeToSendIsRefusedOnTheMac() throws {
    try withDirectory { directory in
      let storage = storage(in: directory)
      // 200 KB each on disk, and twice that on the wire.
      let saved = try (0..<3).map {
        try storage.save(
          PromptTemplate(name: "T\($0)", body: String(repeating: "\"", count: 200 * 1024)),
          to: .home, projectPath: nil
        ).template
      }
      let graph = LoopGraph(
        project: ProjectRef(path: project, name: "widget"),
        nodes: [follower(saved[0].id), follower(saved[1].id), follower(saved[2].id)])
      #expect(throws: FollowedTemplates.ValidationError.tooLarge) {
        try FollowedTemplates(followedIn: graph, storage: storage)
      }
    }
  }

  // MARK: - On the host

  @Test
  func theHostFindsItAfterItsOwnAndOnlyForThatProject() throws {
    try withDirectory { directory in
      let storage = storage(in: directory)
      let template = PromptTemplate(name: "Nightly", body: "From the Mac")
      try HostTemplateStore(directory: directory).save(
        FollowedTemplates(projectPath: project, files: [file(template)]))
      #expect(
        storage.template(withID: template.id, projectPath: project)?.body == "From the Mac")
      #expect(storage.template(withID: template.id, projectPath: "/data/other") == nil)
      #expect(!storage.load(projectPath: project).contains { $0.id == template.id })

      var own = template
      own.body = "The host's own"
      _ = try storage.save(own, to: .home, projectPath: nil)
      #expect(
        storage.template(withID: template.id, projectPath: project)?.body == "The host's own")
    }
  }

  @Test
  func aMachineThatIsNoHostNeverLooksThere() throws {
    try withDirectory(host: false) { directory in
      let template = PromptTemplate(name: "Nightly", body: "From the Mac")
      try HostTemplateStore(directory: directory).save(
        FollowedTemplates(projectPath: project, files: [file(template)]))
      #expect(
        storage(in: directory).template(withID: template.id, projectPath: project) == nil)
    }
  }

  @Test
  func aNewSetReplacesTheOldOneOfThatProjectAlone() throws {
    try withDirectory { directory in
      let store = HostTemplateStore(directory: directory)
      let first = PromptTemplate(name: "One", body: "1")
      var second = PromptTemplate(name: "Two", body: "2")
      try store.save(FollowedTemplates(projectPath: "/data/other", files: [file(first)]))
      try store.save(
        FollowedTemplates(projectPath: project, files: [file(first), file(second)]))
      second.body = "changed"
      try store.save(FollowedTemplates(projectPath: project, files: [file(second)]))
      #expect(store.template(withID: first.id, projectPath: project) == nil)
      #expect(store.template(withID: second.id, projectPath: project)?.body == "changed")
      try store.save(FollowedTemplates(projectPath: project, files: []))
      #expect(store.template(withID: second.id, projectPath: project) == nil)
      #expect(store.template(withID: first.id, projectPath: "/data/other")?.body == "1")
    }
  }

  @Test
  func oneBadFileRefusesTheWholeSetAndChangesNothing() throws {
    try withDirectory { directory in
      let store = HostTemplateStore(directory: directory)
      let kept = PromptTemplate(name: "Kept", body: "kept")
      let good = PromptTemplate(name: "Good", body: "good")
      let bad = PromptTemplate(name: "Bad", body: "bad")
      try store.save(FollowedTemplates(projectPath: project, files: [file(kept)]))
      let zeros = String(repeating: "0", count: 64)

      func refuses<E: Error & Equatable>(_ error: E, _ files: [FollowedTemplate]) {
        #expect(throws: error) {
          try store.save(FollowedTemplates(projectPath: project, files: files))
        }
        #expect(stored(in: directory) == [kept.id.uuidString + ".md"])
      }
      typealias Saving = HostTemplateStore.SaveError
      typealias Checking = FollowedTemplates.ValidationError
      refuses(Saving.damaged("bad.md"), [file(good), file(bad, sha256: zeros)])
      refuses(Saving.notATemplate("bad.md"), [file(good), file(bad, id: UUID())])
      refuses(Checking.repeated(good.id), [file(good), file(good)])
      for name in ["../../evil.md", "a\\b.md", "", "a\nb.md", String(repeating: "a", count: 256)] {
        refuses(Checking.invalidFileName, [file(good), file(bad, name: name)])
      }
      let many = (0...FollowedTemplates.maxFiles).map {
        file(PromptTemplate(name: "T\($0)", body: "x"))
      }
      refuses(Checking.tooMany(51), many)
      let large = PromptTemplate(
        name: "Bad", body: String(repeating: "x", count: FollowedTemplates.maxFileBytes))
      refuses(Checking.fileTooLarge("bad.md"), [file(large)])
      let heavy = (0..<4).map {
        file(PromptTemplate(name: "T\($0)", body: String(repeating: "x", count: 250 * 1024)))
      }
      refuses(Checking.tooLarge, heavy)
    }
  }
}
