import AppKit
import ComposableArchitecture
import GraphcodeKit
import SwiftUI
import UniformTypeIdentifiers

/// The message box: what goes with the message, the message, and the few choices under it.
/// What waits in the queue sits on top of it.
struct NodComposerView: View {
  @Bindable var store: StoreOf<NodChatFeature>
  var projectName = "this folder"
  /// The pane the box is in: it may take 40% of the height, and says less in a narrow one.
  var pane = CGSize(width: 900, height: 600)
  var droppedCount = 0
  var onMove: (NodComposerTextView.Move) -> Bool = { _ in false }
  /// Escape in an empty box with nothing to stop. Returns whether it meant something.
  var onLeave: () -> Bool = { false }

  @Environment(\.nodPaneFocus) private var focus
  @Environment(\.nodMarkdownStyle) private var style
  @State private var isEditing = false
  @State private var selectedAttachment: Int?
  @State private var isAttachMenuOpen = false

  private var isNarrow: Bool { pane.width < NodTokens.Width.narrowPaneBelow }

  /// The other chat has the keyboard.
  private var isDocked: Bool { focus.isSplit && !focus.isActive }

  var body: some View {
    VStack(spacing: 0) {
      if !isDocked, !queue.isEmpty { queueStrip }
      if droppedCount > 0 {
        NodDropTarget(count: droppedCount)
      } else {
        box
      }
    }
    .frame(maxWidth: .infinity)
    .overlay(alignment: .top) {
      Color.clear.frame(height: 0).overlay(alignment: .bottomLeading) { openMenu }
    }
    .onChange(of: store.filePickRequests) { pickFiles(images: false) }
    .onChange(of: store.attachments) { selectedAttachment = nil }
  }

  @ViewBuilder
  private var openMenu: some View {
    if let menu = store.menu, isEditing || !focus.isActive {
      NodComposerMenuView(
        menu: menu, projectName: projectName,
        width: min(560, NodTokens.Width.column(forPane: pane.width))
      ) { store.send(.menuItemChosen($0, alternate: false)) }
      .fixedSize()
      .padding(.bottom, 8)
    }
  }

  // MARK: The box

  private var box: some View {
    VStack(alignment: .leading, spacing: 0) {
      if !isDocked { carried }
      HStack(spacing: 10) {
        textView
        if isDocked, store.transcript.isRunning { stopButton }
      }
      if !isDocked { controls.padding(.top, 10).padding(.leading, -6) }
    }
    .padding(
      isDocked
        ? EdgeInsets(top: 9, leading: 14, bottom: 9, trailing: 14)
        : EdgeInsets(top: 13, leading: 16, bottom: 10, trailing: 12)
    )
    .background(
      RoundedRectangle(cornerRadius: radius)
        .fill(isDocked ? NodTokens.Palette.surfaceGround : NodTokens.Palette.surfaceRaised)
    )
    .overlay(
      RoundedRectangle(cornerRadius: radius)
        .stroke(
          isEditing
            ? NodStyle.action
            : isDocked ? NodTokens.Palette.lineQuiet : NodTokens.Palette.lineStrong,
          lineWidth: isEditing ? 2 : 1))
  }

  private var radius: CGFloat {
    isDocked ? NodTokens.Radius.card : NodTokens.Radius.messageBox
  }

  private var textView: some View {
    NodComposerTextView(
      text: $store.draft.sending(\.draftChanged),
      placeholder: placeholder,
      focus: focus,
      onEditing: { isEditing = $0 },
      onReturn: { store.send(.returnPressed) },
      onSteer: { store.send(.commandReturnPressed) },
      onEscape: escape,
      onTab: chooseOtherAction,
      onMove: move,
      onAttach: { urls in urls.forEach(attach) },
      onDeleteAttachment: deleteAttachment,
      imageDirectory: store.stateDirectory,
      style: style.body,
      maximumHeight: isDocked ? style.body.lineHeight : pane.height * 0.4
    )
    .fixedSize(horizontal: false, vertical: true)
    .padding(.vertical, isDocked ? 0 : style.body.lineSpacing / 2)
    .accessibilityLabel(store.side == nil ? "Message to Nod" : "Message to the side chat")
  }

