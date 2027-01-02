import ComposableArchitecture
import Foundation
import GraphcodeKit

/// The chat that has no message yet, as the page "What is on your mind?" holds it. Kept in a
/// file, so that what was typed is still there after the app was closed.
struct NewChat: Codable, Equatable {
  /// The chat it becomes. Fixed before it is one, so that one message makes one chat.
  var id = UUID()
  var text = ""
  var files: [NodAttachment] = []
  /// Who answered last time, or was picked since.
  var agent: CLISessionBackendKind?
  var nodPick: NodPick?

  var isEmpty: Bool { text.allSatisfy(\.isWhitespace) && files.isEmpty }

  /// For an agent that takes words only.
  var words: String {
    let places = files.map { "\($0.kind == .image ? "Picture" : "File"): \($0.reference)" }
    return FirstMessage.words(
      [text.trimmingCharacters(in: .whitespacesAndNewlines), places.joined(separator: "\n")]
        .filter { !$0.isEmpty }.joined(separator: "\n\n"))
  }

  /// The next one, with the same agent and model.
  var next: NewChat { NewChat(agent: agent, nodPick: nodPick) }
}

/// What the page knows beside what is typed.
struct NewChatPage: Equatable {
  var chat = NewChat()
  /// The terminal agents on this Mac, `nil` until they have been looked for.
  var found: [CLISessionBackendKind]?
  var isNodOn = false
  var usual: CLISessionBackendKind = .claudeCode
  /// The message box takes the keyboard when this changes.
  var focusRequests = 0

  var offered: [CLISessionBackendKind] { (isNodOn ? [.nod] : []) + (found ?? []) }

  /// Who answers. `nil` when this Mac has nobody.
  var agent: CLISessionBackendKind? {
    if let picked = chat.agent, picked == .nod ? isNodOn : found?.contains(picked) ?? true {
      return picked
    }
    if isNodOn { return .nod }
    guard let found else { return usual == .nod ? nil : usual }
    return found.contains(usual) ? usual : found.first
  }

  var canSend: Bool { !chat.isEmpty && agent != nil }

  enum Action {
    case opened
    case agentsFound([CLISessionBackendKind])
    case textChanged(String)
    case agentPicked(CLISessionBackendKind)
    case nodPicked(NodPick?)
    case filesAdded([URL])
    case fileRemoved(Int)
    case sendTapped
  }
}

extension AppFeature {
  var guarded: some ReducerOf<Self> {
    SidebarApp(base: SideFilePageEnd(base: HostGuard(base: online)))
  }
}

