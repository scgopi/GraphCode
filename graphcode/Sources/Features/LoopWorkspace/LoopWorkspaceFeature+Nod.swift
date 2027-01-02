import ComposableArchitecture
import Foundation
import GraphcodeKit

/// Nod's graph layer, carried out where the loop's node, its graph and the daemon
/// connection meet: the chat's delegates, and the cards `NodGraphSlots` draws into it.
extension LoopWorkspaceFeature {
  func nodChatDelegate(_ state: inout State, _ delegate: NodChatFeature.Action.Delegate)
    -> Effect<Action>
  {
    let node = state.node
    let graph = state.graph
    if let hosted = state.nodChat?.hosted, let effect = answerThere(&state, delegate, hosted.host) {
      return effect
    }
    switch delegate {
    case .openInShellTab(let command):
      return openInShellTab(&state, command: command)

    case .forkAsSibling(let messageID):
      guard let chat = state.nodChat, let place = chat.transcript.forkPlace(messageID) else {
        return .none
      }
      let conversationID = chat.transcript.session?.conversationID
      let origin = NodFork.Origin(
        engine: chat.engine, model: chat.model, level: chat.transcript.options?.pickedLevel,
        context: chat.transcript.options?.pickedContext,
        history: chat.transcript.upTo(place).history(goal: nil))
      let settings = nodSettings.current()
      return nodGraphEffect(state) { send in
        _ = try await nodGraphActions.fork(
          node, graph, place, conversationID, origin, settings, send)
      }

    case .runPlanAsComposite(let planID):
      guard let plan = state.nodChat?.editablePlan(planID) else { return .none }
      return runAsLoops(plan, state)

    case .graphCommand(let name, let argument):
      return runGraphVerb("/\(name) \(argument)", state)

    case .messageLoop(let id):
      guard let target = graph.nodesAtAnyDepth.first(where: { $0.id == id }) else {
        return .none
      }
      state.nodChat?.draft = "/ask @\(target.title) "
      return .none

    case .editGoal:
      state.nodGoalDraft = node.goal?.summary ?? state.nodChat?.goal ?? ""
      return .none

    case .signIn, .raiseSpendCap:
      return .run { _ in await nodSettings.openNodSettings() }

    case .editPolicyChosen(let policy):
      state.nodChat?.editPolicy = policy
      return .run { _ in await nodSettings.setEditPolicy(policy) }

    case .show(let target):
      return .send(.side(.linkOpened(target)))

    case .helperOpened(let id, let title):
      return .send(.side(.helperOpened(id, title: title)))

    case .sideChat, .sideChatReopened, .addToMainChat, .mentionsNeeded, .restartNeeded,
      .newerNodWanted, .runtimeNeeded:
      return nodChatRequest(state, delegate)
    }
  }

  /// What a chat on another machine does not do yet, said plainly. `nil` for what it does.
  private func answerThere(
    _ state: inout State, _ delegate: NodChatFeature.Action.Delegate, _ host: String
  ) -> Effect<Action>? {
    switch delegate {
    case .openInShellTab(let command):
      // A line break would run what is only meant to be typed.
      guard command.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
      else {
        state.nodChat?.sendError = "This has several lines. Copy it and paste it in a shell tab."
        return Effect.none
      }
      return nil
    case .show(.page(let url)):
      return .run { _ in await MainActor.run { NodEditor.openOutside(url) } }
    case .show:
      state.nodChat?.sendError = "This is on \(host) and cannot be shown here yet."
    case .helperOpened:
      state.nodChat?.sendError = "A helper's own page cannot be shown for \(host) yet."
    case .sideChat, .sideChatReopened, .addToMainChat:
      state.nodChat?.sendError = "Side chats do not work on \(host) yet."
    case .forkAsSibling:
      state.nodChat?.sendError = "Forks do not work on \(host) yet."
    case .runPlanAsComposite(let planID):
      state.nodChat?.sendError =
        "Plans cannot become loops on \(host) yet. Nod can carry it out in this chat."
      return .send(.nodChat(.card(.planFailed(planID: planID))))
    default:
      return nil
    }
    return Effect.none
  }

  private func nodChatRequest(_ state: State, _ delegate: NodChatFeature.Action.Delegate)
    -> Effect<Action>
  {
    switch delegate {
    case .sideChat(let question):
      return .send(.side(.chatAsked(question)))

    case .sideChatReopened(let id):
      return .send(.side(.closedChatOpened(id)))

    case .mentionsNeeded:
      return .send(
        .nodChat(
          .mentionsSupplied(
            NodMention.loops(in: state.graph, besides: state.node.id),
            directory: state.workingDirectory)))

    case .restartNeeded:
      return .send(.restartLoopTapped)

    // In place: nothing of the pane belongs to the session, and what is typed stays.
    case .newerNodWanted:
      let nodeID = state.node.id
      return nodGraphEffect(state) { send in try await send(.restartNode(nodeID)) }

    case .runtimeNeeded:
      return requestNodSession(state)

    default:
      return .none
    }
  }