  private var placeholder: String {
    if isDocked { return store.side == nil ? "Message the main chat" : "Message the side chat" }
    let phase = NodChatPhase(store.state)
    if case .waiting(.signInRejected) = phase { return "Your message is kept until you sign in" }
    switch phase {
    case .running:
      return isNarrow ? "Add to this turn" : "Add to this turn, or queue what comes next"
    case .starting: return "You can type now. Nod will answer when it is ready."
    case .stopped: return "Say what to do instead"
    default: break
    }
    if store.side != nil { return "Ask the side chat" }
    return isNarrow ? "Ask Nod anything" : "Ask Nod, or tell it what to change"
  }

  private var canSend: Bool {
    !store.draft.allSatisfy(\.isWhitespace) || !store.attachments.isEmpty || !store.quotes.isEmpty
  }

  // MARK: What goes with the message

  @ViewBuilder
  private var carried: some View {
    ForEach(Array(store.quotes.enumerated()), id: \.offset) { index, quote in
      quoteRow(quote, index).padding(.bottom, 8)
    }
    if !store.attachments.isEmpty {
      NodFlowRow(spacing: 14) {
        ForEach(Array(store.attachments.enumerated()), id: \.offset) { index, attachment in
          NodAttachmentCard(
            attachment: attachment, isSelected: selectedAttachment == index,
            onSelect: { selectedAttachment = selectedAttachment == index ? nil : index },
            onRemove: { store.send(.attachmentRemoved(index)) })
        }
      }
      .padding(.top, 2)
      .padding(.bottom, 12)
    }
  }

