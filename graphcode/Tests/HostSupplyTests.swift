import Foundation
import IdentifiedCollections
import Testing

@testable import GraphcodeKit

/// What the Mac sends a host besides commands, against a host that is only a closure.
@Suite
struct HostSupplierTests {
  private actor Host {
    private(set) var got: [DaemonCommand] = []
    private var answers: [HostLink.LinkError?]
    init(_ answers: [HostLink.LinkError?] = []) { self.answers = answers }
    func take(_ command: DaemonCommand) throws {
      got.append(command)
      if !answers.isEmpty, let error = answers.removeFirst() { throw error }
    }
  }

  private final class Settings: @unchecked Sendable {
    private let lock = NSLock()
    private var value: HostSettings? = HostSettings()
    func set(_ next: HostSettings?) { lock.withLock { value = next } }
    func read() throws -> HostSettings {
      guard let value = lock.withLock({ value }) else { throw HostSettings.Unreadable() }
      return value
    }
  }

  private static let everything: Set<String> = ["relay.v1", "settings.v1", "templates.v1"]
  private let graph = LoopGraph(project: ProjectRef(path: "ssh://box.example/srv/app", name: "app"))

  private func supplier(_ settings: Settings) -> HostSupplier {
    HostSupplier(
      host: "box.example",
      source: .init(
        settings: { try settings.read() },
        templates: { FollowedTemplates(projectPath: $0.project.path, files: []) }))
  }

  private func strict() -> HostSettings {
    var settings = HostSettings()
    settings.claudePermissionMode = "manual"
    return settings
  }

