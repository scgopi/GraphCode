import ComposableArchitecture
import GraphcodeKit
import SwiftUI

extension NodGraphSlots {
  /// The graph layer for one loop's chat, from the workspace's node and graph: who it sits
  /// between, mail from siblings with Nod's draft underneath, the handoff once its goal
  /// holds, and plans as editable cards. A loop with no edges gets the plain pane.
  @MainActor
  static func workspace(
    _ store: StoreOf<LoopWorkspaceFeature>, chat: StoreOf<NodChatFeature>
  ) -> NodGraphSlots {
    let node = store.node
    let graph = store.graph
    let transcript = chat.transcript
    let inbound = NodGraphLayerModel.inboundMail(in: transcript, nodeID: node.id, graph: graph)
    let open: (UUID) -> Void = { store.send(.railTargetTapped($0)) }

    return NodGraphSlots(
      goalLine: {
        AnyView(
          NodGoalLine(
            chat: chat, context: NodGraphContext(nodeID: node.id, in: graph), onOpenLoop: open,
            onRestart: { store.send(.restartLoopTapped) },
            onShowInGraph: { store.send(.showInGraphTapped) }, showsLine: false))
      },
      mailDraft: { draft in
        if let inReplyTo = draft.inReplyTo, inbound[inReplyTo] != nil {
          return AnyView(EmptyView())
        }
        return AnyView(
          NodMailDraftCardView(
            draft: draft, isSent: chat.sentDrafts[draft.draftID] != nil
          ) {
            chat.send(.sendDraftTapped(draftID: draft.draftID, text: draft.text))
          })
      },
      loops: { id in
        let children = graph.nodesAtAnyDepth.first { $0.id == id }?.subGraph?.nodes ?? []
        return children.map { NodGraphContext.Neighbour($0) }
      },
      openLoop: open,
      loopTitle: { id in graph.nodesAtAnyDepth.first { $0.id == id }?.title },
      inboundMessage: { message, _ in
        guard let mail = inbound[message.id] else { return nil }
        let draft = transcript.mailDraft(inReplyTo: mail.messageID)
        return AnyView(
          NodInlineMailCard(
            mail: mail, draft: draft,
            receivedAt: transcript.turns.first { $0.prompt?.id == message.id }?.startedAt,
            repliedAt: transcript.repliedAt(mail.messageID, from: mail.sender?.id)
              ?? draft.flatMap { chat.sentDrafts[$0.draftID] }
              ?? store.nodRepliedMail[mail.messageID],
            onSendReply: { draft, text in
              chat.send(.sendDraftTapped(draftID: draft.draftID, text: text))
            },
            onAnswerMyself: { store.send(.nodMailAnswered(mail, text: $0)) },
            onOpenTranscript: open))
      },
      senderTitle: { inbound[$0.id]?.senderTitle },
      afterGoalCheck: { check in
        if let handedOn = store.nodHandedOn[check.turn] {
          return AnyView(NodHandedOnLine(handedOn: handedOn))
        }
        guard
          let offer = NodGraphLayerModel.handoffOffer(
            after: check, in: transcript, node: node, graph: graph,
            settled: store.nodSettledHandoffs)
        else { return nil }
        return AnyView(
          NodHandoffOfferView(
            offer: offer,
            onHandOff: { store.send(.nodHandoffTapped(offer, brief: $0, turn: check.turn)) },
            onDismiss: { store.send(.nodHandoffDismissed(turn: check.turn)) }))
      },
      sideMarks: store.sideMarks, gitNotes: store.layout.side.gitNotes,
      forks: NodGraphLayerModel.forks(of: node.id, in: graph))
  }
}

/// The decisions behind the slots, apart from the views so they can be tested as values.
enum NodGraphLayerModel {
  static func forks(of id: UUID, in graph: LoopGraph) -> [NodForkMark] {
    graph.nodesAtAnyDepth
      .filter { $0.lineage?.kind == .fork && $0.lineage?.sourceNodeID == id }
      .map { NodForkMark(id: $0.id, title: $0.title, at: $0.createdAt) }
      .sorted { $0.at < $1.at }
  }

  /// What came from another loop, by message id.
  static func inboundMail(in transcript: NodTranscript, nodeID: UUID, graph: LoopGraph)
    -> [String: NodInboundMail]
  {
    var mail: [String: NodInboundMail] = [:]
    let added = transcript.turns.flatMap(\.items).compactMap { item in
      if case .steer(let message) = item { return message }
      return nil
    }
    for message in transcript.turns.compactMap(\.prompt) + added + transcript.forPerson {
      mail[message.id] = NodInboundMail.classify(message, nodeID: nodeID, in: graph)
    }
    return mail
  }

  /// Offered under the newest goal check only, while the loop is still open and the offer
  /// has been neither taken nor put away.
  static func handoffOffer(
    after check: NodEvent.GoalCheck, in transcript: NodTranscript, node: LoopNode,
    graph: LoopGraph, settled: Set<Int>
  ) -> NodHandoffOffer? {
    guard check == transcript.lastGoalCheck, !settled.contains(check.turn), !node.isResolved
    else { return nil }
    return NodHandoffOffer.make(
      check: check, nodeID: node.id, in: graph,
      summaries: transcript.lastAssistantText.map { [$0] } ?? [])
  }
}

extension NodTranscript {
  func mailDraft(inReplyTo messageID: String) -> NodEvent.MailDraft? {
    for turn in turns.reversed() {
      for item in turn.items.reversed() {
        if case .mailDraft(let draft) = item, draft.inReplyTo == messageID { return draft }
      }
    }
    return nil
  }

  /// When Nod's answer to this message went out. Nod rarely names the message, so what it sent
  /// to the sender in the same turn counts too.
  func repliedAt(_ messageID: String, from sender: UUID?) -> Date? {
    for turn in turns.reversed() {
      let isAbout = turn.prompt?.id == messageID
      for case .mailSent(let sent) in turn.items.reversed()
      where sent.mail.inReplyTo == messageID || (isAbout && sent.mail.toNodeID == sender) {
        return sent.at
      }
    }
    return nil
  }

  var lastAssistantText: String? {
    for turn in turns.reversed() {
      for item in turn.items.reversed() {
        if case .text(let message) = item, message.isFinal { return message.text }
      }
    }
    return nil
  }
}

/// Edit goal, from the goal-check card or `/goal`. A sheet because the terminal beside it
/// holds first responder and an inline field would never get the keyboard.
struct NodGoalEditSheet: View {
  @Bindable var store: StoreOf<LoopWorkspaceFeature>

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text("Edit goal").font(.headline)
      Text("Done when…").font(.caption).foregroundStyle(.secondary)
      TextEditor(
        text: Binding(
          get: { store.nodGoalDraft ?? "" }, set: { store.send(.nodGoalDraftChanged($0)) })
      )
      .font(.system(size: 13))
      .frame(minWidth: 420, minHeight: 90)
      HStack {
        Spacer()
        Button("Cancel") { store.send(.nodGoalDraftChanged(nil)) }
          .keyboardShortcut(.cancelAction)
        Button("Save") { store.send(.nodGoalSaved) }
          .keyboardShortcut(.defaultAction)
          .disabled(
            (store.nodGoalDraft ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
    }
    .padding(16)
  }
}

extension View {
  func nodGoalEditSheet(_ store: StoreOf<LoopWorkspaceFeature>) -> some View {
    sheet(
      isPresented: Binding(
        get: { store.nodGoalDraft != nil },
        set: { if !$0 { store.send(.nodGoalDraftChanged(nil)) } })
    ) {
      NodGoalEditSheet(store: store)
    }
  }
}
