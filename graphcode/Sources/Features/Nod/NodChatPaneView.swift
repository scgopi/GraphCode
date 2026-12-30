import AppKit
import ComposableArchitecture
import GraphcodeKit
import SwiftUI
import UniformTypeIdentifiers

/// Nod's chat, in the slot a CLI loop's terminal takes: the goal line on top, one reading
/// column, whatever needs the person, and the message box. The graph layer draws into
/// `NodGraphSlots`.
struct NodChatPaneView: View {
  @Bindable var store: StoreOf<NodChatFeature>
  /// For the permission card's "Always in <project>".
  var projectName: String

  @Environment(\.nodGraphSlots) private var slots
  @Environment(\.nodPaneFocus) private var focus
  @State private var list = NodListModel()
  @State private var search = NodSearch()
  @State private var wideTable: NodTable?
  @State private var viewer: NodPictureChoice?
  @State private var question: NodLinkQuestion?
  @State private var links = NodLinkHandler()
  @State private var size = CGSize(width: 900, height: 600)
  @State private var boxHeight: CGFloat = 100
  @State private var droppedCount = 0
  @State private var leftAt: Date?
  @State private var focusReturns = 0
  @State private var isBoxFocused = false

  private var isNarrow: Bool { size.width < NodTokens.Width.narrowPaneBelow }
  private var style: NodMarkdownStyle {
    NodMarkdownStyle(isNarrow: isNarrow, scale: NodTextSize.shared.scale)
  }

