import ComposableArchitecture
import GraphcodeKit
import SwiftUI

enum LeftSidebarStyle {
  typealias Colors = NodTokens.LeftSidebar

  static let row: CGFloat = 30
  static let loop: CGFloat = 28
  static let indent: CGFloat = 16
  /// From the sidebar's edge to what is drawn behind a chosen row, and from there to its words.
  static let outside: CGFloat = 8
  static let inside: CGFloat = 10
  static let narrowBelow: CGFloat = 240
  static let text = Font.system(size: 13)
  static let small = Font.system(size: 12)
}

/// How a row stands among the others.
struct SidebarRowLook: Equatable {
  /// It is what fills the window.
  var isOpen = false
  /// The arrow keys are at it.
  var isMarked = false
  var isNarrow = false
}

private struct SidebarRowFrame: ViewModifier {
  let height: CGFloat
  let look: SidebarRowLook
  let isHovering: Bool

  func body(content: Content) -> some View {
    content
      .font(LeftSidebarStyle.text)
      .foregroundStyle(NodStyle.body)
      .lineLimit(1)
      .padding(.horizontal, LeftSidebarStyle.inside)
      .frame(height: height)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(
        RoundedRectangle(cornerRadius: 7).fill(
          look.isOpen
            ? LeftSidebarStyle.Colors.open : isHovering ? LeftSidebarStyle.Colors.hover : .clear)
      )
      .overlay {
        if look.isMarked {
          RoundedRectangle(cornerRadius: 7)
            .strokeBorder(NodTokens.Palette.lineTyping, lineWidth: 1)
        }
      }
      .contentShape(Rectangle())
      .padding(.horizontal, LeftSidebarStyle.outside)
  }
}

extension View {
  fileprivate func sidebarRow(
    _ look: SidebarRowLook, isHovering: Bool, height: CGFloat = LeftSidebarStyle.row
  ) -> some View {
    modifier(SidebarRowFrame(height: height, look: look, isHovering: isHovering))
  }

  /// One element for VoiceOver, with the row's buttons as its actions.
  fileprivate func sidebarSpoken(
    _ words: String, isOpen: Bool, open: @escaping () -> Void
  ) -> some View {
    accessibilityElement(children: .ignore)
      .accessibilityLabel(words)
      .accessibilityAddTraits(isOpen ? [.isButton, .isSelected] : .isButton)
      .accessibilityAction(.default, open)
  }

  @ViewBuilder
  fileprivate func sidebarFold(_ isFolded: Bool?, toggle: @escaping () -> Void) -> some View {
    if let isFolded {
      accessibilityAction(named: isFolded ? "Unfold" : "Fold", toggle)
    } else {
      self
    }
  }
}

private struct NeedsYouWords: View {
  let isNarrow: Bool

  var body: some View {
    if !isNarrow {
      Text(CodeList.needsYou)
        .font(LeftSidebarStyle.small.weight(.semibold))
        .foregroundStyle(NodStyle.attentionInk)
        .fixedSize()
    }
  }
}

private struct FoldArrow: View {
  let isFolded: Bool
  let toggle: () -> Void

  var body: some View {
    Button(action: toggle) {
      Image(systemName: isFolded ? "chevron.right" : "chevron.down")
        .font(.system(size: 9, weight: .semibold))
        .foregroundStyle(NodStyle.secondary)
        .frame(width: 10, height: 24)
        .contentShape(Rectangle().inset(by: -5))
    }
    .buttonStyle(.plain)
    .focusable(false)
  }
}

// MARK: The top

struct SidebarTabsView: View {
  let tab: SidebarTab
  /// Something in this tab waits for a person.
  let waiting: Set<SidebarTab>
  let choose: (SidebarTab) -> Void

