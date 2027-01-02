import AppKit
import ComposableArchitecture
import Foundation
import SwiftUI
import Testing

@testable import GraphcodeKit
@testable import graphcode

@Suite(.serialized)
struct NodAvailabilityTests {
  private static let remote = "ssh://someone@box/~/project"
  private static let codespace = "codespace://fluffy-space/workspaces/project"

  /// Changes nothing for a task that has no ramp of its own.
  static let letTasksDecide: Void = {
    let before = NodRuntimeLocation.isAvailable
    NodRuntimeLocation.isAvailable = {
      NodRuntimeLocator.switchHere?() ?? NodRuntimeLocator.rampHere ?? before()
    }
  }()

  func withNod(_ isOn: Bool = true, _ body: () async throws -> Void) async rethrows {
    Self.letTasksDecide
    try await NodRuntimeLocator.$binaryHere.withValue(URL(fileURLWithPath: "/r/graphcode-nod")) {
      try await NodRuntimeLocator.$rampHere.withValue(isOn) { try await body() }
    }
  }

  private func store(at path: String) -> GraphStore {
    GraphStore(graph: LoopGraph(project: ProjectRef(path: path, name: "project")))
  }

  @Test func thePlaceDecidesOnceNodIsOn() async {
    await withNod {
      #expect(NodAvailability.refusal(forProjectAt: "/p") == nil)
      #expect(NodAvailability.refusal(forProjectAt: "graphcode://global") == nil)
      #expect(NodAvailability.refusal(forProjectAt: Self.remote) == .overSSH)
      #expect(
        NodAvailability.refusal(forProjectAt: Self.codespace)
          == .notMovable("GraphCode Nod can't run in a codespace"))
      #expect(NodAvailability.placeRefusal(of: .codex, forProjectAt: Self.remote) == nil)
    }
    await withNod(false) {
      #expect(NodAvailability.refusal(forProjectAt: "/p") == .notEnabled)
      #expect(NodAvailability.refusal(forProjectAt: Self.remote) == .remoteMachine)
      #expect(NodAvailability.refusal(forProjectAt: Self.codespace) == .remoteMachine)
    }
  }

  @Test func theStoreAndTheCommandLineRefuseWithTheSameWords() async throws {
    try await withNod {
      let store = store(at: Self.remote)
      let result = await store.handle(
        .createNode(NodeDraft(title: "Chat", loopType: .sketch, backend: .nod)))
      guard case .rejected(let message, _) = result else {
        Issue.record("expected a refusal, got \(result)")
        return
      }
      let words = "GraphCode Nod can't run while this Mac runs the project over ssh"
      #expect(message == "node creation refused: \(words)")
      #expect(await store.graph.nodes.isEmpty)
      #expect(GraphcodeCommand.describe(.nodUnavailable(.overSSH)) == "refused: \(words)")
      #expect(
        throws: GraphcodeCommand.ParseError.nodUnavailable(.overSSH),
        performing: {
          try GraphcodeCommand.parse([
            "node", "create", Self.remote, "--title", "Chat", "--type", "main", "--backend", "nod",
          ])
        })
      _ = await store.handle(
        .createNode(NodeDraft(title: "Chat", loopType: .sketch, backend: .codex)))
      #expect(await store.graph.nodes.count == 1)
    }
  }

  /// The host's own daemon: its Mac has to have Nod on, and the files have to be there.
  @Test func aHostTakesNodLoopsOnceItsMacHasNodOnAndTheFilesAreThere() async {
    func create() async -> String? {
      await store(at: "/p").handle(
        .createNode(NodeDraft(title: "Chat", loopType: .sketch, backend: .nod))
      ).refusal
    }
    await NodAvailability.$hostOverride.withValue(true) {
      await withNod(false) {
        #expect(await create()?.contains("is not enabled on this install yet") == true)
      }
      await withNod {
        #expect(await create() == nil)
        await NodRuntimeLocator.$binaryHere.withValue(nil) {
          #expect(await create()?.contains("has not arrived on this machine yet") == true)
        }
      }
    }
  }

  @Test func nodAsTheUsualAgentGoesToAHostOnlyWithNodItself() async throws {
    try await withNod {
      let mac = GraphcodeSettings(defaultBackend: .nod)
      let settings = HostSettings(mac, namesSessions: false, hasNod: true)
      #expect(settings.defaultBackend == "nod")
      #expect(settings.applied(to: GraphcodeSettings()).settings.defaultBackend == .nod)
      #expect(settings.withoutNod.defaultBackend == nil)
      #expect(HostSettings(mac, namesSessions: false).defaultBackend == nil)
    }
  }

  @Test func theMacNamesWhatIsMissingOnTheHost() async throws {
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("nod-missing-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let path = "ssh://dev@box/srv/app"
    let location = try #require(RemoteProjectLocation.parse(projectPath: path))
    let host = DelegatedProjects.host(of: location)
    func refusal() -> NodAvailability.Refusal? {
      NodAvailability.refusal(at: location, projectPath: path, in: folder)
    }
    func note(_ problem: String?) {
      var notes = HostNodNotes()
      notes.hosts[host] = .init(version: "1", problem: problem)
      notes.save(in: folder)
    }
    try await withNod {
      note(nil)
      #expect(refusal() == .overSSH)
      try DelegatedProjects(directory: folder).add(macName: path)
      #expect(refusal() == nil)
      note("There is too little disk space.")
      #expect(refusal() == .missingThere("There is too little disk space"))
      HostNodNotes().save(in: folder)
      #expect(refusal() == .missingThere("GraphCode Nod has not arrived on box yet"))
      note(nil)
      var problems = HostSupplyProblems()
      problems.hosts[host] = .init(nod: "GraphCode on box is too old")
      problems.save(in: folder)
      #expect(refusal() == .missingThere("GraphCode on box is too old"))
    }
    await withNod(false) {
      #expect(refusal() == .notEnabled)
    }
  }

  @Test func nodLoopsInsideACompositeOrABundleAreRefusedWithTheRest() async {
    let inside = LoopGraph(
      project: ProjectRef(path: "/p", name: "p"),
      nodes: [LoopNode(title: "Chat", backend: .nod)])
    await withNod {
      let store = store(at: Self.remote)
      let composite = await store.handle(
        .createNode(
          NodeDraft(title: "Routine", loopType: .composite, backend: .claudeCode, subGraph: inside))
      )
      #expect(composite.refusal?.contains("over ssh") == true)
      _ = await store.handle(
        .importNodes(GraphImportRequest(snapshot: inside, memoryByNodeID: [:])))
      #expect(await store.graph.nodes.isEmpty)

      let here = self.store(at: "/p")
      _ = await here.handle(
        .importNodes(GraphImportRequest(snapshot: inside, memoryByNodeID: [:])))
      #expect(await here.graph.nodes.count == 1)
    }
  }

  @Test func aLoopThatAlreadyExistsIsStoppedWithTheReason() async throws {
    await withNod {
      let node = LoopNode(title: "Chat", loopType: .goalBased, backend: .nod)
      let failure = await ProviderPath.missingProvider(for: node, projectPath: Self.remote)
      #expect(
        failure?.title == "GraphCode Nod can't run while this Mac runs the project over ssh")
      #expect(failure?.message.contains("PATH") == false)
      #expect(ZmxSessionLauncher.executable(forNode: node, projectPath: Self.remote) == nil)
      #expect(ZmxSessionLauncher.executable(forNode: node, projectPath: "/p") != nil)
      #expect(await ProviderPath.missingProvider(for: node, projectPath: "/p") == nil)
    }
    // An older app reads the failure without the words, and an older daemon's has none.
    let plain = LaunchFailure(executable: "claude", backend: .claudeCode)
    let sent = String(decoding: try JSONEncoder().encode(plain), as: UTF8.self)
    #expect(!sent.contains("reason"))
  }

  /// Nothing of it can be there, so its machine is not called for it.
  @Test func aLoopThatCannotRunThereNeverCallsItsMachine() async throws {
    let path = "ssh://nobody@127.0.0.1:1/tmp/p"
    let location = try #require(RemoteProjectLocation.parse(projectPath: path))
    let dials = LockIsolated(0)
    try await withNod {
      await ZmxSessionLauncher.$dialsForTests.withValue({ _ in
        dials.withValue { $0 += 1 }
        return true
      }) {
        let nod = LoopNode(title: "Chat", loopType: .goalBased, backend: .nod)
        _ = await ZmxSessionLauncher.resume(nod, projectPath: path)
        await ZmxSessionLauncher.kill(nod, projectPath: path)
        #expect(dials.value == 0)
        #expect(await !RemoteSocketForwarder.shared.isForwarding(to: location))
        await ZmxSessionLauncher.kill(
          LoopNode(title: "Codex", backend: .codex), projectPath: path)
        #expect(dials.value == 1)
      }
    }
  }

  @Test func theMenuGreysNodAndSaysWhy() async {
    await withNod {
      let entry = AgentMenuSection.sections(for: .sketch, projectPath: Self.remote)[0].entries[0]
      #expect(entry.backend == .nod)
      #expect(!entry.isEnabled)
      #expect(entry.note == "not over ssh")
      #expect(entry.refusal == .overSSH)
      let here = AgentMenuSection.sections(for: .sketch, projectPath: "/p")
      #expect(here[0].entries[0].isEnabled)
      #expect(
        AgentMenuSection.sections(for: .sketch, projectPath: Self.remote)[1]
          == AgentMenuSection.sections(for: .sketch)[1])
    }
  }

  @MainActor
  @Test func theFormStartsWithAnotherAgentAndNeverSendsNod() async {
    await withNod {
      var state = ProjectFeature.State(
        graph: LoopGraph(project: ProjectRef(path: Self.remote, name: "project")))
      let feature = ProjectFeature()
      _ = feature.openNodeForm(&state, backend: .nod, parentNodeID: nil)
      #expect(state.draftBackend != .nod)
      #expect(state.nodRefusal == nil)

      state.draftBackend = .nod
      state.draftLoopType = .sketch
      state.showingNewNodeForm = true
      #expect(state.nodRefusal == .overSSH)
      #expect(state.draft.isValid)
      _ = feature.confirmCreateNode(&state)
      #expect(state.showingNewNodeForm)
    }
  }

  @Test func aMachineThatCanNeverRunAProjectIsNotOfferedAMove() async throws {
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("nod-unfit-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let location = try #require(RemoteProjectLocation.parse(projectPath: Self.remote))
    func refusal() -> NodAvailability.Refusal? {
      NodAvailability.refusal(at: location, projectPath: Self.remote, in: folder)
    }
    await withNod(false) {
      UnfitHosts.note(.notLinux("Darwin"), of: location, in: folder)
      #expect(UnfitHosts.read(in: folder).reasons.isEmpty)
    }
    await withNod {
      UnfitHosts.note(.notLinux("Darwin"), of: location, in: folder)
      #expect(
        refusal()
          == .notMovable(
            "GraphCode Nod can't run on \(location.host). It runs Darwin. "
              + "GraphCode can set up its daemon only on Linux"))
      UnfitHosts.note(.diskFull(neededMB: 1000, freeMB: 1), of: location, in: folder)
      #expect(refusal() == .overSSH)
      UnfitHosts.note(.glibcTooOld("2.31"), of: location, in: folder)
      #expect(refusal() != .overSSH)
      UnfitHosts.note(nil, of: location, in: folder)
      #expect(refusal() == .overSSH)
    }
  }
}

extension GraphStoreCommandResult {
  fileprivate var refusal: String? {
    if case .rejected(let message, _) = self { message } else { nil }
  }
}