  private func quoteRow(_ quote: NodQuote, _ index: Int) -> some View {
    HStack(spacing: 8) {
      Image(systemName: "arrow.right").font(.system(size: 11))
      Text("Side chat: \(quote.title)").lineLimit(1)
      Spacer(minLength: 4)
      Button {
        store.send(.quoteRemoved(index))
      } label: {
        Image(systemName: "xmark").font(.system(size: 10)).frame(width: 22, height: 22)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help("Remove quote")
      .accessibilityLabel("Remove quote")
    }
    .font(.system(size: 13))
    .foregroundStyle(NodStyle.body)
    .padding(.leading, 10)
    .padding(.trailing, 6)
    .frame(height: 30)
    .background(
      RoundedRectangle(cornerRadius: NodTokens.Radius.button)
        .fill(NodTokens.Palette.surfaceMenu)
    )
    .help(quote.text)
  }

  // MARK: Under the message

  private var controls: some View {
    HStack(spacing: 2) {
      Button {
        store.send(.mentionsWanted)
        isAttachMenuOpen = true
      } label: {
        Image(systemName: "plus").font(.system(size: 14)).frame(width: 26, height: 26)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .foregroundStyle(NodStyle.secondary)
      .help("Attach")
      .accessibilityLabel("Attach")
      .popover(isPresented: $isAttachMenuOpen, arrowEdge: .top) {
        NodAttachMenu(loops: finishedLoops) { choice in
          isAttachMenuOpen = false
          choose(choice)
        }
      }
      modelMenu
      policyMenu
      Spacer(minLength: 8)
      if let hint, !isNarrow {
        Text(hint)
          .font(.system(size: 12))
          .foregroundStyle(NodStyle.muted)
          .lineLimit(1)
          .padding(.trailing, 8)
      }
      if store.transcript.isRunning { stopButton.padding(.trailing, 8) }
      sendButton
    }
  }

  private var hint: String? {
    if store.transcript.isRunning { return "Return queues, ⌘Return sends now" }
    if store.draft.isEmpty { return "@ files and loops, / commands" }
    return "Shift-Return for a new line"
  }

  private var modelMenu: some View {
    Menu {
      ForEach(NodModelCatalog.models(for: store.engine)) { model in
        Button(model.displayName) { store.send(.modelChosen(model.id)) }
      }
      if let cost = NodChatPresentation.costLabel(for: store.transcript) {
        Divider()
        Text("This chat has used \(cost)")
      }
    } label: {
      NodChoiceLabel(NodChatPresentation.modelLabel(store.model, engine: store.engine))
    }
    .nodChoice()
    .help("Model")
  }

  private var policyMenu: some View {
    Menu {
      Button("Ask before edits") { store.send(.delegate(.editPolicyChosen(.reviewHunks))) }
      Button("Auto: Nod decides, asks if risky") {
        store.send(.delegate(.editPolicyChosen(.auto)))
      }
    } label: {
      NodChoiceLabel(store.editPolicy == .auto ? "Auto" : "Ask")
    }
    .nodChoice()
    .help("What Nod may do without asking")
  }

  private var stopButton: some View {
    Button {
      store.send(.stopTapped)
    } label: {
      HStack(spacing: 7) {
        RoundedRectangle(cornerRadius: 2).fill(NodStyle.ink).frame(width: 9, height: 9)
        Text("Stop")
      }
    }
    .buttonStyle(NodButtonStyle(weight: .secondary))
    .help("Stop Nod (Escape)")
  }

  private var sendButton: some View {
    Button {
      store.send(.returnPressed)
    } label: {
      Image(systemName: "arrow.up").font(.system(size: 13, weight: .semibold))
        .foregroundStyle(canSend ? NodTokens.Palette.actionOnFill : NodStyle.secondary)
        .frame(width: 28, height: 28)
        .background(
          Circle().fill(canSend ? NodStyle.action : NodTokens.Palette.surfaceControl)
        )
        .contentShape(Circle())
    }
    .buttonStyle(.plain)
    .disabled(!canSend)
    .accessibilityLabel("Send")
  }

  // MARK: The queue

  /// A message that is about to start a turn is drawn in the chat, not here.
  private var queue: [NodEvent.UserMessage] {
    store.transcript.isRunning ? store.transcript.queued : []
  }

  private var queueStrip: some View {
    VStack(spacing: 0) {
      ForEach(Array(queue.enumerated()), id: \.element.id) { index, message in
        HStack(spacing: 8) {
          Text(index == 0 ? "Next" : "Then")
            .font(.system(size: 12.5))
            .foregroundStyle(NodStyle.muted)
            .frame(width: 46, alignment: .leading)
          Text(message.text.split(separator: "\n").first.map(String.init) ?? "Attachments")
            .font(.system(size: 14))
            .foregroundStyle(NodStyle.body)
            .lineLimit(1)
          Spacer(minLength: 0)
        }
        .padding(.leading, 16)
        .padding(.trailing, 6)
        .frame(height: 36)
        .overlay(alignment: .bottom) {
          if index < queue.count - 1 { Rectangle().fill(NodStyle.hairline).frame(height: 1) }
        }
        .help(message.text)
      }
    }
    .padding(.bottom, NodTokens.Radius.messageBox)
    .background(strip.fill(NodTokens.Palette.surfaceSidebar))
    .overlay(strip.stroke(NodTokens.Palette.lineStrong, lineWidth: 1))
    .padding(.bottom, -NodTokens.Radius.messageBox)
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Queued messages")
  }

  private var strip: UnevenRoundedRectangle {
    UnevenRoundedRectangle(
      topLeadingRadius: NodTokens.Radius.messageBox, topTrailingRadius: NodTokens.Radius.messageBox)
  }

  // MARK: Keys

  private func escape() {
    if store.menu == nil, selectedAttachment != nil {
      selectedAttachment = nil
    } else if store.menu == nil, store.draft.isEmpty, !store.transcript.isRunning, onLeave() {
      return
    } else {
      store.send(.escapePressed)
    }
  }

  private func move(_ move: NodComposerTextView.Move) -> Bool {
    if store.menu != nil, move == .up || move == .down {
      store.send(.menuMoved(move == .up ? -1 : 1))
      return true
    }
    return onMove(move)
  }

  private func chooseOtherAction() -> Bool {
    guard let item = store.menu?.selected else { return false }
    store.send(.menuItemChosen(item, alternate: true))
    return true
  }

  private func deleteAttachment() -> Bool {
    guard !store.attachments.isEmpty else { return false }
    if let selectedAttachment {
      store.send(.attachmentRemoved(selectedAttachment))
    } else {
      selectedAttachment = store.attachments.count - 1
    }
    return true
  }

  // MARK: Attaching

  private var finishedLoops: [NodMention] {
    store.mentionCandidates.filter {
      if case .loop(_, false, _) = $0.kind { return true } else { return false }
    }
  }

  private func choose(_ choice: NodAttachMenu.Choice) {
    switch choice {
    case .file: pickFiles(images: false)
    case .image: pickFiles(images: true)
    case .window:
      let directory = store.stateDirectory
      Task {
        if let url = await NodPastedFiles.captureWindow(in: directory) { attach(url) }
      }
    case .loop(let mention): store.send(.mentionChosen(mention, alternate: false))
    }
  }

  private func pickFiles(images: Bool) {
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = true
    panel.canChooseDirectories = false
    if images { panel.allowedContentTypes = [.image] }
    guard panel.runModal() == .OK else { return }
    panel.urls.forEach(attach)
  }

  private func attach(_ url: URL) {
    store.send(.attachmentAdded(NodAttachment(file: url)))
  }
}

/// A choice under the message: its value and a small arrow, no box.
struct NodChoiceLabel: View {
  let title: String

  init(_ title: String) { self.title = title }

  var body: some View {
    HStack(spacing: 6) {
      Text(title).lineLimit(1)
      Image(systemName: "chevron.down").font(.system(size: 8, weight: .medium))
        .foregroundStyle(NodStyle.muted)
    }
    .font(.system(size: 12.5))
    .foregroundStyle(NodStyle.secondary)
    .padding(.horizontal, 7)
    .frame(height: 26)
    .contentShape(Rectangle())
  }
}

extension View {
  fileprivate func nodChoice() -> some View {
    menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
  }
}

/// The + menu, for people who would rather press a button than drag.
struct NodAttachMenu: View {
  enum Choice: Equatable {
    case file, image, window
    case loop(NodMention)
  }

  let loops: [NodMention]
  let onChoose: (Choice) -> Void

  @State private var showsLoops = false

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if showsLoops {
        NodMenuRow(symbol: "chevron.left", title: Text("Loop transcript")) { showsLoops = false }
        NodMenuLine()
        ForEach(loops.prefix(12)) { loop in
          NodMenuRow(symbol: "bubble.left", title: Text(loop.title)) { onChoose(.loop(loop)) }
        }
      } else {
        NodMenuRow(symbol: "doc", title: Text("File")) { onChoose(.file) }
        NodMenuRow(symbol: "photo", title: Text("Image")) { onChoose(.image) }
        NodMenuRow(symbol: "macwindow", title: Text("Screenshot of a window")) {
          onChoose(.window)
        }
        if let first = loops.first {
          NodMenuLine()
          NodMenuRow(
            symbol: "bubble.left", title: Text("Loop transcript"),
            detail: first.title + (loops.count > 1 ? " and \(loops.count - 1) more" : "")
          ) { showsLoops = true }
        }
      }
    }
    .padding(6)
    .frame(width: 300)
    .background(NodTokens.Palette.surfaceMenu)
  }
}
