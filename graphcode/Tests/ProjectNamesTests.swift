import Foundation
import MailroomKit
import Testing

@testable import GraphcodeKit

@Suite
struct ProjectNamesTests {
  private static let mac = "ssh://dev@build-box:22/srv/link"
  private static let host = "/data/real"
  private static let otherMac = "ssh://dev@build-box:22/srv/second"
  private static let otherHost = "/srv/second"
  private let names = ProjectNames([
    .init(macName: mac, hostName: host), .init(macName: otherMac, hostName: otherHost),
  ])
  private let node = UUID()

  @Test
  func everyCommandThatNamesAProjectCrossesUnderTheOtherSidesName() throws {
    let token = UUID()
    let graph = UUID()
    let request = GraphImportRequest(
      snapshot: LoopGraph(project: ProjectRef(path: Self.mac, name: "x")), memoryByNodeID: [:])
    let build: [(String) -> DaemonCommand] = [
      { .openProject(path: $0) }, { .closeProject(path: $0) }, { .forgetProject(path: $0) },
      { .deleteProjectGraph(path: $0) }, { .readProjectGraph(path: $0) },
      { .projectSnapshot(path: $0, token: token) },
      { .validateProjectTransfer(path: $0, expectedGraphID: graph, snapshotToken: token) },
      { .mailbox(projectPath: $0, query: MailboxQuery(selection: .board)) },
      { .graphCommand(projectPath: $0, command: .refreshUsage) },
    ]
    for command in build {
      #expect(try names.translate(command(Self.mac), to: .host) == command(Self.host))
      #expect(try names.translate(command(Self.host), to: .mac) == command(Self.mac))
    }
    let checked = try names.translate(
      .importProjectChecked(
        path: Self.mac, expectedGraphID: graph, snapshotToken: token, request: request), to: .host)
    guard case .importProjectChecked(let path, _, _, let translated) = checked else {
      Issue.record("wrong command")
      return
    }
    #expect(path == Self.host)
    #expect(translated.snapshot.project.path == Self.host)
  }

