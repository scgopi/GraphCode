import Foundation
import Testing

@testable import GraphcodeKit

struct MainLoopStartTests {
  private final class Starts: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [UUID] = []
    func add(_ id: UUID) { lock.withLock { ids.append(id) } }
    var all: [UUID] { lock.withLock { ids } }
  }

  private func typed(_ options: String...) throws -> NodeDraft {
    let command = try GraphcodeCommand.parse(
      ["node", "create", "/p", "--title", "A"] + options)
    guard case .createNode(_, let draft, _, _) = command else {
      throw GraphcodeCommand.ParseError.invalidDraft
    }
    return try JSONDecoder().decode(NodeDraft.self, from: JSONEncoder().encode(draft))
  }

  private func starts(of draft: NodeDraft) async -> (starts: Starts, store: GraphStore) {
    let starts = Starts()
    let store = GraphStore(onEnsureSession: { node, _ in starts.add(node.id) })
    await store.handle(.createNode(draft))
    return (starts, store)
  }

  @Test(arguments: [CLISessionBackendKind.claudeCode, .copilotCLI, .codex, .openCode, .pi])
  func aTaskFromTheCommandLineStartsOnce(_ backend: CLISessionBackendKind) async throws {
    let draft = try typed("--type", "main", "--prompt", "Go", "--backend", backend.rawValue)
    let (starts, store) = await starts(of: draft)
    #expect(starts.all == [draft.id])
    let node = await store.graph.nodes[id: draft.id]
    #expect(node?.runsUnattended == false)
    // As a daemon does that starts again.
    await store.ensureUnattendedSessions()
    #expect(starts.all == [draft.id])
  }

  @Test
  func aChildOfALoopStartsToo() async throws {
    var draft = try typed("--type", "main", "--prompt", "Go")
    let parent = NodeDraft(title: "P", loopType: .sketch)
    draft.createdBy = parent.id
    let (starts, store) = await starts(of: parent)
    await store.handle(.createNode(draft))
    #expect(starts.all == [draft.id])
  }

  @Test
  func withoutATaskOrFromTheAppNothingStarts() async throws {
    let blank = try typed("--type", "main", "--prompt", " ")
    let turn = try typed("--type", "turn", "--prompt", "Go")
    let app = NodeDraft(title: "A", loopType: .sketch, firstInstruction: "Go")
    for draft in [try typed("--type", "main"), blank, turn, app] {
      #expect(await starts(of: draft).starts.all.isEmpty)
    }
  }
}