  var body: some View {
    HStack(spacing: 0) {
      ForEach(SidebarTab.allCases, id: \.self) { each in
        let isOpen = each == tab
        let asks = !isOpen && waiting.contains(each)
        Button {
          choose(each)
        } label: {
          HStack(spacing: 7) {
            Text(each.title).font(.system(size: 13, weight: isOpen ? .semibold : .regular))
            if asks { Circle().fill(NodStyle.attention).frame(width: 6, height: 6) }
          }
          .foregroundStyle(isOpen ? NodStyle.ink : NodStyle.secondary)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .background(
            RoundedRectangle(cornerRadius: 6)
              .fill(isOpen ? LeftSidebarStyle.Colors.tabOpen : .clear)
          )
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .accessibilityLabel(asks ? "\(each.title), something needs you" : each.title)
        .accessibilityAddTraits(isOpen ? .isSelected : [])
      }
    }
    .padding(2)
    .frame(height: 30)
    .background(RoundedRectangle(cornerRadius: 8).fill(LeftSidebarStyle.Colors.tabs))
    .padding(.horizontal, 10)
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Sidebar")
  }
}

/// New loop, New chat and Search.
struct SidebarCommandRow: View {
  let symbol: String
  let title: String
  let keys: String
  var look = SidebarRowLook()
  let action: () -> Void

  @State private var isHovering = false

  var body: some View {
    HStack(spacing: 10) {
      SidebarRowSymbol(symbol: symbol)
      Text(title)
      Spacer(minLength: 4)
      Text(keys).font(LeftSidebarStyle.small).foregroundStyle(LeftSidebarStyle.Colors.quiet)
    }
    .sidebarRow(look, isHovering: isHovering)
    .onHover { isHovering = $0 }
    .onTapGesture(perform: action)
    .sidebarSpoken(title, isOpen: look.isOpen, open: action)
  }
}

/// The type of a loop or a chat. A round dot at the other end of the row is its state.
struct LoopTypeSquare: View {
  let type: LoopType

  var body: some View {
    RoundedRectangle(cornerRadius: 2.5).fill(type.square).frame(width: 8, height: 8)
  }
}

struct SidebarRowSymbol: View {
  let symbol: String
  var tint = NodStyle.secondary

  var body: some View {
    Image(systemName: symbol)
      .font(.system(size: 13))
      .symbolRenderingMode(.monochrome)
      .foregroundStyle(tint)
      .frame(width: 16)
  }
}

struct SidebarGroupHeading<Trailing: View>: View {
  let title: String
  var isFolded: Bool?
  var toggle: () -> Void = {}
  @ViewBuilder var trailing: Trailing

  @State private var isHovering = false

  var body: some View {
    HStack(spacing: 4) {
      Text(title)
        .font(LeftSidebarStyle.small.weight(.medium))
        .foregroundStyle(NodStyle.muted)
      Spacer(minLength: 4)
      if let isFolded, isHovering || isFolded { FoldArrow(isFolded: isFolded, toggle: toggle) }
      trailing
    }
    .lineLimit(1)
    .frame(height: 28)
    .padding(.horizontal, LeftSidebarStyle.outside + LeftSidebarStyle.inside)
    .padding(.top, 12)
    .contentShape(Rectangle())
    .onHover { isHovering = $0 }
    .onTapGesture(perform: toggle)
    .accessibilityElement(children: .contain)
    .accessibilityLabel(title)
    .accessibilityAddTraits(.isHeader)
    .sidebarFold(isFolded, toggle: toggle)
  }
}

// MARK: Folders and loops

/// Compares only what it draws. The store is for what is done with it.
struct CodeFolderRow: View, Equatable {
  let folder: CodeList.Folder
  let look: SidebarRowLook
  let store: StoreOf<AppFeature>
  let deleteLoops: () -> Void
  let deleteFolder: () -> Void

  @State private var isHovering = false
  @State private var drop: SidebarDropMark?

  static func == (one: Self, other: Self) -> Bool {
    one.folder == other.folder && one.look == other.look
  }