  @Test
  func onlyWhatChangedIsSentAgain() async {
    let host = Host()
    let settings = Settings()
    let supplier = supplier(settings)
    await supplier.connected(capabilities: Self.everything) { try await host.take($0) }
    #expect(await host.got == [.hostSettings(HostSettings())])

    await supplier.refresh { [graph] }
    await supplier.refresh { [graph] }
    settings.set(strict())
    await supplier.refresh { [graph] }

    let templates = FollowedTemplates(projectPath: graph.project.path, files: [])
    #expect(
      await host.got == [
        .hostSettings(HostSettings()), .followedTemplates(templates), .hostSettings(strict()),
      ])
    #expect(await supplier.problems == HostSupplyProblems.Host())
  }

  @Test(arguments: [HostLink.LinkError.outcomeUnknown("lost"), .timedOut("slow"), .offline("gone")])
  func whatWasNeverAnsweredGoesAgain(error: HostLink.LinkError) async {
    let host = Host([error])
    let supplier = supplier(Settings())
    await supplier.connected(capabilities: Self.everything) { try await host.take($0) }
    #expect(await supplier.problems.settings?.contains(error.description) == true)

    await supplier.refresh { [] }

    #expect(await host.got.count == 2)
    #expect(await supplier.problems.settings == nil)
  }

  @Test
  func aNewConnectionGetsEverythingAgain() async {
    let host = Host()
    let supplier = supplier(Settings())
    for _ in 0..<2 {
      await supplier.connected(capabilities: Self.everything) { try await host.take($0) }
    }
    #expect(await host.got.count == 2)
  }

  @Test
  func aRefusalIsSaidAndNotRepeatedAtOnceUnlessTheSettingsChange() async {
    let host = Host([.refused("the disk is full")])
    let settings = Settings()
    let supplier = supplier(settings)
    await supplier.connected(capabilities: Self.everything) { try await host.take($0) }
    await supplier.refresh { [] }
    #expect(await host.got.count == 1)
    #expect(await supplier.problems.settings?.contains("the disk is full") == true)

    settings.set(strict())
    await supplier.refresh { [] }
    #expect(await host.got.last == .hostSettings(strict()))
  }

  @Test
  func settingsThatCannotBeReadAreNotSentAsDefaults() async {
    let host = Host()
    let settings = Settings()
    let supplier = supplier(settings)
    await supplier.connected(capabilities: Self.everything) { try await host.take($0) }
    settings.set(nil)
    await supplier.refresh { [] }
    #expect(await host.got.count == 1)
    #expect(await supplier.problems.settings?.contains("settings.json cannot be read") == true)
  }

  @Test
  func anOlderHostGetsNeitherAndThePersonIsTold() async {
    let host = Host()
    let supplier = supplier(Settings())
    var graph = graph
    var node = LoopNode(title: "Nightly", loopType: .timeBased)
    node.templateFollow = TemplateFollow(id: UUID(), name: "Nightly")
    graph.nodes = [node]
    await supplier.connected(capabilities: ["relay.v1"]) { try await host.take($0) }
    await supplier.refresh { [graph] }
    #expect(await host.got.isEmpty)
    #expect(await supplier.problems.settings?.contains("update graphcode there") == true)
    #expect(
      await supplier.problems.templates[graph.project.path]?.contains("update graphcode") == true)
  }

  @Test
  func nodGoesOnlyToAHostThatKnowsItAndThePersonIsToldOtherwise() async {
    var mac = GraphcodeSettings()
    mac.defaultBackend = .nod
    let settings = Settings()
    let withNod = HostSettings(mac, namesSessions: false, hasNod: true)
    settings.set(withNod)

    let old = Host()
    let toOld = supplier(settings)
    await toOld.connected(capabilities: Self.everything) { try await old.take($0) }
    #expect(await old.got == [.hostSettings(HostSettings(mac, namesSessions: false))])
    #expect(await toOld.hasConfirmedSettings())
    #expect(await toOld.problems.nod?.contains("too old for GraphCode Nod") == true)

    let new = Host()
    let toNew = supplier(settings)
    await toNew.connected(capabilities: Self.everything.union(["nod.v1", "nodChat.v1"])) {
      try await new.take($0)
    }
    #expect(await new.got == [.hostSettings(withNod)])
    #expect(await toNew.problems.nod == nil)

    settings.set(withNod.withoutNod)
    await toNew.refresh { [] }
    await toOld.refresh { [] }
    #expect(await new.got.last == .hostSettings(HostSettings(mac, namesSessions: false)))
    #expect(await old.got.count == 1)
    #expect(await toOld.problems.nod == nil)
  }

  @Test
  func aRuleChangedWhileTheOldOneIsOnItsWayGoesOnTheNextPass() async {
    let host = Host()
    let settings = Settings()
    let supplier = supplier(settings)
    let next = strict()
    await supplier.connected(capabilities: Self.everything) {
      if await host.got.isEmpty { settings.set(next) }
      try await host.take($0)
    }
    #expect(await host.got == [.hostSettings(HostSettings())])
    #expect(await !supplier.hasConfirmedSettings())
    await supplier.refresh { [] }
    #expect(await host.got == [.hostSettings(HostSettings()), .hostSettings(next)])
    #expect(await supplier.hasConfirmedSettings())
  }

  // MARK: - The files they are read from

  private func withDirectory(_ body: (URL) throws -> Void) throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("hsp-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try body(directory)
  }

  @Test
  func aDamagedSettingsFileIsAnErrorAndAMissingOneIsNot() throws {
    try withDirectory { directory in
      let none = try HostSettings(readFrom: directory)
      #expect(none == HostSettings(GraphcodeSettings(), namesSessions: false))
      let file = directory.appendingPathComponent("settings.json")
      for text in ["", "{\"claudePermissionMode\":\"from-the-future\"}"] {
        try Data(text.utf8).write(to: file)
        #expect(throws: HostSettings.Unreadable.self) { try HostSettings(readFrom: directory) }
      }
    }
  }

  @Test
  func aTemplateThatIsGoneLeavesTheSetAndOneThatCannotBeReadStopsIt() throws {
    try withDirectory { directory in
      let storage = TemplateStorage(
        homeDirectory: directory.appendingPathComponent("templates", isDirectory: true))
      let saved = try ["One", "Two"].map {
        try storage.save(PromptTemplate(name: $0, body: "Look"), to: .home, projectPath: nil)
          .template
      }
      var graph = graph
      graph.nodes = [LoopNode(title: "a", loopType: .timeBased)]
      graph.nodes.append(LoopNode(title: "b", loopType: .timeBased))
      for (index, id) in graph.nodes.ids.enumerated() {
        graph.nodes[id: id]?.templateFollow = TemplateFollow(id: saved[index].id, name: "x")
      }
      let url = storage.homeDirectory.appendingPathComponent(saved[1].fileName)
      let text = try Data(contentsOf: url)
      #expect(try FollowedTemplates(followedIn: graph, storage: storage).files.count == 2)

      for damaged in [Data(), Data([0xFF, 0xFE, 0xFF]), Data("---\nid: x".utf8)] {
        try damaged.write(to: url)
        #expect(throws: UnreadableTemplate(name: saved[1].fileName)) {
          try FollowedTemplates(followedIn: graph, storage: storage)
        }
      }
      // Not one that a loop follows.
      try text.write(to: url)
      try Data().write(to: storage.homeDirectory.appendingPathComponent("notes.md"))
      #expect(try FollowedTemplates(followedIn: graph, storage: storage).files.count == 2)

      try FileManager.default.removeItem(
        at: storage.homeDirectory.appendingPathComponent("notes.md"))
      try FileManager.default.removeItem(at: url)
      #expect(
        try FollowedTemplates(followedIn: graph, storage: storage).files.map(\.id)
          == [saved[0].id])
    }
  }

  @Test
  func theProjectSettingsPageSaysWhatIsWrong() throws {
    try withDirectory { directory in
      let path = "ssh://box.example/srv/app"
      #expect(HostSupplyProblems.lines(forProjectPath: path, in: directory).isEmpty)
      var problems = HostSupplyProblems()
      problems.hosts["ssh://box.example"] = .init(
        settings: "A", templates: [path: "B", "ssh://box.example/other": "C"], isAway: true)
      problems.save(in: directory)
      let lines = HostSupplyProblems.lines(forProjectPath: path, in: directory)
      #expect(lines.prefix(2) == ["A", "B"])
      #expect(lines.count == 3 && lines[2].contains("box.example can be reached"))
      #expect(HostSupplyProblems.lines(forProjectPath: "/srv/app", in: directory).isEmpty)
      HostSupplyProblems().save(in: directory)
      let left = try FileManager.default.contentsOfDirectory(atPath: directory.path)
      #expect(left.isEmpty)
    }
  }

  // MARK: - On the host

  @Test
  func aLoopThatAsksBecauseNoSettingsCameSaysWhy() async {
    let reason = "This loop asks before it acts"
    for why in [reason, nil] {
      let node = LoopNode(title: "Waits", loopType: .goalBased, goal: GoalSpec(summary: "Done"))
      let store = GraphStore(
        graph: LoopGraph(project: ProjectRef(path: "/srv/app", name: "app"), nodes: [node]),
        onReadActivity: { _, _ in "editing" },
        onReadPresence: { _, _ in PresenceReading(presence: .awaitingInput, confidence: .reported)
        },
        onReadStrictReason: { _ in why })
      await store.addConnection(id: UUID(), connection: Window())
      await store.pollPresence()
      #expect(await store.graph.nodes[id: node.id]?.activity == why)
      #expect(GraphcodeCommand.render(await store.graph).contains(reason) == (why != nil))
    }
  }

  @Test
  func aHostSaysWithTheGraphWhyItsLoopsAskUntilTheSettingsArrive() async throws {
    let isStrict = Mutable(true)
    let nodes: IdentifiedArrayOf<LoopNode> = [
      LoopNode(title: "a", loopType: .turnBased, backend: .codex),
      LoopNode(title: "b", loopType: .turnBased, backend: .codex),
      LoopNode(title: "c", loopType: .turnBased, backend: .pi),
    ]
    let store = GraphStore(
      graph: LoopGraph(project: ProjectRef(path: "/srv/app", name: "app"), nodes: nodes),
      onReadStrictReason: { isStrict.value && $0 != .pi ? "asks: \($0.rawValue)" : nil })
    let window = Window()
    await store.addConnection(id: window.id, connection: window)
    #expect(await window.graphs("/srv/app").last?.strictReasons == ["codex": "asks: codex"])
    #expect(await store.graph.strictReasons == nil)

    let before = await window.graphs("/srv/app").count
    isStrict.value = false
    // One that joins in between must not make the store forget the others.
    await store.addConnection(id: UUID(), connection: Window())
    await store.recheckStrictReasons()
    #expect(await window.graphs("/srv/app").count == before + 1)
    #expect(await window.graphs("/srv/app").last?.strictReasons == nil)
    await store.recheckStrictReasons()
    #expect(await window.graphs("/srv/app").count == before + 1)
  }

  @Test
  func strictReasonsAreOptionalOnTheWireAndNeverKept() throws {
    var graph = graph
    let plain = String(decoding: try JSONEncoder().encode(graph), as: UTF8.self)
    #expect(!plain.contains("strictReasons"))
    graph.strictReasons = ["codex": "asks"]
    let data = try JSONEncoder().encode(graph)
    let read = try JSONDecoder().decode(LoopGraph.self, from: data)
    #expect(read.strictReasons == ["codex": "asks"])
    #expect(graph.wireSnapshot().strictReasons == nil)
    var fields = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    fields["strictReasons"] = "from a newer version"
    let odd = try JSONDecoder().decode(
      LoopGraph.self, from: JSONSerialization.data(withJSONObject: fields))
    #expect(odd.strictReasons == nil)

    try withDirectory { directory in
      let own = ProjectPersistence(baseDirectory: directory)
      own.saveGraph(graph)
      #expect(own.loadGraph(path: graph.project.path)?.strictReasons == nil)
      let hosted = HostedGraphs(directory: directory)
      hosted.save(graph)
      let kept = hosted.load(graph.project.path)
      hosted.flush()
      #expect(kept != nil && kept?.strictReasons == nil)
      let again = HostedGraphs(directory: directory).load(graph.project.path)
      #expect(again != nil && again?.strictReasons == nil)
    }
  }

  @Test
  func theMacShowsAHostsReasonsAsPlainWordsAboutBackendsItKnows() async {
    let project = HostedProject(
      path: graph.project.path, lastKnown: nil, replayStore: DaemonReplayStore(), save: { _ in },
      onConnectionFailure: { _ in })
    var sent = graph
    sent.strictReasons = ["codex": "asks\u{1B}[31m\nfirst", "someone": "else"]
    await project.show(.graphChanged(sent))
    #expect(await project.current?.strictReasons == ["codex": "asks[31mfirst"])
    sent.strictReasons = nil
    await project.show(.graphChanged(sent))
    #expect(await project.current?.strictReasons == nil)
  }

  @Test
  func aTemplateThatArrivesLateIsNoLongerCalledMissing() async {
    let template = PromptTemplate(name: "Nightly", body: "Look")
    var node = LoopNode(title: "Nightly", loopType: .timeBased)
    node.templateFollow = TemplateFollow(id: template.id, name: "Nightly", missing: true)
    var other = LoopNode(title: "Other", loopType: .timeBased)
    other.templateFollow = TemplateFollow(id: UUID(), name: "Other", missing: true)
    let store = GraphStore(
      graph: LoopGraph(project: ProjectRef(path: "/srv/app", name: "app"), nodes: [node, other]),
      onResolveTemplate: { id, _ in id == template.id ? template : nil })
    await store.recheckMissingTemplates()
    #expect(await store.graph.nodes[id: node.id]?.templateFollow?.missing == false)
    #expect(await store.graph.nodes[id: other.id]?.templateFollow?.missing == true)
  }
}

