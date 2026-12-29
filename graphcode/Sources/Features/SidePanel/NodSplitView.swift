import ComposableArchitecture
import GraphcodeKit
import SwiftUI

/// The main chat with a side chat in its other half.
struct NodSplitView<Main: View>: View {
  /// Under this there is room for one chat at a time.
  static var narrowBelow: CGFloat { 760 }

  let store: StoreOf<LoopWorkspaceFeature>
  @ViewBuilder let main: Main

  @State private var width: CGFloat = 0
  @State private var dragOffset: CGFloat?
  @State private var dragStart: CGFloat = 0

  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var isNarrow: Bool { width < Self.narrowBelow }

  private var offset: CGFloat {
    Self.clamped(dragOffset ?? store.layout.side.splitOffset.map { CGFloat($0) } ?? 0, in: width)
  }

  static func clamped(_ offset: CGFloat, in width: CGFloat) -> CGFloat {
    let most = max(width / 2 - NodTokens.Width.minimumPane, 0)
    return min(max(offset, -most), most)
  }

  var body: some View {
    let chat = store.splitChat
    HStack(spacing: 0) {
      if !(isNarrow && chat != nil && store.isSideFocused) {
        VStack(spacing: 0) {
          if chat != nil {
            NodSplitHeader(
              title: "Main chat", isFocused: !store.isSideFocused, hint: "⌘[ to type here",
              onFocus: { store.send(.focusPreviousPane) })
          }
          main
        }
        .frame(width: chat == nil || isNarrow ? nil : max(width / 2 - offset, 0))
      }
      if let chat, !isNarrow || store.isSideFocused {
        if !isNarrow { divider }
        side(chat)
          .id(chat.id)
          .transition(reduceMotion ? .identity : .move(edge: .trailing))
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .clipped()
    .animation(reduceMotion ? nil : .easeOut(duration: NodTokens.Motion.pane), value: chat?.id)
    .onGeometryChange(for: CGFloat.self) {
      $0.size.width
    } action: {
      width = $0
    }
    .background { if chat != nil, !isNarrow { keys } }
  }

  private func side(_ chat: SidePanelTab) -> some View {
    VStack(spacing: 0) {
      NodSplitHeader(
        title: "Side chat", isFocused: store.isSideFocused, hint: "⌘] to type here",
        others: store.layout.side.closedChats,
        onFocus: { store.send(.focusNextPane) },
        onNew: { store.send(.side(.newChatOpened)) },
        onOpen: { store.send(.side(.closedChatOpened($0))) },
        onBack: isNarrow ? { store.send(.focusPreviousPane) } : nil,
        onClose: { store.send(.side(.tabClosed(chat.id))) })
      NodSideChatPane(store: store, tab: chat)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(NodStyle.paneBackground)
  }

  // MARK: The edge between them

  private var divider: some View {
    NodDivider(
      help: "Half and half\nDrag, or use ⌃⌘← and ⌃⌘→.\nDouble-click to return to half.",
      onDrag: { translation, isDone in
        if dragOffset == nil { dragStart = offset }
        dragOffset = Self.clamped(dragStart - translation, in: width)
        guard isDone else { return }
        store.send(.side(.splitMoved(dragOffset.map { Double($0) })))
        dragOffset = nil
      },
      onReset: { store.send(.side(.splitMoved(nil))) })
  }

  private var keys: some View {
    Group {
      Button("") { move(40) }.keyboardShortcut(.leftArrow, modifiers: [.command, .control])
      Button("") { move(-40) }.keyboardShortcut(.rightArrow, modifiers: [.command, .control])
    }
    .frame(width: 0, height: 0)
    .opacity(0)
    .accessibilityHidden(true)
  }

  private func move(_ points: CGFloat) {
    store.send(.side(.splitMoved(Double(Self.clamped(offset + points, in: width)))))
  }
}

/// A side chat, in its half of the workspace, in a tab of the panel or in a tab of its own.
struct NodSideChatPane: View {
  let store: StoreOf<LoopWorkspaceFeature>
  let tab: SidePanelTab
  /// Set in a tab of its own. Otherwise the keyboard is here when it is in the side panel.
  var ownFocus: NodPaneFocus?

  var body: some View {
    Group {
      if let chat = store.scope(
        state: \.sideChats[id: tab.id], action: \.sideChats[id: tab.id])
      {
        NodChatPaneView(store: chat, projectName: store.projectName)
          .environment(
            \.nodPaneFocus,
            ownFocus
              ?? NodPaneFocus(
                isActive: store.isSideFocused, isSplit: store.splitChat != nil,
                request: store.chatFocusRequests,
                onFocused: { if !store.isSideFocused { store.send(.side(.focused)) } }))
      } else {
        NodStyle.paneBackground
      }
    }
    .onAppear { store.send(.side(.chatAppeared(tab.id))) }
  }
}

/// Which chat this is and whether the keyboard is in it.
struct NodSplitHeader: View {
  let title: String
  let isFocused: Bool
  let hint: String
  var others: [SidePanelTab]?
  let onFocus: () -> Void
  var onNew: () -> Void = {}
  var onOpen: (UUID) -> Void = { _ in }
  var onBack: (() -> Void)?
  var onClose: (() -> Void)?

  @State private var isMenuOpen = false

  var body: some View {
    HStack(spacing: 10) {
      if let onBack {
        Button(action: onBack) {
          HStack(spacing: 4) {
            Image(systemName: "chevron.left")
            Text("Back")
          }
        }
        .buttonStyle(NodLinkButtonStyle())
        .help("Back to the main chat")
      }
      if let others {
        Button {
          isMenuOpen = true
        } label: {
          HStack(spacing: 5) {
            name
            Image(systemName: "chevron.down").font(.system(size: 9)).foregroundStyle(NodStyle.muted)
          }
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Other side chats")
        .popover(isPresented: $isMenuOpen, arrowEdge: .bottom) {
          NodSideChatMenu(chats: others) {
            isMenuOpen = false
            onNew()
          } onOpen: { id in
            isMenuOpen = false
            onOpen(id)
          }
        }
      } else {
        name
      }
      if isFocused {
        HStack(spacing: 6) {
          Image(systemName: "keyboard").font(.system(size: 11))
          Text("Typing here")
        }
        .foregroundStyle(NodStyle.secondary)
      } else {
        Button(action: onFocus) { Text(hint).foregroundStyle(NodStyle.muted) }.buttonStyle(.plain)
      }
      Spacer(minLength: 4)
      if let onClose {
        Button(action: onClose) {
          Image(systemName: "xmark").font(.system(size: 11)).frame(width: 26, height: 26)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(NodStyle.secondary)
        .help("Close side chat (⌘W). It is kept.")
        .accessibilityLabel("Close side chat")
      }
    }
    .font(.system(size: 12.5))
    .lineLimit(1)
    .padding(.leading, 28)
    .padding(.trailing, 10)
    .frame(height: 34)
    .background(NodStyle.paneBackground)
    .overlay(alignment: .top) {
      if isFocused { Rectangle().fill(NodStyle.secondary).frame(height: 2) }
    }
  }

  private var name: some View {
    Text(title).fontWeight(.semibold)
      .foregroundStyle(isFocused ? NodStyle.ink : NodStyle.secondary)
  }
}

struct NodSideChatMenu: View {
  let chats: [SidePanelTab]
  let onNew: () -> Void
  let onOpen: (UUID) -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      NodSideChatMenuRow(symbol: "plus", title: "New side chat", detail: "⇧⌘D", action: onNew)
      if !chats.isEmpty {
        Rectangle().fill(NodTokens.Palette.lineStrong).frame(height: 1)
          .padding(.vertical, 6).padding(.horizontal, 9)
        ForEach(chats.prefix(8)) { chat in
          NodSideChatMenuRow(
            symbol: "bubble.left", title: chat.title ?? "Side chat",
            detail: chat.usedAt.map { Self.moment($0) } ?? ""
          ) { onOpen(chat.id) }
        }
      }
    }
    .padding(6)
    .frame(width: 340)
    .background(NodTokens.Palette.surfaceMenu)
  }

  static func moment(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
    if calendar.isDate(date, inSameDayAs: now) {
      return date.formatted(date: .omitted, time: .shortened)
    }
    let yesterday = calendar.date(byAdding: .day, value: -1, to: now) ?? now
    if calendar.isDate(date, inSameDayAs: yesterday) { return "Yesterday" }
    return date.formatted(.dateTime.day().month(.abbreviated))
  }
}

struct NodSideChatMenuRow: View {
  let symbol: String
  let title: String
  let detail: String
  let action: () -> Void

  @State private var isHovering = false

  var body: some View {
    Button(action: action) {
      HStack(spacing: 10) {
        Image(systemName: symbol).font(.system(size: 12)).frame(width: 16)
          .foregroundStyle(isHovering ? NodStyle.ink : NodStyle.secondary)
        Text(title).lineLimit(1).foregroundStyle(NodStyle.ink)
        Spacer(minLength: 8)
        Text(detail).font(.system(size: 12))
          .foregroundStyle(isHovering ? NodStyle.body : NodStyle.muted)
      }
      .font(.system(size: 13))
      .padding(.horizontal, 9)
      .frame(height: 30)
      .background(
        RoundedRectangle(cornerRadius: 6)
          .fill(isHovering ? NodTokens.Palette.surfaceSelected : .clear)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { isHovering = $0 }
  }
}

/// A one-point edge with a handle that lights up under the pointer.
struct NodDivider: View {
  let help: String
  let onDrag: (_ translation: CGFloat, _ isDone: Bool) -> Void
  let onReset: () -> Void

  @State private var isHovering = false
  @State private var isDragging = false

  private var isLit: Bool { isHovering || isDragging }

  var body: some View {
    Rectangle()
      .fill(isLit ? NodStyle.secondary : NodStyle.hairline)
      .frame(width: 1)
      .overlay {
        RoundedRectangle(cornerRadius: 4)
          .fill(isLit ? NodStyle.ink : NodTokens.Palette.lineStrong)
          .frame(width: 7, height: 40)
      }
      .overlay {
        Rectangle().fill(.clear).frame(width: 11)
          .contentShape(Rectangle())
          .pointerStyle(.columnResize)
          .onHover { isHovering = $0 }
          .help(help)
          .onTapGesture(count: 2, perform: onReset)
          .gesture(
            // Global, because the handle moves with the edge it drags.
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
              .onChanged {
                isDragging = true
                onDrag($0.translation.width, false)
              }
              .onEnded {
                isDragging = false
                onDrag($0.translation.width, true)
              })
      }
      .zIndex(1)
      .accessibilityLabel("Resize")
  }
}
