import Foundation
import Testing

@testable import GraphcodeKit

/// Commands that come in at the very moment the last held message is out.
@Suite(.timeLimit(.minutes(2)))
struct HostArrivalRaceTests: HostArrivalTesting {
  typealias Host = HostHandoverTests.Host

  /// Keeps commands for the project coming until `body` is over. None of them is a message.
  private func busy(
    _ registry: ProjectRegistry, _ host: Host, while body: () async throws -> Void
  ) async throws {
    let looks = (0..<16).map { _ in
      Task {
        let window = await client(registry, .v2(version: 2))
        while !Task.isCancelled {
          await registry.handle(.openProject(path: host.project), connectionID: window.id)
        }
      }
    }
    defer { looks.forEach { $0.cancel() } }
    try await body()
  }

  private func arrives(_ texts: [String], _ host: Host) async -> Bool {
    for _ in 0..<50 {
      if posts(host) == texts { return true }
      try? await Task.sleep(for: .milliseconds(100))
    }
    return false
  }

  @Test(arguments: 1...10)
  func aCommandAtTheEndOfTheArrivalKeepsNoMessageBack(_ round: Int) async throws {
    try await serving { host in
      let arrivals = try arrived(host)
      try host.own("host", 2)
      let registry = await host.registry()
      let loop = await client(registry, .v1)
      await registry.handle(post("held", in: host.project), connectionID: loop.id)
      try await busy(registry, host) {
        #expect(await delivered(registry, host) == nil)
        #expect(await settles { arrivals.load(host.project)?.stage == .settled })
      }
      await registry.handle(post("late", in: host.project), connectionID: loop.id)
      #expect(await arrives(["held", "late"], host), "\(posts(host))")
      #expect(await loop.errors.isEmpty)
    }
  }

  /// The same moment, and the Mac takes the project back right then.
  @Test(arguments: 1...10)
  func norWhenTheProjectIsTakenBackRightThen(_ round: Int) async throws {
    try await serving { host in
      _ = try arrived(host)
      try host.own("host", 2)
      let registry = await host.registry()
      let mac = await client(registry, .v2(version: 2))
      let loop = await client(registry, .v1)
      await registry.handle(post("1", in: macName), connectionID: loop.id)
      func ask(_ action: HostHandoverCommand.Action) async -> String? {
        await registry.apply(
          .hostHandover(.init(action: action, projectPath: host.project, limit: 5)),
          connectionID: mac.id)?.error
      }
      try await busy(registry, host) {
        #expect(await ask(.freeze) == nil)
        await registry.handle(post("2", in: macName), connectionID: loop.id)
        try host.own("mac", 3)
        #expect(await ask(.letGo) == nil)
      }
      await registry.handle(post("3", in: macName), connectionID: loop.id)
      #expect(posts(host) == ["1"])
      let texts = try await waiting(host).map { relayed in
        if case .mailroomPost(let text, _, _) = relayed.command { text } else { "?" }
      }
      #expect(texts == ["2", "3"])
      let held = RelayOutbox.waiting(in: try Data(contentsOf: heldMessages(host)))
      #expect(held.commands.isEmpty)
      #expect(await loop.errors.isEmpty)
    }
  }
}
