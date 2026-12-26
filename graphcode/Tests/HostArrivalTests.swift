import Foundation
import Testing

@testable import GraphcodeKit

/// A host that has just been given a project, by what it knows itself: the Mac is not there.
@Suite(.timeLimit(.minutes(1)))
struct HostArrivalTests: HostLinkTesting {
  private typealias Host = HostHandoverTests.Host
  private let macName = "ssh://dev@box/srv/app"

  private func serving(_ body: (Host) async throws -> Void) async throws {
    let host = try Host()
    defer { host.remove() }
    try await RemoteDaemons.$servingOverride.withValue(true) { try await body(host) }
  }

  private func client(_ registry: ProjectRegistry, _ mode: DaemonProtocolMode) async -> Window {
    let window = Window()
    await registry.addConnection(id: window.id, connection: window, mode: mode)
    return window
  }

  private func post(_ text: String, in project: String) -> DaemonCommand {
    .graphCommand(
      projectPath: project, command: .mailroomPost(text: text, topic: nil, from: nil))
  }

  private func posts(_ host: Host) -> [String] {
    host.persistence.loadGraph(path: host.project)?.mailroom.map(\.body) ?? []
  }

  private func waiting(_ host: Host) async throws -> [RelayedCommand] {
    try await RelayOutbox(
      host: HubRelay.peer, directory: host.support.appendingPathComponent("relay")
    ).waiting
  }

  /// Loops from before the handover use the Mac's name, and the Mac has not told it yet.
  @Test
  func theHostKnowsTheMacsNameFromTheMomentItOwnsTheProject() async throws {
    try await serving { host in
      let arrivals = HandoverArrivals(supportDirectory: host.support)
      try arrivals.expect(host.project, macName: macName)
      try host.own("mac", 1)
      let registry = await host.registry()
      let loop = await client(registry, .v1)
      await registry.handle(post("before", in: macName), connectionID: loop.id)
      #expect(try await waiting(host).map(\.projectPath) == [macName])
      #expect(posts(host).isEmpty)

      try host.own("host", 2)
      await registry.handle(post("by the Mac's name", in: macName), connectionID: loop.id)
      await registry.handle(post("by its own", in: host.project), connectionID: loop.id)
      #expect(await settles { posts(host).suffix(2) == ["by the Mac's name", "by its own"] })
      #expect(host.persistence.loadOpenProjects() == [host.project])

      // The Mac's list, sent once more before the project is in it.
      let mac = await client(registry, .v2(version: 2))
      let other = ProjectNamePair(macName: "ssh://dev@box/srv/other", hostName: "/srv/other")
      _ = await registry.apply(.nameProjects([other]), connectionID: mac.id)
      await registry.handle(post("later", in: macName), connectionID: loop.id)
      #expect(await settles { posts(host).last == "later" })
      _ = await registry.apply(.deleteProjectGraph(path: host.project), connectionID: mac.id)
      #expect(arrivals.load(host.project) == nil)
    }
  }

  /// The Mac's list no longer has the project by then, so only the host can know its name.
  @Test
  func aHostStartedAgainWhileItLetsGoPassesOnWhatItHeld() async throws {
    try await serving { host in
      let arrivals = HandoverArrivals(supportDirectory: host.support)
      try arrivals.expect(host.project, macName: macName)
      try host.own("host", 2)
      try host.freezes.freeze(host.project, attempt: UUID())
      let held = await host.registry()
      let loop = await client(held, .v1)
      await held.handle(post("held", in: macName), connectionID: loop.id)
      #expect(posts(host).isEmpty)

      try host.own("mac", 3)
      let registry = await host.registry()
      let mac = await client(registry, .v2(version: 2))
      for _ in 0..<2 {
        let answer = await registry.apply(
          .hostHandover(.init(action: .letGo, projectPath: host.project, limit: 5)),
          connectionID: mac.id)
        #expect(answer?.error == nil)
      }
      #expect(try await waiting(host).map(\.projectPath) == [macName])
      #expect(arrivals.load(host.project) == nil)
    }
  }

  @Test
  func theNameComesWithTheCopyAndGoesWithAnUndo() throws {
    let host = try Host()
    defer { host.remove() }
    let arrivals = HandoverArrivals(supportDirectory: host.support)
    let graph = try JSONEncoder().encode(
      LoopGraph(project: ProjectRef(path: host.project, name: "app"), nodes: [host.node]))
    let runner = HandoverCallRunner(
      supportDirectory: host.support, daemon: HostDaemonCaller(), expire: {})
    let id = UUID()
    func call(_ name: HandoverCall.Name, _ step: Int) throws -> HandoverAnswer.Refusal? {
      let request = HandoverCall(
        name: name, id: id, position: .init(round: 0, step: step), project: host.project,
        macName: macName, limit: 240)
      return try HandoverAnswer.read(
        runner.answer(request.encoded(), started: Date()))?.answer.refusal
    }
    try HandoverFiles(supportDirectory: host.support, project: host.project, id: id)
      .stage(HandoverBundle(files: [HandoverFiles.graphName: graph]))
    #expect(try call(.install, 6) == nil)
    #expect(arrivals.load(host.project)?.macName == macName)
    #expect(arrivals.owned(macName: macName) == nil)
    #expect(try call(.putBack, 7) == nil)
    #expect(arrivals.load(host.project) == nil)
  }
}
