import AppKit
import ComposableArchitecture
import GraphcodeKit
import SwiftUI

extension SidePanelTab.Kind {
  var name: String {
    switch self {
    case .files: return "Files"
    case .browser: return "Browser"
    case .terminal: return "Terminal"
    case .diff: return "Diff"
    case .chat: return "Side chat"
    }
  }

  var symbol: String {
    switch self {
    case .files: return "folder"
    case .browser: return "globe"
    case .terminal: return "terminal"
    case .diff: return "plus.forwardslash.minus"
    case .chat: return "bubble.left.and.bubble.right"
    }
  }

  /// Works while the menu is open, on its own.
  var key: String {
    switch self {
    case .files: return "F"
    case .browser: return "B"
    case .terminal: return "T"
    case .diff: return "D"
    case .chat: return "S"
    }
  }
}

/// The tabs beside a Nod chat. The terminal comes from the workspace, which knows how one of
/// its surfaces is built.
struct SidePanelView<Terminal: View>: View {
  @Bindable var store: StoreOf<LoopWorkspaceFeature>
  @ViewBuilder let terminal: (SurfaceRef) -> Terminal

  @State private var isMenuOpen = false

  private var side: SidePanel { store.layout.side }

  var body: some View {
    VStack(spacing: 0) {
      strip
      Rectangle().fill(NodStyle.hairline).frame(height: 1)
      if let tab = side.selectedTab {
        content(tab).id(tab.id)
      } else {
        SidePanelMenu(closedChats: side.closedChats, listensForKeys: false, onOpen: open) {
          store.send(.side(.closedChatOpened($0)))
        }
        .frame(width: 240)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
    .background(NodStyle.paneBackground)
  }

  private var strip: some View {
    HStack(spacing: 4) {
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 4) {
          ForEach(side.tabs) { tab in
            SidePanelTabPill(
              tab: tab, title: title(tab), isSelected: tab.id == side.selectedTab?.id,
              isBusy: store.sideChats[id: tab.id]?.transcript.isRunning == true,
              onSelect: { store.send(.side(.tabSelected(tab.id))) },
              onClose: { store.send(.side(.tabClosed(tab.id))) })
          }
        }
      }
      GlossyIconButton(systemImage: "plus", help: "Open a tab") { isMenuOpen = true }
        .popover(isPresented: $isMenuOpen, arrowEdge: .bottom) {
          SidePanelMenu(closedChats: side.closedChats, listensForKeys: true) { kind in
            isMenuOpen = false
            open(kind)
          } onReopen: { id in
            isMenuOpen = false
            store.send(.side(.closedChatOpened(id)))
          }
          .frame(width: 220)
          .padding(6)
        }
      GlossyIconButton(systemImage: "sidebar.right", help: "Hide side panel") {
        store.send(.side(.toggled))
      }
    }
    .padding(.horizontal, 8)
    .padding(.vertical, 6)
  }

  private func open(_ kind: SidePanelTab.Kind) { store.send(.side(.opened(kind))) }

  private func title(_ tab: SidePanelTab) -> String {
    switch tab.kind {
    case .chat: return store.sideChats[id: tab.id]?.sideTitle ?? tab.title ?? tab.kind.name
    case .browser:
      return tab.title ?? tab.url.flatMap { URL(string: $0)?.host() } ?? tab.kind.name
    case .terminal, .diff, .files: return tab.kind.name
    }
  }

  @ViewBuilder
  private func content(_ tab: SidePanelTab) -> some View {
    switch tab.kind {
    case .terminal:
      terminal(SurfaceRef(id: tab.id, launchesClaudeCode: false))
    case .browser:
      browser(tab)
    case .diff:
      if let diff = store.scope(state: \.sideDiff, action: \.sideDiff) {
        SideDiffView(store: diff)
          .simultaneousGesture(TapGesture().onEnded { store.send(.side(.focused)) })
      } else {
        Color.clear.onAppear { store.send(.side(.opened(.diff))) }
      }
    case .files:
      if let files = store.scope(state: \.sideFiles, action: \.sideFiles) {
        SideFilesView(store: files, actions: fileActions) { store.send(.side(.fileQuoted($0))) }
          .simultaneousGesture(TapGesture().onEnded { store.send(.side(.focused)) })
      } else {
        Color.clear.onAppear { store.send(.side(.opened(.files))) }
      }
    case .chat:
      NodSideChatPane(store: store, tab: tab)
    }
  }

  private var fileActions: NodContentActions {
    let links = NodLinkHandler()
    links.facts = store.sideFiles?.facts ?? NodFileFacts()
    links.show = { store.send(.side(.linkOpened($0))) }
    let add = { (text: String) in
      let draft = store.nodChat?.draft ?? ""
      store.send(.nodChat(.draftChanged(draft.isEmpty ? text : "\(draft)\n\n\(text)")))
    }
    links.addToMessage = add
    links.showPicture = {
      if case .file(let path) = $0.source {
        store.send(.side(.linkOpened(.file(path: path, lines: nil, section: nil))))
      }
    }
    return NodContentActions(
      links: links, addToMessage: add,
      showPicture: { picture, _ in links.showPicture(picture) },
      attach: { store.send(.nodChat(.attachmentAdded(NodAttachment(file: $0)))) })
  }