private final class Mutable: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: Bool
  init(_ value: Bool) { stored = value }
  var value: Bool {
    get { lock.withLock { stored } }
    set { lock.withLock { stored = newValue } }
  }
}

/// The same over real ssh, from the Mac's files to the host's.
@Suite(.serialized, .enabled(if: LoopbackSSH.isAvailable), .timeLimit(.minutes(3)))
struct HostSupplyLinkTests: ProjectHubTesting {
  private static let current = ["relay.v1", "settings.v1", "templates.v1"]

  private func hostDirectory(_ rig: LoopbackSSH) -> URL {
    URL(fileURLWithPath: rig.home + "/.graphcode", isDirectory: true)
  }

  private func mode(on rig: LoopbackSSH) -> GraphcodeSettings.ClaudePermissionMode {
    GraphcodeSettingsStore.load(
      from: hostDirectory(rig).appendingPathComponent("settings.json")
    ).claudePermissionMode
  }

  private func choose(_ mode: GraphcodeSettings.ClaudePermissionMode, on rig: LoopbackSSH) {
    var settings = GraphcodeSettings()
    settings.claudePermissionMode = mode
    GraphcodeSettingsStore.save(
      settings, to: rig.directory.appendingPathComponent("settings.json"))
  }

  @Test
  func theHostGoesByTheMacsSettingsAndTheirChanges() async throws {
    try await withMac { mac in
      try Data().write(to: RemoteDaemons.hostMark(in: hostDirectory(mac.rig)))
      #expect(mode(on: mac.rig) == .manual)
      choose(.acceptEdits, on: mac.rig)
      let daemon = try HostDaemon(mac.rig, capabilities: Self.current, isServing: true)
      defer { daemon.stop() }
      let onHost = Window()
      let project = mac.rig.projectOnHost
      await daemon.registry.addConnection(id: onHost.id, connection: onHost)
      for command in [DaemonCommand.restoreOpenProjects, .openProject(path: project)] {
        await daemon.registry.handle(command, connectionID: onHost.id)
      }
      await daemon.registry.handle(create(UUID(), in: project), connectionID: onHost.id)
      let reasons = await onHost.graphs(project).last?.strictReasons
      #expect(reasons?.keys.sorted() == ["claudeCode"])
      _ = await mac.window(restoring: true)
      #expect(await settles { mode(on: mac.rig) == .acceptEdits })
      let isCleared = await settles { await onHost.graphs(project).last?.strictReasons == nil }
      #expect(isCleared)

      choose(.auto, on: mac.rig)
      #expect(
        await settles {
          await mac.registry.followHosts()
          return mode(on: mac.rig) == .auto
        })
      #expect(
        !FileManager.default.fileExists(
          atPath: hostDirectory(mac.rig).appendingPathComponent("settings.json").path))
    }
  }

  @Test
  func aFollowedTemplateReachesTheHostAndStaysWhenTheMacCannotReadIt() async throws {
    try await withMac { mac in
      let host = hostDirectory(mac.rig)
      try Data().write(to: RemoteDaemons.hostMark(in: host))
      let storage = TemplateStorage(
        homeDirectory: mac.rig.directory.appendingPathComponent("templates", isDirectory: true))
      let template = try storage.save(
        PromptTemplate(name: "Nightly", body: "First"), to: .home, projectPath: nil
      ).template
      let daemon = try HostDaemon(mac.rig, capabilities: Self.current, isServing: true)
      defer { daemon.stop() }
      let window = await mac.window(restoring: true)
      let store = HostTemplateStore(directory: host)
      func body() -> String? {
        store.template(withID: template.id, projectPath: mac.rig.projectOnHost)?.body
      }
      let draft = NodeDraft(
        title: "Nightly", loopType: .timeBased, triggerPrompt: "/loop 1h Look",
        templateFollow: TemplateFollow(id: template.id, name: "Nightly"))
      let made = await settles {
        await mac.registry.apply(
          .graphCommand(projectPath: mac.remote, command: .createNode(draft)),
          connectionID: window.id)?.succeeded == true
      }
      try #require(made)
      let arrived = await settles { body() == "First" }
      #expect(arrived)

      let file = storage.homeDirectory.appendingPathComponent(template.fileName)
      try Data().write(to: file)
      func notes() -> [String] {
        HostSupplyProblems.lines(forProjectPath: mac.remote, in: mac.rig.directory)
      }
      let isSaid = await settles {
        await mac.registry.followHosts()
        return notes().contains { $0.contains("\(template.fileName) cannot be read") }
      }
      #expect(isSaid)
      #expect(body() == "First")

      try FileManager.default.removeItem(at: file)
      let isGone = await settles {
        await mac.registry.followHosts()
        return body() == nil && notes().isEmpty
      }
      #expect(isGone)
    }
  }

  /// The host takes the settings and never answers for the templates.
  @Test
  func stoppingTheLinkEndsWhatWaitsForAHostThatDoesNotAnswer() async throws {
    let rig = try LoopbackSSH()
    defer { rig.stop() }
    let path = rig.projectOnHost
    let asked = Counter()
    let capabilities = Self.current
    let daemon = try ScriptedDaemon(rig) { _, frame in
      guard let sent = try? JSONDecoder().decode(DaemonWireEnvelope.self, from: frame) else {
        return []
      }
      let reply: DaemonWireEnvelope
      switch (sent.requestID, sent.command) {
      case (nil, _): reply = .helloResponse(selectedVersion: 2, capabilities: capabilities)
      case (let id?, .openProject):
        reply = .response(
          id: id,
          event: .graphChanged(LoopGraph(project: ProjectRef(path: path, name: "app"))))
      case (_, .followedTemplates):
        asked.add()
        return []
      case (let id?, _): reply = .success(id: id)
      }
      return (try? JSONEncoder().encode(reply)).map { [$0] } ?? []
    }
    defer { daemon.stop() }
    let supplier = HostSupplier(host: "box", source: .files(in: rig.directory))
    let link = link(rig, supplier: supplier)
    await start(link)
    try #require(await settles { await link.state == .connected })

    let graph = LoopGraph(project: ProjectRef(path: rig.location.projectPath, name: "app"))
    let first = Task { await link.supply { [graph] } }
    try #require(await settles { asked.value == 1 })
    let second = Task { await link.supply { [graph] } }
    let begun = ContinuousClock.now
    await link.stop()
    await first.value
    await second.value
    // It would wait five seconds for each answer.
    #expect(ContinuousClock.now - begun < .seconds(4))
    #expect(asked.value == 1)
  }

  @Test
  func settingsCountOnlyOnceConfirmedOnTheConnectionThereIsNow() async throws {
    try await withMac { mac in
      try Data().write(to: RemoteDaemons.hostMark(in: hostDirectory(mac.rig)))
      let location = mac.rig.location
      func missing() async -> String? { await mac.registry.missingSettings(on: location) }
      #expect(await missing()?.contains("is not connected") == true)

      let daemon = try HostDaemon(mac.rig, capabilities: Self.current, isServing: true)
      _ = await mac.window(restoring: true)
      let isConfirmed = await settles { await missing() == nil }
      #expect(isConfirmed)

      // A change counts as missing until the host has it too.
      choose(.acceptEdits, on: mac.rig)
      #expect(await missing() != nil)
      let isConfirmedAgain = await settles {
        await mac.registry.followHosts()
        return await missing() == nil
      }
      #expect(isConfirmedAgain)
      #expect(mode(on: mac.rig) == .acceptEdits)

      try Data("{".utf8).write(to: mac.rig.directory.appendingPathComponent("settings.json"))
      let isUnreadable = await settles {
        await mac.registry.followHosts()
        return await missing()?.contains("cannot be read") == true
      }
      #expect(isUnreadable)
      choose(.acceptEdits, on: mac.rig)

      // What an earlier connection confirmed says nothing about this one.
      daemon.stop()
      let isLost = await settles { await missing() != nil }
      #expect(isLost)
    }
  }

  @Test
  func anOlderHostNeverConfirmsTheSettings() async throws {
    try await withMac { mac in
      let daemon = try HostDaemon(mac.rig, isServing: true)
      defer { daemon.stop() }
      _ = await mac.window(restoring: true)
      let isSaid = await settles {
        await mac.registry.missingSettings(on: mac.rig.location)?
          .contains("update graphcode there") == true
      }
      #expect(isSaid)
    }
  }

  @Test
  func aDaemonThatIsNoHostTakesNeither() async throws {
    try await withMac { mac in
      let daemon = try HostDaemon(mac.rig, capabilities: Self.current, isServing: true)
      defer { daemon.stop() }
      _ = await mac.window(restoring: true)
      #expect(
        await settles {
          HostSupplyProblems.lines(forProjectPath: mac.remote, in: mac.rig.directory)
            .contains { $0.contains("has not taken this yet") }
        })
      #expect(
        !FileManager.default.fileExists(
          atPath: HostSettingsFile(directory: hostDirectory(mac.rig)).url.path))
    }
  }
}