  private func open() { store.send(.projectHeaderTapped(folder.path)) }
  private func toggle() { store.send(.sidebar(.folderToggled(folder.path))) }
  private func newLoop() { store.send(.sidebar(.newLoopTapped(in: folder.path))) }

  var body: some View {
    HStack(spacing: 10) {
      SidebarRowSymbol(symbol: folder.glyph, tint: folder.tint)
      Text(folder.name).frame(maxWidth: .infinity, alignment: .leading)
      SidebarHandover(path: folder.path, store: store)
      if folder.waitingMessages > 0 {
        Label("\(folder.waitingMessages)", systemImage: "envelope")
          .labelStyle(.titleAndIcon)
          .font(LeftSidebarStyle.small)
          .foregroundStyle(LeftSidebarStyle.Colors.quiet)
          .fixedSize()
      }
      if folder.needsYou {
        NeedsYouWords(isNarrow: look.isNarrow)
        SidebarDot(tone: .attention)
      } else if let note = folder.note(isNarrow: look.isNarrow) {
        Text(note).font(LeftSidebarStyle.small).foregroundStyle(LeftSidebarStyle.Colors.quiet)
          .fixedSize()
      } else if folder.isFolded {
        Text("\(folder.loopCount)").font(LeftSidebarStyle.small)
          .foregroundStyle(LeftSidebarStyle.Colors.quiet)
      }
      if isHovering {
        Button(action: newLoop) {
          Image(systemName: "plus").font(.system(size: 11, weight: .medium))
            .foregroundStyle(NodStyle.secondary)
            .frame(width: 16, height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(folder.awayReason != nil)
        .help(folder.awayReason ?? "New loop in \(folder.name)")
      }
      if folder.canFold, isHovering || folder.isFolded {
        FoldArrow(isFolded: folder.isFolded, toggle: toggle)
      }
    }
    .sidebarRow(look, isHovering: isHovering)
    .sidebarDropMark(drop)
    .help(folder.tip ?? "")
    .onHover { isHovering = $0 }
    .onTapGesture(perform: open)
    .sidebarSpoken(folder.spoken, isOpen: look.isOpen, open: open)
    .accessibilityAction(named: "New loop") { if folder.awayReason == nil { newLoop() } }
    .sidebarFold(folder.canFold ? folder.isFolded : nil, toggle: toggle)
    .onDrop(
      of: [.graphcodeLoop],
      delegate: SidebarDropDelegate(
        target: .folder(folder.path), row: nil, store: store, mark: $drop)
    )
    .contextMenu {
      if !folder.isGraph {
        SidebarFolderMenu(
          folder: folder, store: store, deleteLoops: deleteLoops, deleteFolder: deleteFolder)
      }
    }
  }
}

/// Apart from the row, so that a hand-over on its way draws only this.
private struct SidebarHandover: View {
  let path: String
  let store: StoreOf<AppFeature>

  var body: some View {
    HandoverMark(
      progress: store.handover.underWay[path], unseen: store.handover.unseen[path],
      chore: store.state.choreOnRow(path), callOff: store.handover.callOffs[path]
    ) { store.send(.handover(.progressTapped(path))) }
  }
}

struct CodeLoopRow: View, Equatable {
  let loop: CodeList.Loop
  let look: SidebarRowLook
  let store: StoreOf<AppFeature>

  @State private var isHovering = false
  @State private var drop: SidebarDropMark?

  static func == (one: Self, other: Self) -> Bool {
    one.loop == other.loop && one.look == other.look
  }

  private func open() {
    store.send(.projects(.element(id: loop.path, action: .nodeTapped(loop.id))))
  }

  private func toggle() { store.send(.sidebar(.loopToggled(loop.id))) }

  var body: some View {
    HStack(spacing: 9) {
      LoopTypeSquare(type: loop.type)
      Text(loop.title).frame(maxWidth: .infinity, alignment: .leading)
      if let watching = loop.watching {
        Image(systemName: MailroomWatchPresentation.symbolName)
          .font(.system(size: 11))
          .foregroundStyle(LeftSidebarStyle.Colors.quiet)
          .help(watching)
      }
      switch loop.ending {
      case .needsYou: NeedsYouWords(isNarrow: look.isNarrow)
      case .word(let words), .age(let words):
        if !look.isNarrow {
          Text(words).font(LeftSidebarStyle.small)
            .foregroundStyle(LeftSidebarStyle.Colors.quiet)
            .monospacedDigit()
            .fixedSize()
        }
      }
      SidebarDot(tone: loop.tone)
      ZStack {
        if loop.hasChildren { FoldArrow(isFolded: loop.isFolded, toggle: toggle) }
      }
      .frame(width: 12)
    }
    .padding(.leading, 4 + CGFloat(loop.depth) * LeftSidebarStyle.indent)
    .sidebarRow(look, isHovering: isHovering, height: LeftSidebarStyle.loop)
    .sidebarDropMark(drop)
    .help(loop.tip)
    .onHover { isHovering = $0 }
    .onTapGesture(perform: open)
    .sidebarSpoken(loop.spoken, isOpen: look.isOpen, open: open)
    .sidebarFold(loop.hasChildren ? loop.isFolded : nil, toggle: toggle)
    .onDrag {
      guard let graph = store.projects[id: loop.path]?.graph, let node = graph.nodes[id: loop.id]
      else { return NSItemProvider() }
      return LoopDragProvider.make(for: node, in: graph)
    }
    .onDrop(
      of: [.graphcodeLoop],
      delegate: SidebarDropDelegate(
        target: .loop(loop.id, in: loop.path), row: loop, store: store, mark: $drop)
    )
    .contextMenu {
      HostMenu(reason: loop.awayReason) { SidebarLoopMenu(loop: loop, store: store) }
    }
  }
}

// MARK: Chats

struct ChatRow: View, Equatable {
  let chat: SidebarChats.Chat
  let look: SidebarRowLook
  let store: StoreOf<AppFeature>

  @State private var isHovering = false
  @State private var drop: SidebarDropMark?

  static func == (one: Self, other: Self) -> Bool {
    one.chat == other.chat && one.look == other.look
  }

  private func open() { store.send(.quickChatTapped(chat.id)) }

  var body: some View {
    HStack(spacing: 9) {
      LoopTypeSquare(type: chat.type)
      Text(chat.title).frame(maxWidth: .infinity, alignment: .leading)
      if let agent = chat.terminalAgent {
        Image(systemName: "apple.terminal")
          .font(.system(size: 12))
          .foregroundStyle(LeftSidebarStyle.Colors.quiet)
          .help("In a terminal, with \(agent)")
      }
      if isHovering {
        Menu {
          SidebarChatMenu(chat: chat, store: store)
        } label: {
          Image(systemName: "ellipsis").foregroundStyle(NodStyle.secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 18)
        .focusable(false)
        .help(chat.isPinned ? "Unpin, rename or delete" : "Pin, rename or delete")
      }
      if chat.needsYou {
        HStack(spacing: 7) {
          NeedsYouWords(isNarrow: look.isNarrow)
          SidebarDot(tone: .attention)
        }
      } else if chat.isWriting {
        SidebarDot(tone: .working)
      }
    }
    .sidebarRow(look, isHovering: isHovering)
    .help(chat.tip)
    .onHover { isHovering = $0 }
    .onTapGesture(perform: open)
    .sidebarSpoken(chat.spoken, isOpen: look.isOpen, open: open)
    .accessibilityAction(named: chat.isPinned ? "Unpin" : "Pin") {
      store.send(.sidebar(.pinToggled(chat.id)))
    }
    .sidebarDropMark(drop)
    .onDrag { ChatDrag.begin(chat.id) }
    .onDrop(
      of: [.graphcodeLoop],
      delegate: ChatDropDelegate(chat: chat, store: store, mark: $drop)
    )
    .contextMenu { SidebarChatMenu(chat: chat, store: store) }
  }
}