  @Test
  func aRelayedCommandKeepsItsIdentityWhenItsProjectIsRenamed() throws {
    let relayed = RelayedCommand(
      origin: "mac", hops: 1, projectPath: Self.mac,
      command: .messageNode(node, text: "see \(Self.mac)", from: nil, followUp: true))
    #expect(
      try names.translate(.relayedCommand(relayed), to: .host)
        == .relayedCommand(
          RelayedCommand(
            id: relayed.id, origin: "mac", hops: 1, projectPath: Self.host,
            command: relayed.command)))
  }

  @Test
  func aNameIsTheSameProjectHoweverItIsSpelled() throws {
    #expect(names.hostName(forMacName: Self.mac + "/") == Self.host)
    #expect(names.macName(forHostName: "/data//real/") == Self.mac)
  }

  @Test
  func theHostAcceptsBothNames() {
    #expect(names.hostName(forEither: Self.mac) == Self.host)
    #expect(names.hostName(forEither: Self.host) == Self.host)
    #expect(names.hostName(forEither: "/elsewhere") == nil)
  }

  @Test
  func messageTextIsNeverRewritten() throws {
    let text = "look in \(Self.mac) and \(Self.host)"
    for command in [
      GraphCommand.messageNode(node, text: text, from: nil, followUp: true),
      .mailroomPost(text: text, topic: Self.mac, from: node),
      .renameNode(node, title: Self.mac),
      .memoNode(node, text: text, from: nil),
      .createNode(NodeDraft(title: Self.mac, loopType: .timeBased, triggerPrompt: text)),
    ] {
      #expect(
        try names.translate(.graphCommand(projectPath: Self.mac, command: command), to: .host)
          == .graphCommand(projectPath: Self.host, command: command))
    }
    #expect(try names.translate(.errorOccurred(text), to: .mac) == .errorOccurred(text))
  }

  @Test
  func namesInsideACommandAreTranslatedAtAnyDepth() throws {
    let far = EdgeSpec(kind: .spawn, spawnTargetProjectPath: Self.otherMac)
    let near = EdgeSpec(kind: .spawn, spawnTargetProjectPath: Self.otherHost)
    let start = UUID()
    let end = UUID()
    #expect(
      try names.translate(
        .graphCommand(
          projectPath: Self.mac,
          command: .subGraphCommand(
            nodeID: node, command: .createEdge(from: start, to: end, spec: far))),
        to: .host)
        == .graphCommand(
          projectPath: Self.host,
          command: .subGraphCommand(
            nodeID: node, command: .createEdge(from: start, to: end, spec: near)))
    )
    #expect(
      try names.translate(
        .graphCommand(
          projectPath: Self.mac,
          command: .updateEdge(id: node, from: start, to: end, expectedSpec: far, spec: far)),
        to: .host)
        == .graphCommand(
          projectPath: Self.host,
          command: .updateEdge(id: node, from: start, to: end, expectedSpec: near, spec: near)))
    let draft = NodeDraft(
      title: "Work", loopType: .timeBased, triggerPrompt: "go",
      worktree: WorktreeRef(
        id: "b", repositoryPath: Self.mac, worktreePath: "/data/real-b", branch: "b"))
    let moved = try names.translate(
      .graphCommand(projectPath: Self.mac, command: .createNode(draft)), to: .host)
    guard case .graphCommand(_, .createNode(let translated)) = moved else {
      Issue.record("wrong command")
      return
    }
    #expect(translated.worktree?.repositoryPath == Self.host)
    #expect(translated.worktree?.worktreePath == "/data/real-b")
  }

  @Test
  func aGraphArrivesUnderTheMacsNameWithEveryNameInItTranslated() throws {
    let graph = try nested(project: Self.host, spawn: Self.otherHost)
    let event = try names.translate(.graphChanged(graph), to: .mac)
    guard case .graphChanged(let shown) = event else {
      Issue.record("wrong event")
      return
    }
    #expect(shown.project.path == Self.mac)
    #expect(shown.project.name == "link @ build-box")
    #expect(shown.id == graph.id)
    #expect(shown.edges.first?.spawnTargetProjectPath == Self.otherMac)
    let composite = try #require(shown.nodes.first { $0.subGraph != nil })
    #expect(composite.worktreeBinding?.repositoryPath == Self.mac)
    #expect(composite.subGraph?.edges.first?.spawnTargetProjectPath == Self.otherMac)
    #expect(composite.subGraph?.project.path == "")

    guard case .graphChanged(let back) = try names.translate(event, to: .host) else {
      Issue.record("wrong event")
      return
    }
    #expect(back.nodes == graph.nodes)
    #expect(back.edges == graph.edges)
    #expect(back.project.path == Self.host)
  }

  @Test
  func aGraphKeepsTheDateItWasLastOpened() throws {
    let opened = Date(timeIntervalSince1970: 1_000_000)
    let graph = LoopGraph(
      scope: .project(ProjectRef(path: Self.host, name: "real", lastOpenedAt: opened)))
    let shown = try names.translate(.graphChanged(graph), to: .mac)
    for event in [shown, try names.translate(shown, to: .host)] {
      guard case .graphChanged(let translated) = event else {
        Issue.record("wrong event")
        return
      }
      #expect(translated.project.lastOpenedAt == opened)
    }
  }

  @Test
  func deltasAndMailboxRepliesArriveUnderTheMacsName() throws {
    let nodes = try nested(project: Self.host, spawn: Self.otherHost).nodes
    guard
      case .nodesChanged(let path, let revision, let shown) = try names.translate(
        .nodesChanged(projectPath: Self.host, revision: 7, nodes: Array(nodes)), to: .mac)
    else {
      Issue.record("wrong event")
      return
    }
    #expect(path == Self.mac)
    #expect(revision == 7)
    #expect(shown.compactMap(\.worktreeBinding?.repositoryPath) == [Self.mac])

    let mailbox = Mailbox(posts: [], bodiesTrimmed: false, digest: MailroomDigest(of: []))
    #expect(
      try names.translate(.mailbox(projectPath: Self.host, mailbox: mailbox), to: .mac)
        == .mailbox(projectPath: Self.mac, mailbox: mailbox))
  }

  @Test
  func aHostCannotSpeakForAProjectItWasNotGiven() {
    for path in ["/Users/someone/repo", LoopGraphScope.globalPath, "ssh://dev@other/srv/x"] {
      #expect(throws: ProjectNames.TranslationError.notDelegated(path)) {
        try names.translate(
          .graphChanged(LoopGraph(project: ProjectRef(path: path, name: "x"))), to: .mac)
      }
      #expect(throws: ProjectNames.TranslationError.notDelegated(path)) {
        try names.translate(.nodesChanged(projectPath: path, revision: 1, nodes: []), to: .mac)
      }
    }
  }

  @Test
  func aProjectTheHostDoesNotOwnIsNeverSentToIt() {
    #expect(throws: ProjectNames.TranslationError.notDelegated(LoopGraphScope.globalPath)) {
      try names.translate(
        .graphCommand(projectPath: LoopGraphScope.globalPath, command: .refreshUsage), to: .host)
    }
    #expect(throws: ProjectNames.TranslationError.notDelegated("/Users/someone/repo")) {
      try names.translate(.openProject(path: "/Users/someone/repo"), to: .host)
    }
  }

  /// `/srv/second` is a folder on the Mac here and a delegated project over there.
  @Test
  func aMacFolderSpelledLikeAHostProjectIsRefusedInsteadOfMisdelivered() {
    #expect(throws: ProjectNames.TranslationError.ambiguous(Self.otherHost)) {
      try names.translate(.openProject(path: Self.otherHost), to: .host)
    }
    #expect(throws: ProjectNames.TranslationError.ambiguous(Self.otherHost)) {
      try names.translate(
        .graphCommand(
          projectPath: Self.mac,
          command: .createEdge(
            from: node, to: node,
            spec: EdgeSpec(kind: .spawn, spawnTargetProjectPath: Self.otherHost))), to: .host)
    }
  }

  @Test
  func whatTheHostForwardsForOthersKeepsItsName() throws {
    for path in [LoopGraphScope.globalPath, "ssh://dev@other/srv/x", "codespace://box/srv/x"] {
      #expect(try names.translate(message(path), to: .mac) == message(path))
    }
    #expect(
      try names.translate(message("/Users/someone/repo"), to: .mac, isHostOnly: { _ in false })
        == message("/Users/someone/repo"))
  }

  /// `/srv/x` is a folder on the host. Passed on, it would mean the Mac's own `/srv/x`.
  @Test
  func aFolderOnlyTheHostHasNeverReachesTheMac() throws {
    let path = "/srv/x"
    let refused = ProjectNames.TranslationError.hostOnly(path)
    let onHost: (String) -> Bool = { $0 == path }
    let spawn = EdgeSpec(kind: .spawn, spawnTargetProjectPath: path)
    let commands: [DaemonCommand] = [
      .deleteProjectGraph(path: path), .forgetProject(path: path), .closeProject(path: path),
      .openProject(path: path), message(path),
      .relayedCommand(
        RelayedCommand(origin: "build-box", projectPath: path, command: .refreshUsage)),
      .graphCommand(
        projectPath: LoopGraphScope.globalPath,
        command: .createEdge(from: node, to: node, spec: spawn)),
      .graphCommand(
        projectPath: LoopGraphScope.globalPath,
        command: .createNode(
          NodeDraft(
            title: "T", loopType: .goalBased,
            worktree: WorktreeRef(
              id: "w", repositoryPath: path, worktreePath: path, branch: "b")))),
    ]
    for command in commands {
      #expect(throws: refused) {
        try names.translate(command, to: .mac, isHostOnly: onHost)
      }
      // Nobody asked the host, so no folder is taken to be the Mac's.
      #expect(throws: refused) { try names.translate(command, to: .mac) }
    }
    let spelled = "/srv/other/../x/"
    #expect(throws: ProjectNames.TranslationError.hostOnly(spelled)) {
      try names.translate(.deleteProjectGraph(path: spelled), to: .mac, isHostOnly: onHost)
    }
    // A graph the host shows may still mention its own folders.
    var graph = LoopGraph(project: ProjectRef(path: Self.host, name: "real"))
    graph.edges = [LoopEdge(from: node, to: node, kind: .spawn, spawnTargetProjectPath: path)]
    guard case .graphChanged(let shown) = try names.translate(.graphChanged(graph), to: .mac)
    else { return #expect(Bool(false)) }
    #expect(shown.edges[0].spawnTargetProjectPath == path)
  }

  private func message(_ path: String) -> DaemonCommand {
    .graphCommand(
      projectPath: path, command: .messageNode(node, text: "hi", from: nil, followUp: nil))
  }

  @Test
  func recentsListOnlyWhatTheOtherSideMayName() throws {
    let at = Date(timeIntervalSince1970: 1)
    let fromHost = DaemonEvent.recentProjectsListed([
      ProjectRef(path: Self.host, name: "real", lastOpenedAt: at),
      ProjectRef(path: "/private/other", name: "other", lastOpenedAt: at),
    ])
    #expect(
      try names.translate(fromHost, to: .mac)
        == .recentProjectsListed([
          ProjectRef(path: Self.mac, name: "link @ build-box", lastOpenedAt: at)
        ]))

    let local = ProjectRef(path: "/Users/someone/repo", name: "repo", lastOpenedAt: at)
    let clash = ProjectRef(path: Self.otherHost, name: "second", lastOpenedAt: at)
    let delegated = ProjectRef(path: Self.mac, name: "link @ build-box", lastOpenedAt: at)
    #expect(
      try names.translate(.recentProjectsListed([local, clash, delegated]), to: .host)
        == .recentProjectsListed([
          local, ProjectRef(path: Self.host, name: "real", lastOpenedAt: at),
        ]))
  }

  private func nested(project: String, spawn: String) throws -> LoopGraph {
    let inner = LoopNode(title: "Inner", loopType: .goalBased)
    let sub = LoopGraph(
      project: ProjectRef(path: "", name: "Untitled"), nodes: [inner],
      edges: [LoopEdge(from: inner.id, to: UUID(), kind: .spawn, spawnTargetProjectPath: spawn)])
    var composite = LoopNode(title: "Composite", loopType: .goalBased)
    composite.subGraph = sub
    composite.worktreeBinding = WorktreeRef(
      id: "w", repositoryPath: project, worktreePath: "/data/w", branch: "w")
    let plain = LoopNode(title: "Plain", loopType: .goalBased)
    return LoopGraph(
      project: ProjectRef(path: project, name: "real"), nodes: [composite, plain],
      edges: [LoopEdge(from: plain.id, to: UUID(), kind: .spawn, spawnTargetProjectPath: spawn)])
  }
}
