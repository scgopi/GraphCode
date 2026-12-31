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
  /// Something else in the chat has the keys, and the one lighter edge.
  var isRingElsewhere = false
  var isCardKey: (NodCardKey) -> Bool = { _ in false }
  /// A menu closed by key: the box takes the keyboard back.
  var onMenuDone: () -> Void = {}
  /// The keyboard went into the box or out of it.
  var onEditing: (Bool) -> Void = { _ in }

  @Environment(\.nodPaneFocus) private var focus
  @Environment(\.nodMarkdownStyle) private var style
  @State private var isEditing = false
  @State private var selectedAttachment: Int?
  @State private var isAttachMenuOpen = false
  @State private var pictureFailed = false
  @State private var modelPanel = NodPickerPanel()

  private var isNarrow: Bool { pane.width < NodTokens.Width.narrowPaneBelow }

  /// The other chat has the keyboard.
  private var isDocked: Bool { focus.isSplit && !focus.isActive }

  var body: some View {
    VStack(spacing: 0) {
      if !isDocked, !queue.isEmpty { NodQueueStrip(messages: queue, store: store) }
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
    .onChange(of: store.attachments) {
      selectedAttachment = nil
      pictureFailed = false
    }
    .onChange(of: store.draft) { pictureFailed = false }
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
      if pictureFailed { NodPictureFailedLine().padding(.bottom, 8) }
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
        .fill(isDocked ? NodTokens.Palette.surfaceGround : NodTokens.Palette.surfaceBox)
    )
    .overlay(
      RoundedRectangle(cornerRadius: radius)
        .stroke(
          hasRing
            ? NodStyle.boxTyping
            : isDocked ? NodTokens.Palette.lineQuiet : NodTokens.Palette.lineStrong,
          lineWidth: 1)
    )
    .background(NodPickerAnchor(panel: modelPanel))
  }

  private var hasRing: Bool { isEditing && !isRingElsewhere }

  private var radius: CGFloat {
    isDocked ? NodTokens.Radius.card : NodTokens.Radius.messageBox
  }

  private var textView: some View {
    NodComposerTextView(
      text: $store.draft.sending(\.draftChanged),
      placeholder: placeholder,
      focus: focus,
      onEditing: {
        isEditing = $0
        onEditing($0)
      },
      onReturn: { store.send(.returnPressed) },
      onCommandReturn: { store.send(.commandReturnPressed) },
      onEscape: escape,
      onTab: chooseOtherAction,
      onMove: move,
      isCardKey: isCardKey,
      onCardKey: { key in
        guard isCardKey(key) else { return false }
        store.send(.card(.key(key)))
        return true
      },
      onAttach: { urls in urls.forEach(attach) },
      onAttachFailed: { pictureFailed = true },
      onDeleteAttachment: deleteAttachment,
      imageDirectory: store.stateDirectory,
      style: style.body,
      maximumHeight: isDocked ? style.body.lineHeight : pane.height * 0.4
    )
    .fixedSize(horizontal: false, vertical: true)
    .padding(.vertical, isDocked ? 0 : style.body.lineSpacing / 2)
    .accessibilityLabel(
      store.state.isBesideMainChat ? "Message to the side chat" : "Message to Nod")
  }

  private var placeholder: String {
    if isDocked { return store.side == nil ? "Message the main chat" : "Message the side chat" }
    if store.editingQueued != nil { return "An empty message leaves the queue" }
    let phase = NodChatPhase(store.state)
    if case .waiting(.signInRejected) = phase { return "Your message is kept until you sign in" }
    switch phase {
    case .running:
      return isNarrow ? "Add to this turn" : "Add to this turn, or queue what comes next"
    case .starting: return "You can type now. Nod will answer when it is ready."
    case .stopped: return "Say what to do instead"
    default: break
    }
    if store.state.isBesideMainChat { return "Ask the side chat" }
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
            isOnThisMac: store.hosted == nil
              || store.filesAddedHere.contains(attachment.reference),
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
      Image(systemName: "arrow.right").font(.nod(size: 11))
      Text(quote.label).lineLimit(1)
      Spacer(minLength: 4)
      Button {
        store.send(.quoteRemoved(index))
      } label: {
        Image(systemName: "xmark").font(.nod(size: 10)).frame(width: 22, height: 22)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help("Remove quote")
      .accessibilityLabel("Remove quote")
    }
    .font(.nod(size: 13))
    .foregroundStyle(NodStyle.body)
    .padding(.leading, 10)
    .padding(.trailing, 6)
    .frame(minHeight: 30)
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
        Image(systemName: "paperclip").font(.nod(size: 14)).frame(width: 28, height: 28)
      }
      .buttonStyle(NodPickerFill(radius: 6))
      .foregroundStyle(NodStyle.secondary)
      .help("Attach")
      .accessibilityLabel("Attach")
      .popover(isPresented: $isAttachMenuOpen, arrowEdge: .top) {
        NodAttachMenu(loops: finishedLoops) { choice in
          isAttachMenuOpen = false
          choose(choice)
        }
      }
      NodChoices(store: store, paneWidth: pane.width, panel: modelPanel, onDone: onMenuDone)
        .layoutPriority(1)
      Spacer(minLength: 8)
      if let hint, !isNarrow {
        Text(hint)
          .font(.nod(size: 12))
          .foregroundStyle(NodStyle.muted)
          .lineLimit(1)
          .padding(.trailing, 8)
      }
      if store.transcript.isRunning { stopButton.fixedSize().padding(.trailing, 8) }
      sendButton
    }
  }

  private var hint: String? {
    if store.editingQueued != nil { return "Return puts it back, Escape leaves it as it was" }
    if store.transcript.isRunning { return "Return sends now, ⌘Return queues" }
    if store.draft.isEmpty { return "@ files and loops, / commands" }
    return "Shift-Return for a new line"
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
      Image(systemName: "arrow.up").font(.nod(size: 13, weight: .semibold))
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
    let isWaiting = store.transcript.isRunning || store.transcript.heldMessage != nil
    return isWaiting ? store.transcript.queued : []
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

struct NodPictureFailedLine: View {
  static let words = "The picture could not be saved, so it is not attached."

  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: "exclamationmark.triangle").font(.nod(size: 11))
      Text(Self.words).fixedSize(horizontal: false, vertical: true)
    }
    .font(.nod(size: 13))
    .foregroundStyle(NodStyle.body)
    .onAppear { AccessibilityNotification.Announcement(Self.words).post() }
  }
}

/// The paperclip's menu, for people who would rather press a button than drag.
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