struct NewChatReducer<Base: Reducer>: Reducer
where Base.State == AppFeature.State, Base.Action == AppFeature.Action {
  let base: Base
  let app: AppFeature

  @Dependency(\.newChatMemory) var memory
  @Dependency(\.chatAgents) var agents
  @Dependency(\.quickChatStore) var quickChatStore
  @Dependency(\.continuousClock) var clock
  @Dependency(\.date.now) var now

  private enum CancelID { case save }

  func reduce(into state: inout AppFeature.State, action: AppFeature.Action)
    -> Effect<AppFeature.Action>
  {
    let firstMessage = heard(action, state)
    let isFirstLook = state.openLoop?.nodChat == nil
    if case .task = action { restore(&state) }
    let effect = base.reduce(into: &state, action: action)
    switch action {
    case .newQuickChatTapped:
      state.openLoop = nil
      state.detailSelection = .quickChats
      state.newChat.focusRequests += 1
      return .merge(effect, .send(.newChat(.opened)))
    case .newChat(let action):
      return .merge(effect, page(&state, action))
    default:
      return .merge(effect, firstMessage, isFirstLook ? handOver(action, state) : .none)
    }
  }

  private func restore(_ state: inout AppFeature.State) {
    guard var chat = memory.load() else { return }
    // It became a chat, and the app was closed before the page was emptied.
    if quickChatStore.chat(id: chat.id) != nil { chat = chat.next }
    state.newChat.chat = chat
  }

  private func page(_ state: inout AppFeature.State, _ action: NewChatPage.Action)
    -> Effect<AppFeature.Action>
  {
    switch action {
    case .opened:
      state.newChat.isNodOn = agents.isNodOn()
      state.newChat.usual = agents.usual()
      return .run { send in await send(.newChat(.agentsFound(await agents.find()))) }

    case .agentsFound(let found):
      state.newChat.found = found
      return .none

    case .textChanged(let text): state.newChat.chat.text = text
    case .agentPicked(let agent): state.newChat.chat.agent = agent
    case .nodPicked(let pick): state.newChat.chat.nodPick = pick
    case .filesAdded(let files):
      state.newChat.chat.files += files.map { NodAttachment(file: $0) }
        .filter { !state.newChat.chat.files.contains($0) }
    case .fileRemoved(let index):
      guard state.newChat.chat.files.indices.contains(index) else { return .none }
      state.newChat.chat.files.remove(at: index)

    case .sendTapped: return send(&state)
    }
    return .run { [chat = state.newChat.chat] _ in
      try await clock.sleep(for: .milliseconds(300))
      memory.save(chat)
    }
    .cancellable(id: CancelID.save, cancelInFlight: true)
  }

  /// The message is written first, then the chat, and only then is the page emptied: closed at
  /// any point between, it is either still on the page or in its chat.
  private func send(_ state: inout AppFeature.State) -> Effect<AppFeature.Action> {
    guard state.newChat.canSend, let agent = state.newChat.agent else { return .none }
    let new = state.newChat.chat
    let name = ChatName.from(new.text)
    let chat = QuickChat(
      id: new.id, title: name ?? "New chat", backend: agent, createdAt: now, lastUsedAt: now,
      awaitsName: name == nil ? true : nil, nodPick: agent == .nod ? new.nodPick : nil)
    let known = Array(state.quickChats)
    let isSaved = app.saved(
      &state, "The chat could not be started, because it could not be saved.",
      {
        try quickChatStore.firstMessage(of: chat.id).write(
          agent == .nod
            ? try JSONEncoder().encode(
              NodCommand.Send(
                text: new.text.trimmingCharacters(in: .whitespacesAndNewlines),
                attachments: new.files))
            : Data(new.words.utf8))
        try quickChatStore.create(chat, known: known)
      })
    guard isSaved else { return .none }
    var next = new.next
    next.agent = agent
    state.newChat.chat = next
    memory.save(next)
    state.quickChats.append(chat)
    app.recordVisit(.quickChat(id: chat.id), &state)
    return .merge(.cancel(id: CancelID.save), app.reopenQuickChat(chat, &state))
  }

  // MARK: The first message of a Nod chat

  /// Sent again under the same number when the app was closed before Nod answered, and Nod
  /// carries that out once.
  private func handOver(_ action: AppFeature.Action, _ state: AppFeature.State)
    -> Effect<AppFeature.Action>
  {
    guard case .openLoop(.chatSurfaceAppeared) = action, let open = state.openLoop,
      open.isQuickChat,
      let data = quickChatStore.firstMessage(of: open.node.id).read(),
      let message = try? JSONDecoder().decode(NodCommand.Send.self, from: data)
    else { return .none }
    return .send(.openLoop(.nodChat(.firstMessage(message))))
  }

  private func heard(_ action: AppFeature.Action, _ state: AppFeature.State)
    -> Effect<AppFeature.Action>
  {
    guard case .openLoop(.nodChat(.commandFinished(.sent(.send)))) = action,
      let open = state.openLoop, open.isQuickChat
    else { return .none }
    let message = quickChatStore.firstMessage(of: open.node.id)
    return .run { _ in message.arrived() }
  }
}

struct NewChatMemory: Sendable {
  var load: @Sendable () -> NewChat?
  var save: @Sendable (NewChat) -> Void

  static func stored(in folder: URL) -> NewChatMemory {
    let file = folder.appendingPathComponent("new-chat.json")
    return NewChatMemory(
      load: {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(NewChat.self, from: $0) }
      },
      save: { chat in
        guard let data = try? JSONEncoder().encode(chat) else { return }
        try? data.write(to: file, options: .atomic)
        try? FileManager.default.setAttributes(
          [.posixPermissions: 0o600], ofItemAtPath: file.path)
      })
  }
}

extension NewChatMemory: DependencyKey {
  static var liveValue: NewChatMemory { stored(in: SupportDirectory.url) }
  static let testValue = NewChatMemory(load: { nil }, save: { _ in })
}

/// Who could answer a new chat on this Mac.
struct ChatAgents: Sendable {
  var isNodOn: @Sendable () -> Bool
  var usual: @Sendable () -> CLISessionBackendKind
  var find: @Sendable () async -> [CLISessionBackendKind]
}

extension ChatAgents: DependencyKey {
  static let liveValue = ChatAgents(
    isNodOn: { FeatureRamps.isEnabled(.nod) },
    usual: { GraphcodeSettingsStore.load().defaultBackend },
    find: {
      let all = CLISessionBackendKind.agentsOffered(nodEnabled: false)
      return await withTaskGroup(of: CLISessionBackendKind?.self) { group in
        for agent in all {
          group.addTask {
            guard let program = agent.executableName else { return nil }
            // A shell that is slow to answer says nothing about the agent, so it stays offered.
            return await ProviderPath.isOnPath(program) == false ? nil : agent
          }
        }
        let found = await group.reduce(into: Set()) { if let agent = $1 { $0.insert(agent) } }
        return all.filter(found.contains)
      }
    })
  static let testValue = ChatAgents(
    isNodOn: { false }, usual: { .claudeCode }, find: { [.claudeCode] })
}

extension DependencyValues {
  var newChatMemory: NewChatMemory {
    get { self[NewChatMemory.self] }
    set { self[NewChatMemory.self] = newValue }
  }
  var chatAgents: ChatAgents {
    get { self[ChatAgents.self] }
    set { self[ChatAgents.self] = newValue }
  }
}
