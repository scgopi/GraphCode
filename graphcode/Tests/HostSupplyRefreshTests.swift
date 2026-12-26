import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit

/// What changes while a host is still answering for what was sent before.
@Suite
struct HostSupplyRefreshTests: HostLinkTesting {
  /// Keeps what it is told to hold unanswered until `answer`.
  private actor SlowHost {
    private(set) var got: [DaemonCommand] = []
    private let holds: @Sendable (DaemonCommand) -> Bool
    private var held: [CheckedContinuation<Void, any Error>] = []
    init(holding holds: @escaping @Sendable (DaemonCommand) -> Bool) { self.holds = holds }
    var isAsked: Bool { !held.isEmpty }
    func take(_ command: DaemonCommand) async throws {
      got.append(command)
      guard holds(command) else { return }
      try await withCheckedThrowingContinuation { held.append($0) }
    }
    func answer(_ result: Result<Void, any Error> = .success(())) {
      for one in held { one.resume(with: result) }
      held = []
    }
  }

  /// The project's loops, and how often somebody looked at them.
  private final class Loops: @unchecked Sendable {
    private let lock = NSLock()
    private var graph: LoopGraph
    private var count = 0
    init(_ graph: LoopGraph) { self.graph = graph }
    var reads: Int { lock.withLock { count } }
    func addOneThatFollows() {
      var node = LoopNode(title: "Nightly", loopType: .timeBased)
      node.templateFollow = TemplateFollow(id: UUID(), name: "Nightly")
      lock.withLock { graph.nodes.append(node) }
    }
    func read() -> [LoopGraph] {
      lock.withLock {
        count += 1
        return [graph]
      }
    }
  }

  private static let everything: Set<String> = ["relay.v1", "settings.v1", "templates.v1"]
  private let graph = LoopGraph(project: ProjectRef(path: "ssh://box.example/srv/app", name: "app"))

  private func supplier(_ settings: LockIsolated<HostSettings> = .init(HostSettings()))
    -> HostSupplier
  {
    HostSupplier(
      host: "box.example",
      source: .init(settings: { settings.value }, templates: { Self.templates($0) }))
  }

  private static func templates(_ graph: LoopGraph) -> FollowedTemplates {
    FollowedTemplates(
      projectPath: graph.project.path,
      files: graph.nodes.compactMap(\.templateFollow).map {
        FollowedTemplate(id: $0.id, fileName: "\($0.name).md", text: "Look", sha256: "x")
      })
  }

  private static func isEmptySet(_ command: DaemonCommand) -> Bool {
    if case .followedTemplates(let sent) = command { return sent.files.isEmpty }
    return false
  }

  private func refresh(_ supplier: HostSupplier, _ loops: Loops) async {
    await supplier.refresh { loops.read() }
  }

  @Test
  func aLoopThatAppearsMeanwhileHasItsTemplateSentAfterwards() async throws {
    let host = SlowHost(holding: Self.isEmptySet)
    let loops = Loops(graph)
    let supplier = supplier()
    await supplier.connected(capabilities: Self.everything) { try await host.take($0) }
    let first = Task { await refresh(supplier, loops) }
    try #require(await settles { await host.isAsked })

    loops.addOneThatFollows()
    for _ in 0..<5 { await refresh(supplier, loops) }
    await host.answer()
    await first.value

    #expect(await host.got.last == .followedTemplates(Self.templates(loops.read()[0])))
    // The first, one for all five, and the one just now.
    #expect(loops.reads == 3)
  }

  @Test
  func anOlderSetNeverOvertakesANewerOne() async throws {
    var changed = HostSettings()
    changed.claudePermissionMode = "manual"
    let strict = changed
    let host = SlowHost { $0 == .hostSettings(strict) }
    let settings = LockIsolated(HostSettings())
    let loops = Loops(graph)
    let supplier = supplier(settings)
    await supplier.connected(capabilities: Self.everything) { try await host.take($0) }
    settings.setValue(strict)
    let first = Task { await refresh(supplier, loops) }
    try #require(await settles { await host.isAsked })

    loops.addOneThatFollows()
    await refresh(supplier, loops)
    await host.answer()
    await first.value

    #expect(await host.got.last == .followedTemplates(Self.templates(loops.read()[0])))
  }

  @Test
  func aRefreshThatFailsOrLosesItsConnectionDoesNotHoldUpTheNext() async throws {
    let supplier = supplier()
    let loops = Loops(graph)
    for reconnects in [false, true] {
      let host = SlowHost(holding: Self.isEmptySet)
      let next = SlowHost { _ in false }
      await supplier.connected(capabilities: Self.everything) { try await host.take($0) }
      let first = Task { await refresh(supplier, Loops(graph)) }
      try #require(await settles { await host.isAsked })
      if reconnects {
        await supplier.connected(capabilities: Self.everything) { try await next.take($0) }
      }
      await host.answer(.failure(HostLink.LinkError.outcomeUnknown("lost")))
      await first.value

      loops.addOneThatFollows()
      await refresh(supplier, loops)
      let taker = reconnects ? next : host
      #expect(await taker.got.last == .followedTemplates(Self.templates(loops.read()[0])))
      #expect(await supplier.problems == HostSupplyProblems.Host())
    }
  }
}
