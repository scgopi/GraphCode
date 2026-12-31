import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit
@testable import graphcode

/// A chat with a Nod loop on a host, from the app's client through both daemons and real ssh to
/// the runtime's own files. Only the runtime is a stand-in.
@Suite(.serialized, .timeLimit(.minutes(2)), .enabled(if: LoopbackSSH.isAvailable))
struct NodHostWholeTests: ProjectHubTesting {
  private static let able = ["relay.v1", "settings.v1", "nod.v1", "nodChat.v1"]

  private struct World {
    let mac: Mac
    let host: HostDaemon
    let app: HostDaemon
    let node: UUID
    let state: URL
    var log: URL { state.appendingPathComponent("events.jsonl") }
    var loop: NodHostedLoop { NodHostedLoop(projectPath: mac.remote, nodeID: node)! }
    func line(_ node: UUID? = nil) -> HostedNodLine {
      HostedNodLine(
        projectPath: mac.remote, nodeID: node ?? self.node,
        socket: URL(fileURLWithPath: mac.rig.macSocket))
    }
  }

  private func withWorld(
    capabilities: [String] = able, _ body: (World) async throws -> Void
  ) async throws {
    NodAvailabilityTests.letTasksDecide
    try await NodRuntimeLocator.$binaryHere.withValue(URL(fileURLWithPath: "/r/graphcode-nod")) {
      try await NodRuntimeLocator.$rampHere.withValue(true) {
        try await withMac { mac in
          let home = URL(fileURLWithPath: mac.rig.home + "/.graphcode", isDirectory: true)
          try Data().write(to: RemoteDaemons.hostMark(in: home))
          let host = try HostDaemon(mac.rig, capabilities: capabilities, isServing: true)
          defer { host.stop() }
          let node = UUID()
          let window = await mac.window(restoring: true)
          let made = await makes(node, on: host, in: mac.rig.projectOnHost)
          try #require(made)
          try #require(await settles { await window.nodes(mac.remote).contains(node) })
          let app = try HostDaemon(at: mac.rig.macSocket, registry: mac.registry)
          defer { app.stop() }
          let state = home.appendingPathComponent("nod/\(node.uuidString)", isDirectory: true)
          try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
          try await body(World(mac: mac, host: host, app: app, node: node, state: state))
        }
      }
    }
  }

  /// Not in `withWorld`: a wait beside those in `#expect` can get the code of one of them.
  private func makes(_ node: UUID, on host: HostDaemon, in path: String) async -> Bool {
    await settles {
      await NodAvailability.$hostOverride.withValue(true) {
        await host.registry.apply(
          .graphCommand(
            projectPath: path,
            command: .createNode(
              NodeDraft(id: node, title: "Chat", loopType: .sketch, backend: .nod))),
          connectionID: await local(host, path))?.succeeded == true
      }
    }
  }

  private func local(_ host: HostDaemon, _ path: String) async -> UUID {
    let window = Window()
    await host.registry.addConnection(id: window.id, connection: window)
    await host.registry.handle(.openProject(path: path), connectionID: window.id)
    return window.id
  }

  @Test func theLogOfAHostIsReadThroughTheMac() async throws {
    try await withWorld { world in
      let text = "{\"v\":1,\"seq\":1}\n"
      try Data(text.utf8).write(to: world.log)
      let line = world.line()
      let answer = try await line.ask(.events(log: nil, at: 0))
      guard case .events(_, 0, let data, let size) = answer else {
        Issue.record("\(answer)")
        return
      }
      #expect(data == Data(text.utf8))
      #expect(size == text.utf8.count)
      await line.close()
    }
  }