  var body: some View {
    VStack(spacing: 0) {
      slots.goalLine?().scrolls(past: size.height / 2)
      if search.isOpen { NodSearchBar(search: search, isNarrow: isNarrow, onClose: closeSearch) }
      if store.isSigningIn {
        GeometryReader { pane in
          ScrollView { signIn.frame(minHeight: pane.size.height) }
            .scrollBounceBehavior(.basedOnSize)
        }
      } else {
        messages
        bottom
      }
    }
    .paneFloor(alignment: .bottom)
    .environment(\.nodMarkdownStyle, style)
    .background(NodStyle.paneBackground)
    .background { NodPaneClicks(onClick: focus.onFocused) }
    .background { if focus.isActive { shortcuts } }
    .onDrop(
      of: [.fileURL],
      delegate: NodFileDrop(count: $droppedCount) { urls in
        for url in urls { store.send(.attachmentAdded(NodAttachment(file: url))) }
      }
    )
    .onGeometryChange(for: CGSize.self) {
      $0.size
    } action: {
      size = $0
    }
    .onChange(of: input) { _, input in if search.isOpen { search.follow(input) } }
    .onChange(of: search.query) { _, query in
      list.query = query
      if query.isEmpty { list.match = nil }
    }
    .onChange(of: store.draft) { list.keyRow = nil }
    .onChange(of: store.editingMessage == nil) { _, isOver in
      if isOver, focus.isActive, !search.isOpen { focusReturns += 1 } else { list.keyRow = nil }
    }
    .onChange(of: isBoxFocused && focus.isActive, initial: true) { _, hasKeys in
      list.hasKeys = hasKeys
    }
    .onChange(of: cardField) { before, _ in
      // Its text field went away, and the keyboard with it.
      if before != nil, focus.isActive, !search.isOpen { focusReturns += 1 }
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification))
    { _ in leftAt = Date() }
    .task { await store.send(.task).finish() }
  }

  /// Names the card whose field the person may be typing in.
  private var cardField: String? {
    if let hunk = store.commentingHunkID { return hunk }
    if store.card.changes != nil { return store.card.id }
    guard case .question(let asked) = store.transcript.openCard else { return nil }
    return "\(asked.askID).\(store.state.cardDraft(asked.askID).question)"
  }

  private var input: NodRowInput {
    NodRowInput(
      transcript: store.transcript, showsCompacted: store.isCompactedExpanded,
      folds: store.folds, hasAfterTurn: slots.afterTurn != nil, style: style, files: facts,
      sideMarks: slots.sideMarks, gitNotes: slots.gitNotes, forks: slots.forks,
      shownVersions: store.shownVersions, leftAt: leftAt,
      notice: store.side.map { side in
        side.moment().map { "Knows the main chat up to \($0)" } ?? "Separate from the main chat"
      })
  }

  private var signIn: some View {
    NodSignInView(
      model: NodSetupModel(), engine: store.signInEngine ?? store.engine,
      isEngineFixed: store.transcript.hasTurns || store.side != nil,
      setsDefault: store.signInEngine == nil, isMainChat: store.loopType == .sketch,
      onSignedIn: { store.send(.signedIn) }, onLater: { store.send(.signInDeferred) }
    )
    .id(store.signInEngine)
  }

  // MARK: Messages

  private var messages: some View {
    GeometryReader { pane in
      NodMessageList(
        input: input, slots: slots, model: list, width: pane.size.width, links: links,
        forking: store.forkMenuMessageID
      ) { row in
        NodRowView(row: row, store: store, list: list, projectName: projectName)
          .environment(\.nodContentActions, actions)
          .environment(\.nodMarkdownStyle, style)
      } bar: { row in
        NodRowBar(row: row, store: store, list: list, style: style)
          .environment(\.nodContentActions, actions)
      }
      .overlay(alignment: .top) {
        NodPinnedQuestion(store: store, list: list, style: style, paneWidth: pane.size.width)
      }
      .overlay(alignment: .bottom) {
        if !store.transcript.hasTurns {
          if let side = store.side {
            NodSideIntro(side: side)
          } else if NodChatPhase(store.state) == .starting {
            NodStatusLine(text: "Starting Nod", since: .distantPast)
              .frame(maxWidth: NodTokens.Width.block)
              .padding(.bottom, 14)
              .nodSidePadding()
          } else {
            NodNewChat(store: store, projectName: projectName)
          }
        }
      }
      .overlay(alignment: .bottom) {
        NodJumpToLatest(store: store, list: list)
      }
    }
    .overlay {
      if let wideTable {
        NodWideTableView(table: wideTable, title: "Table") { self.wideTable = nil }
          .environment(\.nodContentActions, actions)
      }
    }
    .overlay {
      if let viewer {
        NodPictureViewer(
          pictures: viewer.pictures, index: viewer.index,
          onAsk: { image, question in
            guard let url = NodPastedFiles.save(image, in: store.stateDirectory) else { return }
            attach(url)
            if !question.isEmpty { actions.addToMessage(question) }
          }, onClose: { self.viewer = nil }
        )
        .id(viewer)
        .environment(\.nodContentActions, actions)
      }
    }
  }

  private var facts: NodFileFacts {
    NodFileFacts(
      host: store.hosted?.host, directory: store.directory, index: store.files,
      pullRequests: store.pullRequests)
  }

  private func attach(_ url: URL) {
    store.send(.attachmentAdded(NodAttachment(file: url)))
  }

  private var actions: NodContentActions {
    links.facts = facts
    links.show = { store.send(.delegate(.show($0))) }
    links.ask = { question = $0 }
    links.tell = { store.send(.startFailed($0)) }
    links.showPicture = { viewer = NodPictureChoice([$0], at: 0) }
    links.goToHeading = { list.scrollToHeading($0) }
    links.goToMessage = goTo
    links.changes = {
      let facts = facts
      return store.transcript.turns.flatMap { facts.changes(in: $0) }
    }
    let content = NodContentActions(
      links: links,
      openWide: { wideTable = $0 },
      addToMessage: { text in
        let draft = store.draft
        store.send(.draftChanged(draft.isEmpty ? text : "\(draft)\n\n\(text)"))
      },
      showPicture: { picture, among in
        viewer = NodPictureChoice(among, at: among.firstIndex(of: picture) ?? 0)
      }, attach: attach)
    links.addToMessage = content.addToMessage
    return content
  }

  private func goTo(_ link: NodMessageLink) {
    guard link.loop == store.nodeID, let message = link.message else {
      if let url = URL(string: link.address) { links.show(.loop(url)) }
      return
    }
    guard let turn = store.transcript.turn(ofMessage: message) else { return }
    if turn.isCompacted, !store.isCompactedExpanded { store.send(.compactedToggled) }
    let isPrompt = turn.prompt?.id == message
    let row = "\(turn.number)." + (isPrompt ? "prompt" : "\(message).0")
    // The rows of an older part of the chat are made after this.
    DispatchQueue.main.async { list.goToMessage(row) }
  }

  private func answer(_ question: NodLinkQuestion, _ isYes: Bool) {
    self.question = nil
    guard isYes else { return }
    switch question {
    case .misleading(_, let url): links.show(.page(url))
    case .outside(let file, let inEditor):
      links.open(file, elsewhere: inEditor, isAllowed: true)
    case .missing(let file): links.show(.search(file.name))
    }
  }

  // MARK: Search

  private var shortcuts: some View {
    Group {
      Button("Find in Chat", action: openSearch).keyboardShortcut("f")
      Button("Find Next") { search.move(by: 1) }.keyboardShortcut("g")
      Button("Find Previous") { search.move(by: -1) }.keyboardShortcut(
        "g", modifiers: [.command, .shift])
      Button("Change Mode") { store.send(.card(.modeStepped)) }
        .keyboardShortcut("p", modifiers: [.command, .option])
      Button("Copy as Markdown") { copyKeyedRow(asMarkdown: true) }
        .keyboardShortcut("c", modifiers: [.command, .shift])
        .disabled(list.keyRow == nil)
      Button("Quick Look") { _ = list.quickLook() }.keyboardShortcut("y")
      Button("Larger Text") { NodTextSize.shared.step(by: 1) }.keyboardShortcut("=")
      Button("Larger Text") { NodTextSize.shared.step(by: 1) }.keyboardShortcut("+")
      Button("Smaller Text") { NodTextSize.shared.step(by: -1) }.keyboardShortcut("-")
      Button("Usual Text Size") { NodTextSize.shared.reset() }.keyboardShortcut("0")
    }
    .frame(width: 0, height: 0)
    .opacity(0)
    .accessibilityHidden(true)
  }

  private func openSearch() {
    search.onShow = show
    search.open(input)
  }

  private func closeSearch() {
    search.close()
    list.match = nil
    focusReturns += 1
  }

  private func show(_ match: NodSearch.Match) {
    if match.isCompacted, !store.isCompactedExpanded { store.send(.compactedToggled) }
    for id in match.opens where store.folds[id] != true {
      store.send(.foldChanged(id: id, isOpen: true))
    }
    if !match.opens.isEmpty { list.opened.insert(match.row) }
    if list.tables[match.row]?.showsAll != true {
      list.tables[match.row, default: NodTableState()].showsAll = true
    }
    list.match = (match.row, match.occurrence)
    list.scrollToRow(match.row, 120)
  }

  // MARK: Bottom

  private var bottom: some View {
    VStack(spacing: 12) {
      if !list.isAtBottom, let turn = store.transcript.currentTurn,
        let step = store.transcript.currentStep
      {
        NodStatusLine(text: step, since: turn.startedAt)
      }
      if hasCards { cards.scrolls(past: max(size.height - boxHeight - 90, 90)) }
      NodComposerView(
        store: store, projectName: projectName, pane: size, droppedCount: droppedCount,
        onMove: move, onLeave: leave, isRingElsewhere: isRingElsewhere,
        isCardKey: { list.keyRow == nil && store.state.takes($0) },
        onMenuDone: { focusReturns += 1 },
        onEditing: { isBoxFocused = $0 }
      )
      .environment(\.nodPaneFocus, composerFocus)
      .onGeometryChange(for: CGFloat.self) {
        $0.size.height
      } action: {
        boxHeight = $0
      }
    }
    .frame(maxWidth: NodStyle.columnWidth)
    .padding(.top, 8)
    .padding(.bottom, 16)
    .nodSidePadding()
    .frame(maxWidth: .infinity)
  }

  private var cards: some View {
    VStack(spacing: 12) {
      slots.aboveComposer?()
      if let question {
        NodLinkQuestionCard(question: question, project: facts.project) { answer(question, $0) }
      }
      if let notice = NodNotice(store.state) { NodNoticeCard(notice: notice, store: store) }
      hostNotice
      if let server = store.transcript.shownToolServer {
        NodToolServerView(server: server, since: store.transcript.toolServersAt) { step in
          store.send(.card(.signInServer(id: server.id, step)))
        }
      }
      if let error = store.sendError {
        HStack(spacing: 8) {
          Text(error).font(.nod(size: 13)).foregroundStyle(NodStyle.failed)
          Spacer()
          Button("Dismiss") { store.send(.errorDismissed) }.buttonStyle(NodLinkButtonStyle())
        }
      }
    }
    // The outline of a card is drawn half outside of it.
    .padding(1)
  }

  /// The box takes the keyboard back when a search closes.
  private var composerFocus: NodPaneFocus {
    var focus = focus
    focus.request += focusReturns
    return focus
  }

  private var isRingElsewhere: Bool {
    list.keyRow != nil || store.editingMessage != nil
      || (store.state.isBoxEmpty && store.transcript.openCard != nil)
  }

  /// Escape in an empty box walks among the messages, and Escape again comes back.
  private func leave() -> Bool {
    if list.keyRow == nil { list.moveKey(0) } else { list.keyRow = nil }
    return true
  }

  private func move(_ move: NodComposerTextView.Move) -> Bool {
    switch move {
    case .up, .down:
      guard list.keyRow != nil else { return false }
      list.moveKey(move == .up ? -1 : 1)
    case .previousQuestion: list.moveQuestion(-1)
    case .nextQuestion: list.moveQuestion(1)
    case .latest: list.scrollToBottom()
    case .copy: return copyKeyedRow()
    case .look:
      guard list.keyRow != nil else { return false }
      return list.quickLook()
    case .open:
      if let row = list.keyedRow(), case .prompt = row.content, store.state.canEdit(row.turn) {
        store.send(.message(.editTapped(turn: row.turn)))
        return true
      }
      guard let row = list.keyedRow(), case .activity(_, let isOpen) = row.content else {
        return list.keyRow != nil
      }
      store.send(.foldChanged(id: row.id, isOpen: !isOpen))
    }
    return true
  }

  @discardableResult
  private func copyKeyedRow(asMarkdown: Bool = false) -> Bool {
    switch list.keyedRow()?.content {
    case .prompt(let message, _, _, _, _)? where asMarkdown: NodClipboard.copy(message.text)
    case .answerActions(let answer)? where asMarkdown: NodClipboard.copy(answer.message.text)
    case .prompt(let message, _, let text, _, _)?:
      NodClipboard.copy(NodCopy(message.text, text, keepsLineBreaks: true))
    case .answerActions(let answer)?:
      NodClipboard.copy(
        NodCopy(answer.message.text, NodMarkdown(answer.message.text, style: style)))
    default: return false
    }
    return true
  }
}