  private func browser(_ tab: SidePanelTab) -> some View {
    let page = SideBrowserStore.shared.page(
      for: tab.id, projectPath: store.projectPath, url: tab.url,
      pictures: NodRuntimeLocator.stateDirectory(forNodeID: store.node.id)
        .appendingPathComponent("pages", isDirectory: true))
    return SideBrowserView(
      page: page, suggestions: store.localServers,
      onFocused: { store.send(.side(.focused)) }
    )
    .onAppear {
      page.onMoved = { url, title in
        store.send(
          .side(.browserMoved(tab.id, url: SideBrowserAddress.storable(url), title: title)))
      }
      page.onPicked = { store.send(.side(.elementPicked($0))) }
    }
  }
}

private struct SidePanelTabPill: View {
  let tab: SidePanelTab
  let title: String
  let isSelected: Bool
  let isBusy: Bool
  let onSelect: () -> Void
  let onClose: () -> Void

  @State private var isHovering = false

  var body: some View {
    HStack(spacing: 6) {
      Button(action: onSelect) {
        HStack(spacing: 6) {
          if isBusy {
            ProgressView().controlSize(.mini)
          } else {
            Image(systemName: tab.kind.symbol).font(.system(size: 10))
          }
          Text(title).lineLimit(1)
        }
        .frame(maxWidth: 140)
        .fixedSize(horizontal: true, vertical: false)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityAddTraits(isSelected ? .isSelected : [])
      Button(action: onClose) {
        Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
      }
      .buttonStyle(.plain)
      .opacity(isHovering || isSelected ? 0.7 : 0)
      .help("Close tab")
      .accessibilityLabel("Close \(title)")
    }
    .font(.system(size: 11.5, weight: isSelected ? .medium : .regular))
    .foregroundStyle(isSelected ? NodStyle.ink : NodStyle.muted)
    .padding(.horizontal, 9)
    .frame(height: 24)
    .background(
      RoundedRectangle(cornerRadius: 6)
        .fill(isSelected ? Theme.tabSelectedBackground : .clear)
    )
    .onHover { isHovering = $0 }
  }
}

/// What the panel can open. One letter each while it is up as a menu.
struct SidePanelMenu: View {
  let closedChats: [SidePanelTab]
  let listensForKeys: Bool
  let onOpen: (SidePanelTab.Kind) -> Void
  let onReopen: (UUID) -> Void

  @State private var monitor: Any?

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      ForEach(SidePanelTab.Kind.allCases, id: \.self) { kind in
        SidePanelMenuRow(
          symbol: kind.symbol, title: kind.name, key: listensForKeys ? kind.key : nil
        ) { onOpen(kind) }
      }
      if !closedChats.isEmpty {
        Divider().padding(.vertical, 4)
        Text("Closed side chats")
          .font(.system(size: 10.5)).foregroundStyle(NodStyle.muted).padding(.horizontal, 8)
        ForEach(closedChats.prefix(5)) { chat in
          SidePanelMenuRow(
            symbol: "clock.arrow.circlepath", title: chat.title ?? "Side chat", key: nil
          ) { onReopen(chat.id) }
        }
      }
    }
    .onAppear(perform: listen)
    .onDisappear {
      if let monitor { NSEvent.removeMonitor(monitor) }
      monitor = nil
    }
  }

  /// A terminal can hold the keyboard while the menu is up, so the letters are read before
  /// any view gets them.
  private func listen() {
    guard listensForKeys, monitor == nil else { return }
    monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
      guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
        let typed = event.charactersIgnoringModifiers?.uppercased(),
        let kind = SidePanelTab.Kind.allCases.first(where: { $0.key == typed })
      else { return event }
      onOpen(kind)
      return nil
    }
  }
}

private struct SidePanelMenuRow: View {
  let symbol: String
  let title: String
  let key: String?
  let action: () -> Void

  @State private var isHovering = false

  var body: some View {
    Button(action: action) {
      HStack(spacing: 10) {
        Image(systemName: symbol).frame(width: 18).foregroundStyle(NodStyle.secondary)
        Text(title).foregroundStyle(NodStyle.ink).lineLimit(1)
        Spacer(minLength: 8)
        if let key {
          Text(key).font(.system(size: 11, design: .monospaced)).foregroundStyle(NodStyle.muted)
        }
      }
      .font(.system(size: 13))
      .padding(.horizontal, 8)
      .frame(height: 30)
      .background(
        RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(isHovering ? 0.08 : 0))
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { isHovering = $0 }
  }
}
