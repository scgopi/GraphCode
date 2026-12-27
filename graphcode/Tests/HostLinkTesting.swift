import Foundation
import Testing

@testable import GraphcodeKit

protocol HostLinkTesting {}

extension HostLinkTesting {
  private static var quickTunnel: HostTunnel.Timing {
    HostTunnel.Timing(
      firstWait: .milliseconds(200), longestWait: .seconds(1), listCheck: .milliseconds(200),
      answerLimit: .seconds(2))
  }

  private static var quick: HostLink.Timing {
    HostLink.Timing(
      firstWait: .milliseconds(200), longestWait: .seconds(1), hello: .seconds(5),
      open: .seconds(5), ping: .seconds(1), silence: .seconds(3))
  }

  /// In the order of the real limits: a project that hangs is given up before the host counts
  /// as silent.
  static var patient: HostLink.Timing {
    var timing = quick
    (timing.open, timing.silence, timing.hello) = (.seconds(3), .seconds(9), .seconds(2))
    timing.retryRefused = .seconds(1)
    return timing
  }

  func withLink(
    timing: HostLink.Timing? = nil,
    _ body: (LoopbackSSH, HostLink, SeenUpdates) async throws -> Void
  ) async throws {
    let rig = try LoopbackSSH()
    defer { rig.stop() }
    let link = link(rig, timing: timing)
    let seen = SeenUpdates()
    let watching = Task { for await update in link.updates { await seen.saw(update) } }
    defer { watching.cancel() }
    do {
      try await body(rig, link, seen)
    } catch {
      await link.stop()
      throw error
    }
    await link.stop()
    #expect(rig.clients().isEmpty)
  }

  /// `mac` is the rig that stands for the Mac, when `rig` is one of several hosts.
  func link(
    _ rig: LoopbackSSH, from mac: LoopbackSSH? = nil, supplier: HostSupplier? = nil,
    open: Duration? = nil, timing: HostLink.Timing? = nil
  ) -> HostLink {
    let list = (mac ?? rig).list
    var timing = timing ?? Self.quick
    if let open { (timing.open, timing.silence) = (open, open) }
    return HostLink(
      tunnel: HostTunnel(
        dial: rig.dial(hubID: UUID(), daemonSocket: mac?.macSocket), list: list,
        timing: Self.quickTunnel),
      list: list, timing: timing, supplier: supplier)
  }

  func start(_ link: HostLink) async {
    await link.start()
  }

  func create(_ id: UUID, in project: String) -> DaemonCommand {
    .graphCommand(projectPath: project, command: draft(id))
  }

  func draft(_ id: UUID) -> GraphCommand {
    .createNode(
      NodeDraft(id: id, title: "Waits", loopType: .turnBased, firstInstruction: "Look"))
  }

  func isOffline(_ link: HostLink, _ words: String) async -> Bool {
    if case .offline(_, let reason) = await link.state {
      return words.isEmpty || reason.contains(words)
    }
    return false
  }

  func isRefused(_ link: HostLink, _ words: String) async -> Bool {
    if case .refused(let reason) = await link.state { return reason.contains(words) }
    return false
  }

  /// Longer than any link takes, on a busy Mac too.
  func settles(_ condition: () async -> Bool) async -> Bool {
    for _ in 0..<600 {
      if await condition() { return true }
      try? await Task.sleep(for: .milliseconds(100))
    }
    return false
  }
}

actor SeenUpdates {
  private(set) var offline = 0
  private(set) var connected = 0
  private(set) var hasUpdates = false
  private(set) var paths: Set<String> = []
  private(set) var refusedProjects: [String] = []
  private(set) var joinedProjects: [String] = []
  private var graphs: [String: LoopGraph] = [:]
  private var live: [String: Set<UUID>] = [:]

  func graph(_ path: String) -> LoopGraph? { graphs[path] }

  func nodes(_ path: String) -> Set<UUID> { live[path] ?? [] }

  func saw(_ update: HostLink.Update) {
    hasUpdates = true
    switch update {
    case .state(.offline): offline += 1
    case .state(.connected): connected += 1
    case .state: break
    case .projectRefused(let name, _): refusedProjects.append(name)
    case .event(.graphChanged(let graph)):
      paths.insert(graph.project.path)
      graphs[graph.project.path] = graph
      live[graph.project.path] = Set(graph.nodes.map(\.id))
    case .event(.nodesChanged(let path, _, let nodes)):
      paths.insert(path)
      live[path, default: []].formUnion(nodes.map(\.id))
    case .projectJoined(let name): joinedProjects.append(name)
    case .event, .reached, .version: break
    }
  }
}