/// What a side chat says before its first question.
struct NodSideIntro: View {
  let side: NodSideContext

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Text(side.isSeparate ? "Start a new chat" : "Ask something on the side")
        .font(NodTokens.Typography.heading2.scaledFont)
        .foregroundStyle(NodStyle.ink)
      Text(
        side.moment().map {
          "This chat knows the main chat up to \($0). The main chat is not told what you say here."
        } ?? "This chat starts empty. Your other chats in this loop can't see it."
      )
      .padding(.top, 8)
      Text(
        (side.isSeparate
          ? "Same folder and rules. "
            + "Once you've written something, you can open it again after closing."
          : "It works in the same folder and can do everything the main chat can. "
            + "Close it with ⌘W and it is kept.")
      )
      .font(.nod(size: 13))
      .lineSpacing(4)
      .foregroundStyle(NodStyle.secondary)
      .padding(.top, 10)
    }
    .font(NodTokens.Typography.body.scaledFont)
    .lineSpacing(NodTokens.Typography.body.scaledLineSpacing)
    .foregroundStyle(NodStyle.body)
    .fixedSize(horizontal: false, vertical: true)
    .frame(maxWidth: 460, alignment: .leading)
    .frame(maxWidth: NodTokens.Width.block, alignment: .leading)
    .padding(.bottom, 26)
    .nodSidePadding()
  }
}

extension NodChatPaneView {
  @ViewBuilder fileprivate var hostNotice: some View {
    if let hosted = store.hosted, let reason = store.hostAway {
      Text("No news from \(hosted.host): \(reason). The chat goes on when it is back.")
        .font(.nod(size: 13)).foregroundStyle(NodStyle.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
  }
}

extension NodChatPaneView {
  private var hasCards: Bool {
    slots.aboveComposer != nil || question != nil || NodNotice(store.state) != nil
      || store.transcript.shownToolServer != nil || store.sendError != nil
      || (store.hosted != nil && store.hostAway != nil)
  }
}