  @Test func onlyANodLoopOfThatProjectIsAnswered() async throws {
    try await withWorld { world in
      let line = world.line(UUID())
      await #expect(throws: HostedNodLine.Failure.refused("there is no such Nod loop there")) {
        try await line.ask(.card)
      }
      await line.close()
    }
  }

  @Test func aProgramOnAHostCannotUseAChatThroughTheMac() async throws {
    try await withWorld { world in
      let hub = URL(fileURLWithPath: world.mac.rig.hubSocket)
      let line = HostedNodLine(projectPath: world.mac.remote, nodeID: world.node, socket: hub)
      let before = world.host.commands
      let answer = NodCommand.resolvePermission(.init(askID: "a", decision: .alwaysAllow))
      for request in [NodHostRequest.card, .command(id: UUID(), answer, keep: ["rm *"])] {
        let failure = await #expect(throws: HostedNodLine.Failure.self) {
          try await line.ask(request)
        }
        guard case .refused(let reason)? = failure else {
          Issue.record("\(String(describing: failure))")
          return
        }
        #expect(reason.contains("only GraphCode itself"))
      }
      #expect(world.host.commands == before)
      await line.close()
    }
  }

  @Test func nothingIsAskedWhileNodIsOff() async throws {
    try await withWorld { world in
      let on = world.line()
      guard case .card = try await on.ask(.card) else {
        Issue.record("no card while Nod is on")
        return
      }
      await on.close()
      let socket = world.mac.rig.macSocket + "x"
      let app = try NodRuntimeLocator.$rampHere.withValue(false) {
        try HostDaemon(at: socket, registry: world.mac.registry)
      }
      defer { app.stop() }
      let before = world.host.commands
      let off = HostedNodLine(
        projectPath: world.mac.remote, nodeID: world.node, socket: URL(fileURLWithPath: socket))
      await #expect(
        throws: HostedNodLine.Failure.refused(NodAvailability.Refusal.notEnabled.sentence)
      ) { try await off.ask(.card) }
      #expect(world.host.commands == before)
      await off.close()
    }
  }

  @Test func anOlderHostIsNeverSentIt() async throws {
    try await withWorld(capabilities: ["relay.v1", "settings.v1", "nod.v1"]) { world in
      let line = world.line()
      let failure = await #expect(throws: HostedNodLine.Failure.self) { try await line.ask(.card) }
      guard case .refused(let reason)? = failure else {
        Issue.record("\(String(describing: failure))")
        return
      }
      #expect(reason.contains("is too old for GraphCode Nod"))
      await line.close()
    }
  }

  @Test func aFileOfThisMacArrivesOnTheHost() async throws {
    try await withWorld { world in
      let file = world.mac.rig.directory.appendingPathComponent("big picture.png")
      let data = Data((0..<(NodHostLimits.piece * 2 + 7)).map { UInt8(truncatingIfNeeded: $0) })
      try data.write(to: file)
      let client = NodHostClient.live(line: { _ in world.line() })
      let path = try await client.put(world.loop, file)
      #expect(path.hasPrefix(world.state.path))
      #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == data)
    }
  }

  /// The connection is cut again and again while the log grows.
  @Test func theChatGoesOnAfterALostConnectionWithNothingLostOrDoubled() async throws {
    try await withWorld { world in
      try Data().write(to: world.log)
      let writer = Task {
        let handle = try FileHandle(forWritingTo: world.log)
        defer { try? handle.close() }
        for seq in 1...60 {
          let record =
            #"{"v":1,"seq":\#(seq),"at":"2026-10-01T20:00:00Z","type":"assistantText","turn":1,"messageID":"m\#(seq)","delta":"t","final":true}"#
          try handle.write(contentsOf: Data((record + "\n").utf8))
          try await Task.sleep(for: .milliseconds(40))
          if seq % 20 == 0 { world.host.dropNewest() }
        }
      }
      let client = NodHostClient.live(line: { _ in world.line() })
      var seen: [Int] = []
      for await news in client.news(world.loop) {
        guard case .records(let records, let isWhole) = news else { continue }
        if isWhole { seen = [] }
        seen += records.map(\.seq)
        if seen.last == 60 { break }
      }
      try await writer.value
      #expect(seen == Array(1...60))
    }
  }
}