  /// Nod is told which loops its plan became, so the chat can link to them.
  private func runAsLoops(_ plan: NodEditablePlan, _ state: State) -> Effect<Action> {
    let (node, projectPath) = (state.node, state.projectPath)
    let context = state.nodChat.flatMap {
      NodBrief.Context(engine: $0.engine, size: $0.pickedContext)
    }
    return .run { [nodGraphActions, orchestratorClient] send in
      do {
        let id = try await nodGraphActions.runAsComposite(plan, node, context) { command in
          try await orchestratorClient.send(
            .graphCommand(projectPath: projectPath, command: command))
        }
        await send(
          .nodChat(
            .card(.planRan(planID: plan.planID, nodeID: id, loops: plan.compositeLoopCount))))
      } catch {
        await send(.nodChat(.card(.planFailed(planID: plan.planID))))
        await send(.nodGraphActionFailed(error.localizedDescription))
      }
    }
  }

  private func runGraphVerb(_ command: String, _ state: State) -> Effect<Action> {
    switch NodGraphVerb.parse(command) {
    case .failure(.usage(let usage)):
      return .send(.nodGraphActionFailed("Usage: \(usage)"))
    case .failure(.notAGraphVerb):
      return .none
    case .success(let verb):
      switch verb.commands(from: state.node.id, in: state.graph) {
      case .failure(let error):
        return .send(.nodGraphActionFailed(error.message))
      case .success(let commands):
        return nodGraphEffect(state) { send in
          for command in commands { try await send(command) }
        }
      }
    }
  }

  /// Asks graphcoded for this loop's session: resumed if it ended, started if it never ran.
  /// A no-op while one is alive, so opening the pane can ask unconditionally.
  func requestNodSession(_ state: State) -> Effect<Action> {
    let nodeID = state.node.id
    guard !state.isQuickChat else {
      return .run { [orchestratorClient] _ in
        try? await orchestratorClient.send(.openQuickChat(id: nodeID))
      }
    }
    return nodGraphEffect(state) { send in try await send(.resumeSession(nodeID)) }
  }

  func nodGraphLayer(_ state: inout State, _ action: Action) -> Effect<Action> {
    switch action {
    case .nodHandoffTapped(let offer, let brief, let turn):
      state.nodSettledHandoffs.insert(turn)
      state.nodHandedOn[turn] = NodHandedOn(targets: offer.targets.map(\.title), at: now)
      let commands = offer.commands(brief: brief)
      return nodGraphEffect(state) { send in
        for command in commands { try await send(command) }
      }

    case .nodHandoffDismissed(let turn):
      state.nodSettledHandoffs.insert(turn)
      return .none

    case .nodMailAnswered(let mail, let text):
      guard let command = mail.answerCommand(from: state.node.id, text: text) else {
        return .none
      }
      state.nodRepliedMail[mail.messageID] = now
      return nodGraphEffect(state) { send in try await send(command) }

    case .nodGoalDraftChanged(let draft):
      state.nodGoalDraft = draft
      return .none

    case .nodGoalSaved:
      let summary = (state.nodGoalDraft ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      guard !summary.isEmpty else { return .none }
      state.nodGoalDraft = nil
      let command = GraphCommand.updateNode(state.node.id, update: NodeUpdate(goalSummary: summary))
      return nodGraphEffect(state) { send in try await send(command) }

    case .nodGraphActionFailed(let message):
      state.nodChat?.sendError = message
      return .none

    default:
      return .none
    }
  }

  /// Runs `body` with the app's daemon connection as its `GraphCommand` sender; a throw
  /// lands in the chat's error line.
  private func nodGraphEffect(
    _ state: State, _ body: @escaping @Sendable (NodGraphActions.Send) async throws -> Void
  ) -> Effect<Action> {
    let projectPath = state.projectPath
    let orchestratorClient = orchestratorClient
    return .run { send in
      do {
        try await body { command in
          try await orchestratorClient.send(
            .graphCommand(projectPath: projectPath, command: command))
        }
      } catch {
        await send(.nodGraphActionFailed(error.localizedDescription))
      }
    }
  }
}

extension NodMention {
  /// The other loops of a graph, the working ones first.
  static func loops(in graph: LoopGraph, besides id: UUID) -> [NodMention] {
    let others = graph.nodesAtAnyDepth.filter { $0.id != id }
    let working = others.filter { $0.displayState == .running }
    return (working + others.filter { $0.displayState != .running }).map { node in
      let isRunning = node.displayState == .running
      let detail: String
      if isRunning {
        detail = "Running" + (LoopCardPresentation(node: node).liveLine.map { ", \($0)" } ?? "")
      } else {
        detail = (node.isResolved ? "Finished" : "Not running") + ", adds its transcript"
      }
      return NodMention(
        title: node.title, kind: .loop(id: node.id, isRunning: isRunning, detail: detail))
    }
  }
}
