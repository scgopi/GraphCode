import ComposableArchitecture
import Foundation
import GraphcodeKit
import MailroomKit
import Testing

/// #273: which mirrored posts a reader is shown. `kind` is a budget — mirrored traffic
/// prunes on its own quota so a talkative graph cannot evict a notice — and it was doing
/// double duty as "is there anything in here to read". A `node send` carries every word
/// its sender typed; an edge that fired with no payload carries none.
@Suite
struct MailroomReceiptTests {
  private func makeStore() async -> GraphStore {
    let store = GraphStore(
      onEnsureSession: { _, _ in },
      onDeliverMessage: { _, _, _ in true },
      onMailroomEnabled: { true })
    await store.handle(
      .createNode(NodeDraft(title: "Author", loopType: .turnBased, firstInstruction: "Work")))
    await store.handle(
      .createNode(NodeDraft(title: "Reader", loopType: .turnBased, firstInstruction: "Work")))
    return store
  }

  private func nodeIDs(_ store: GraphStore) async -> [UUID] {
    await store.graph.nodes.map(\.id)
  }

  // MARK: - What the mirror writes

  @Test
  func aPayloadlessEdgeMirrorsAsAReceipt() async {
    let store = await makeStore()
    let ids = await nodeIDs(store)

    await store.handle(.createEdge(from: ids[0], to: ids[1], spec: EdgeSpec(kind: .message)))
    await store.handle(.nodeCheckApproved(ids[0]))

    let posts = await store.graph.mailroom.filter { $0.topic == "direct" }
    #expect(posts.map(\.body) == ["@Reader: Author finished."])
    #expect(posts.map(\.wasWritten) == [false])
  }

  @Test
  func aPayloadlessHandoffMirrorsAsAReceipt() async {
    let store = await makeStore()
    let ids = await nodeIDs(store)

    await store.handle(.createEdge(from: ids[0], to: ids[1], spec: EdgeSpec(kind: .handoff)))
    await store.handle(.nodeCheckApproved(ids[0]))

    let posts = await store.graph.mailroom.filter { $0.topic == "handoff" }
    #expect(posts.map(\.wasWritten) == [false])
  }

  @Test
  func aBroadcastMirrorsAsWritten() async {
    let store = await makeStore()
    let ids = await nodeIDs(store)

    await store.handle(.broadcastMessage(text: "main is frozen", from: ids[0]))

    let posts = await store.graph.mailroom
    #expect(posts.map(\.body) == ["@all: main is frozen"])
    #expect(posts.map(\.wasWritten) == [true])
  }

  @Test
  func aNoticeIsWrittenWithoutBeingToldSo() {
    let notice = MailroomPost(
      id: 1, at: Date(), authorID: nil, author: "a human", topic: nil, body: "hello")
    #expect(notice.wasWritten)
  }

  /// Every copy the room makes of a post has to carry the flag, or the copy falls back
  /// to what its kind implies and a loop's own words turn into a receipt.
  @Test
  func copiesOfAPostKeepTheFlag() {
    let letter = MailroomPost(
      id: 1, at: Date(), authorID: UUID(), author: "Author", topic: "direct",
      body: String(repeating: "a long correction ", count: 20), kind: .letter, wasWritten: true)
    #expect(letter.withAuthorDeleted().wasWritten)
    #expect(letter.headlined().wasWritten)
  }

  // MARK: - Budgets

  /// The eviction showing letters would otherwise introduce. A `.none`-transform edge on
  /// a cycle mirrors a fresh receipt every pass, and while receipts and letters shared
  /// one quota those passes would delete the conversation the board exists to show —
  /// invisible before, because both halves were hidden.
  ///
  /// Built from JSON without the flag, the way a board saved by an earlier build reads.
  @Test
  func receiptsCannotEvictTheWrittenConversation() throws {
    var posts = [try decodeLetter(id: 1, body: "@Reader: the truncation is a decoy")]
    for id in 2...(Mailroom.maxLetters * 2) {
      posts.append(try decodeLetter(id: id, body: "@Reader: Author finished."))
    }

    let pruned = Mailroom.pruned(posts)

    #expect(pruned.contains { $0.body.contains("the truncation is a decoy") })
    #expect(pruned == pruned.sorted { $0.id < $1.id })
  }

  @Test
  func receiptsPruneOnTheirOwnBudget() throws {
    let posts = try (1...(Mailroom.maxReceipts + 5)).map {
      try decodeLetter(id: $0, body: "@Reader: Author finished.")
    }
    #expect(Mailroom.pruned(posts).map(\.id) == Array(6...(Mailroom.maxReceipts + 5)))
  }

  /// One answer has to fit everything the room can hold, or a page can be pruned before
  /// the reader asks for it.
  @Test
  func anInboxPageHoldsAllThreeBudgets() {
    #expect(
      Mailroom.inboxPageSize
        >= Mailroom.maxNotices + Mailroom.maxLetters + Mailroom.maxReceipts)
  }

  // MARK: - Boards saved before the flag

  /// Ties the two modules together. `readsAsADeliveryReceipt` recognises an older post by
  /// words `GraphcodeKit` writes, so the shape the mirror actually produces is asserted
  /// against the reader, not against a copy of the string.
  @Test
  func whatTheMirrorGeneratesIsWhatTheReaderRecognises() async {
    let store = await makeStore()
    let ids = await nodeIDs(store)

    await store.handle(.createEdge(from: ids[0], to: ids[1], spec: EdgeSpec(kind: .message)))
    await store.handle(.createEdge(from: ids[0], to: ids[1], spec: EdgeSpec(kind: .handoff)))
    await store.handle(.nodeCheckApproved(ids[0]))

    let board = await store.graph.mailroom
    #expect(board.count == 2)
    #expect(board.allSatisfy { Mailroom.readsAsADeliveryReceipt($0.body) })
  }

  /// Defaulting an unflagged letter to "receipt" would leave every conversation already
  /// on a board as buried as #273 found it.
  @Test(arguments: ["letter", "record"])
  func lettersSavedBeforeTheFlagAreReadBackFromTheirBodies(kind: String) throws {
    func wasWritten(_ body: String) throws -> Bool {
      try decodeLetter(id: 9, body: body, kind: kind).wasWritten
    }
    #expect(try wasWritten("@Reader: truncation is not the mechanism"))
    #expect(try !wasWritten("@Reader: Author finished."))
    #expect(try !wasWritten("@Reader: Author finished and handed its work off to you."))
    // A payload follows the boilerplate, which is why the test is anchored to the end.
    #expect(
      try wasWritten("@Reader: Author finished and handed its work off to you. branch: fix/auth"))
  }

  @Test
  func anExplicitFlagIsNeverSecondGuessedByTheBody() throws {
    let post = try decodeLetter(id: 9, body: "@Reader: Author finished.", wasWritten: true)
    #expect(post.wasWritten)
    let decoded = try JSONDecoder().decode(
      MailroomPost.self, from: JSONEncoder().encode(post))
    #expect(decoded == post)
  }

  /// The JSON is assembled rather than round-tripped, because the current encoder always
  /// writes the flag.
  private func decodeLetter(
    id: Int, body: String, kind: String = "letter", wasWritten: Bool? = nil
  ) throws -> MailroomPost {
    var fields: [String: Any] = [
      "id": id, "at": 747_000_000, "author": "Author", "topic": "direct", "body": body,
      "kind": kind,
    ]
    if let wasWritten { fields["wasWritten"] = wasWritten }
    return try JSONDecoder().decode(
      MailroomPost.self, from: JSONSerialization.data(withJSONObject: fields))
  }
}
