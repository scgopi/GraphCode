import Darwin
import Foundation
import MailroomKit
import Testing

@testable import GraphcodeKit

/// A client that sends a `replyID` hears exactly once what became of that very command.
@Suite
struct OwnReplyTests {
  private final class Rig {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("gc-own-reply-\(UUID().uuidString)", isDirectory: true)
    let registry: ProjectRegistry
    let goal = NodeDraft(
      title: "Goal", loopType: .goalBased, goal: GoalSpec(summary: "it is done"))
    let other = NodeDraft(title: "Other", loopType: .turnBased, checkDescription: "look")
    let composite = NodeDraft(title: "Whole", loopType: .composite)
    var project: String { root.appendingPathComponent("project").path }

    init() throws {
      try FileManager.default.createDirectory(
        at: root.appendingPathComponent("project"), withIntermediateDirectories: true)
      registry = ProjectRegistry(
        persistenceDirectory: root, ensureSession: { _, _ in }, readPresence: nil)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func client() async -> Window {
      let window = Window()
      await registry.addConnection(id: window.id, connection: window)
      await registry.handle(.openProject(path: project), connectionID: window.id)
      return window
    }

    func fill() async {
      let window = await client()
      for draft in [goal, other, composite] { await run(.createNode(draft), window) }
      await registry.removeConnection(window.id)
    }

    @discardableResult
    func run(_ command: GraphCommand, _ window: Window, in path: String? = nil) async
      -> [OwnReply]
    {
      let id = UUID()
      await registry.handle(
        .graphCommand(projectPath: path ?? project, command: command), connectionID: window.id,
        replyID: id)
      return await window.replies(to: id)
    }
  }

  private static let missing = UUID()

  /// Without a `default`: a new command has to be added here, and to `commands`.
  // swiftlint:disable:next cyclomatic_complexity
  private func number(_ command: GraphCommand) -> Int {
    switch command {
    case .createNode: 0
    case .createEdge: 1
    case .updateEdge: 2
    case .retargetEdge: 3
    case .nodeCheckApproved: 4
    case .nodeCheckRejected: 5
    case .renameNode: 6
    case .releaseTitleLaunchHold: 7
    case .updateNode: 8
    case .promoteNode: 9
    case .detachTemplate: 10
    case .memoNode: 11
    case .completeNode: 12
    case .refineNode: 13
    case .rollbackRefinement: 14
    case .messageNode: 15
    case .broadcastMessage: 16
    case .mailroomPost: 17
    case .mailroomInbox: 18
    case .mailroomWatch: 19
    case .deleteNode: 20
    case .deleteEdge: 21
    case .stopNode: 22
    case .restartNode: 23
    case .resumeSession: 24
    case .restartSessions: 25
    case .subGraphCommand: 26
    case .pilotComposite: 27
    case .armComposite: 28
    case .refreshUsage: 29
    case .importNodes: 30
    }
  }

  private func commands(_ rig: Rig, on node: UUID) -> [GraphCommand] {
    let whole = rig.composite.id
    return [
      .createNode(NodeDraft(title: "New", loopType: .turnBased, checkDescription: "look")),
      .createNode(NodeDraft(title: "", loopType: .goalBased)),
      .createEdge(from: node, to: rig.other.id, spec: EdgeSpec()),
      .updateEdge(
        id: UUID(), from: node, to: rig.other.id, expectedSpec: EdgeSpec(), spec: EdgeSpec()),
      .retargetEdge(id: UUID(), expectedFrom: node, newFrom: rig.other.id),
      .renameNode(node, title: "Renamed"), .releaseTitleLaunchHold(node),
      .updateNode(node, update: NodeUpdate(goalSummary: "changed")),
      .promoteNode(node, promotion: .turn(pausesBeforeWritesOnly: false), promotedBy: nil),
      .detachTemplate(node), .memoNode(node, text: "a note", from: nil),
      .memoNode(node, text: " ", from: nil), .refineNode(node, text: "method", from: nil),
      .rollbackRefinement(node, from: nil),
      .messageNode(node, text: "hello", from: nil, followUp: false),
      .messageNode(node, text: "hello", from: nil, followUp: true),
      .broadcastMessage(text: "all", from: nil), .broadcastMessage(text: " ", from: nil),
      .mailroomPost(text: "news", topic: nil, from: nil),
      .mailroomPost(text: " ", topic: nil, from: nil), .mailroomInbox(from: node),
      .mailroomWatch(on: true, topic: nil, from: node), .stopNode(node), .restartNode(node),
      .resumeSession(node), .restartSessions, .pilotComposite(whole), .armComposite(whole),
      .subGraphCommand(nodeID: whole, command: .memoNode(node, text: "inside", from: nil)),
      .subGraphCommand(
        nodeID: whole, command: .messageNode(node, text: "inside", from: nil, followUp: nil)),
      .subGraphCommand(nodeID: node, command: .refreshUsage), .refreshUsage,
      .importNodes(
        GraphImportRequest(
          snapshot: LoopGraph(project: ProjectRef(path: "/tmp/arriving", name: "arriving")))),
      .nodeCheckApproved(node), .nodeCheckRejected(node),
      .completeNode(node, result: "done", from: node), .deleteEdge(UUID()), .deleteNode(node),
    ]
  }

  @Test
  func everyGraphCommandIsAnsweredOnce() async throws {
    let rig = try Rig()
    await rig.fill()
    let all = commands(rig, on: rig.goal.id) + commands(rig, on: Self.missing)
    #expect(Set(all.map(number)) == Set(0...30))
    let window = await rig.client()
    let bystander = await rig.client()
    for command in all {
      let heard = await window.errors.count
      let replies = await rig.run(command, window)
      #expect(replies.count == 1, "\(command.kindName): \(replies)")
      // What it is refused for is also what a client without an id is told.
      if let reason = replies.first?.reason {
        #expect(await window.errors.dropFirst(heard).contains(reason), "\(command.kindName)")
      }
    }
    #expect(await bystander.allReplies.isEmpty)
  }

