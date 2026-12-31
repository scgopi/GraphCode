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
    case .loop: return "Loop"
    case .helper: return "Helper"
    }
  }

  var symbol: String {
    switch self {
    case .files: return "folder"
    case .browser: return "globe"
    case .terminal: return "terminal"
    case .diff: return "plus.forwardslash.minus"
    case .chat: return "bubble.left"
    case .loop: return "point.3.connected.trianglepath.dotted"
    case .helper: return "person.2"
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
    case .loop: return "L"
    case .helper: return ""
    }
  }
}

/// The tabs beside a Nod chat. The terminal comes from the workspace, which knows how one of
/// its surfaces is built.
struct SidePanelView<Terminal: View, Loop: View>: View {
  @Bindable var store: StoreOf<LoopWorkspaceFeature>
  var coversChat = false
  @ViewBuilder let terminal: (SurfaceRef) -> Terminal
  @ViewBuilder let loop: () -> Loop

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
    .overlay(alignment: .top) {
      Rectangle().fill(NodStyle.secondary).frame(height: 2)
        .opacity(store.isSideFocused ? 1 : 0)
    }
  }

  private var strip: some View {
    SidePanelStrip(
      side: side, title: title,
      isBusy: { store.sideChats[id: $0.id]?.transcript.isRunning == true },
      coversChat: coversChat, onOpen: open,
      onReopen: { store.send(.side(.closedChatOpened($0))) }, send: { store.send(.side($0)) })
  }

  private func open(_ kind: SidePanelTab.Kind) { store.send(.side(.opened(kind))) }

  private func title(_ tab: SidePanelTab) -> String {
    switch tab.kind {
    case .chat: return store.sideChats[id: tab.id]?.sideTitle ?? tab.title ?? tab.kind.name
    case .browser:
      return tab.title ?? tab.url.flatMap { URL(string: $0)?.host() } ?? tab.kind.name
    case .helper: return tab.title ?? tab.kind.name
    case .terminal, .diff, .files, .loop: return tab.kind.name
    }
  }

  @ViewBuilder
  private func content(_ tab: SidePanelTab) -> some View {
    switch tab.kind {
    case .terminal:
      VStack(spacing: 0) {
        terminal(SurfaceRef(id: tab.id, launchesClaudeCode: false))
        SideTerminalFoot(folder: (store.workingDirectory as NSString).lastPathComponent) {
          let output = TerminalSurfaceStore.shared.shownText(of: tab.id)
          if let text = output.flatMap(SideTerminalFoot.message) { fileActions.addToMessage(text) }
        }
      }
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
        SideFilesView(
          store: files, actions: fileActions, onQuote: { store.send(.side(.fileQuoted($0))) },
          livePage: livePage
        )
        .simultaneousGesture(TapGesture().onEnded { store.send(.side(.focused)) })
      } else {
        Color.clear.onAppear { store.send(.side(.opened(.files))) }
      }
    case .chat:
      NodSideChatPane(store: store, tab: tab)
    case .loop:
      loop().simultaneousGesture(TapGesture().onEnded { store.send(.side(.focused)) })
    case .helper:
      SideHelperView(helper: tab.url.flatMap { store.nodChat?.transcript.helper(id: $0) })
        .environment(\.nodContentActions, fileActions)
        .simultaneousGesture(TapGesture().onEnded { store.send(.side(.focused)) })
    }
  }

  private var fileActions: NodContentActions {
    let links = NodLinkHandler()
    links.facts = store.sideFiles?.facts ?? NodFileFacts()
    links.show = { store.send(.side(.linkOpened($0))) }
    let add = { (text: String) in
      let draft = store.state.frontChat?.draft ?? ""
      store.send(
        store.state.toFrontChat(.draftChanged(draft.isEmpty ? text : "\(draft)\n\n\(text)")))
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
      attach: { store.send(store.state.toFrontChat(.attachmentAdded(NodAttachment(file: $0)))) })
  }

  private func sessionName(_ id: UUID) -> String? {
    if id == store.node.id || side.tabs.contains(where: { $0.id == id })
      || store.layout.tabs.contains(where: { $0.surfaces.contains { $0.id == id } })
    {
      return "this loop"
    }
    return store.graph.nodes[id: id]?.title
  }

  private var pagePictures: URL {
    NodRuntimeLocator.stateDirectory(forNodeID: store.node.id)
      .appendingPathComponent("pages", isDirectory: true)
  }

  private func livePage(_ id: UUID, _ path: String) -> SideBrowserView {
    let page = SideBrowserStore.shared.page(for: id, file: path, pictures: pagePictures)
    page.onWebLink = { store.send(.side(.linkOpened(.page($0)))) }
    page.onPicked = { store.send(.side(.elementPicked($0))) }
    return SideBrowserView(
      page: page, suggestions: [], onFocused: { store.send(.side(.focused)) },
      onSource: { store.send(.sideFiles(.pageClosed)) })
  }

  private func browser(_ tab: SidePanelTab) -> some View {
    let page = SideBrowserStore.shared.page(
      for: tab.id, projectPath: store.projectPath, url: tab.url,
      pictures: pagePictures)
    return SideBrowserView(
      page: page, suggestions: store.localServers, sessionName: sessionName,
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

/// What the panel can open. One letter each while it is up as a menu.
struct SidePanelMenu: View {
  let closedChats: [SidePanelTab]
  let listensForKeys: Bool
  let onOpen: (SidePanelTab.Kind) -> Void
  let onReopen: (UUID) -> Void

  @State private var monitor: Any?
  @State private var chosen = 0

  static let kinds: [SidePanelTab.Kind] = [.browser, .terminal, .diff, .chat, .files, .loop]

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      ForEach(Array(Self.kinds.enumerated()), id: \.element) { index, kind in
        SidePanelMenuRow(
          symbol: kind.symbol, title: kind.name, key: listensForKeys ? kind.key : nil,
          isChosen: listensForKeys && index == chosen
        ) { onOpen(kind) }
      }
      if !closedChats.isEmpty {
        Divider().padding(.vertical, 4)
        Text("Closed side chats")
          .font(.system(size: 12)).foregroundStyle(NodStyle.muted).padding(.horizontal, 8)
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
        let typed = event.charactersIgnoringModifiers?.uppercased()
      else { return event }
      switch event.specialKey {
      case .upArrow: chosen = max(chosen - 1, 0)
      case .downArrow: chosen = min(chosen + 1, Self.kinds.count - 1)
      case .carriageReturn, .enter: onOpen(Self.kinds[chosen])
      default:
        guard let kind = Self.kinds.first(where: { $0.key == typed }) else { return event }
        onOpen(kind)
      }
      return nil
    }
  }
}

private struct SidePanelMenuRow: View {
  let symbol: String
  let title: String
  let key: String?
  var isChosen = false
  let action: () -> Void

  @State private var isHovering = false

  var body: some View {
    Button(action: action) {
      HStack(spacing: 10) {
        Image(systemName: symbol).frame(width: 18)
          .foregroundStyle(isChosen ? NodStyle.body : NodStyle.secondary)
        Text(title).foregroundStyle(NodStyle.ink).lineLimit(1)
        Spacer(minLength: 8)
        if let key {
          Text(key).font(.system(size: 12, design: .monospaced))
            .foregroundStyle(isChosen ? NodStyle.body : NodStyle.muted)
        }
      }
      .font(.system(size: 13))
      .padding(.horizontal, 8)
      .frame(height: 30)
      .background(
        RoundedRectangle(cornerRadius: 6)
          .fill(
            isChosen
              ? NodTokens.Palette.surfaceSelected
              : isHovering ? NodTokens.Palette.surfaceControl : .clear)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { isHovering = $0 }
  }
}