  @Test
  func whatNoStoreCarriesOutIsAnsweredOnceToo() async throws {
    let rig = try Rig()
    await rig.fill()
    let window = await rig.client()
    let command = GraphCommand.mailroomPost(text: "news", topic: nil, from: nil)
    let unopened = rig.root.appendingPathComponent("unopened").path
    try FileManager.default.createDirectory(atPath: unopened, withIntermediateDirectories: true)
    let elsewhere = await rig.run(command, window, in: unopened)
    #expect(elsewhere.count == 1 && elsewhere.first?.reason?.contains("isn't open") == true)

    try await rig.registry.freeze(rig.project, because: "It moves.", within: .seconds(10))
    #expect(await rig.run(command, window) == [.accepted(waitsForHost: "the Mac")])
    let edit = await rig.run(.renameNode(rig.goal.id, title: "x"), window)
    #expect(edit.count == 1 && edit.first?.reason?.hasPrefix("It moves.") == true)

    for command in [DaemonCommand.listRecentProjects, .closeProject(path: rig.project)] {
      let id = UUID()
      await rig.registry.handle(command, connectionID: window.id, replyID: id)
      #expect(await window.replies(to: id).count == 1, "\(command.kindName)")
    }
  }

  @Test
  func anOpenSaysFirstThatThisDaemonReplies() async throws {
    let rig = try Rig()
    let window = Window()
    await rig.registry.addConnection(id: window.id, connection: window)
    let id = UUID()
    await rig.registry.handle(
      .openProject(path: rig.project), connectionID: window.id, replyID: id)
    let events = await window.events
    #expect(events.first == .reply(id: id, .received))
    #expect(events.last == .reply(id: id, .accepted(waitsForHost: nil)))
    #expect(events.count == 3 && events[1].kindName == "graphChanged")
  }

  /// The change is under way first, and its graph comes before the refusal.
  @Test
  func aChangeBesideARefusedSendIsNotTakenForIt() async throws {
    let rig = try Rig()
    await rig.fill()
    let (valid, refused) = (await rig.client(), await rig.client())
    let send = GraphCommand.messageNode(Self.missing, text: "x", from: nil, followUp: nil)
    let post = GraphCommand.mailroomPost(text: "once", topic: nil, from: nil)
    #expect(await rig.run(post, valid) == [.accepted(waitsForHost: nil)])
    let answer = await rig.run(send, refused)
    let events = await refused.events.prefix(4).map(\.kindName)
    #expect(events == ["graphChanged", "graphChanged", "errorOccurred", "reply"])
    #expect(answer == [.refused("message not delivered: no loop \(Self.missing) in this graph")])
    let read = await rig.registry.apply(
      .mailbox(projectPath: rig.project, query: MailboxQuery(selection: .board)),
      connectionID: valid.id)
    guard case .mailbox(_, let mailbox)? = read?.response else {
      Issue.record("no mail")
      return
    }
    #expect(mailbox.posts.map(\.body) == ["once"])
  }

  /// `OwnReply` as 0.1.92-beta2 has it.
  private enum Before: Codable, Equatable {
    case received
    case accepted(waitsForHost: String?)
    case refused(String)
  }

  @Test
  func clientsAndDaemonsOfBeforeUnderstandTheReply() throws {
    let pairs: [(OwnReply, Before)] = [
      (.received, .received), (.accepted(waitsForHost: "box"), .accepted(waitsForHost: "box")),
      (.accepted(waitsForHost: nil), .accepted(waitsForHost: nil)),
      (.refused("no"), .refused("no")),
    ]
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    for (now, before) in pairs {
      #expect(try encoder.encode(now) == encoder.encode(before))
      #expect(try JSONDecoder().decode(OwnReply.self, from: encoder.encode(before)) == now)
    }
    for (now, before) in [
      (.accepted(waitsForHost: nil, note: "who"), .accepted(waitsForHost: nil)),
      (.refused("silent", isUnknown: true), .refused("silent")),
    ] as [(OwnReply, Before)] {
      #expect(try JSONDecoder().decode(Before.self, from: encoder.encode(now)) == before)
    }
  }

  @Test
  func theIDStandsBesideTheCommand() throws {
    let command = DaemonCommand.openProject(path: "/tmp/a")
    let plain = try JSONEncoder().encode(command)
    #expect(try JSONEncoder().encode(CommandFrame(command, replyID: nil)) == plain)
    #expect(CommandFrame.replyID(in: plain) == nil)

    let id = UUID()
    for command in [
      command,
      .graphCommand(projectPath: "/tmp/a", command: .memoNode(id, text: "\"replyID\"", from: nil)),
    ] {
      let asked = try JSONEncoder().encode(CommandFrame(command, replyID: id))
      #expect(CommandFrame.replyID(in: asked) == id)
      #expect(try JSONDecoder().decode(DaemonCommand.self, from: asked) == command)
      #expect(CommandFrame.replyID(in: try JSONEncoder().encode(command)) == nil)
    }
  }
}

extension OwnReply {
  var reason: String? { if case .refused(let reason, _) = self { reason } else { nil } }
  var isUnknown: Bool { if case .refused(_, true) = self { true } else { false } }
}

extension Window {
  var allReplies: [OwnReply] {
    events.compactMap { if case .reply(_, let reply) = $0 { reply } else { nil } }
  }

  func replies(to id: UUID) -> [OwnReply] {
    events.compactMap { if case .reply(id, let reply) = $0 { reply } else { nil } }
  }
}
