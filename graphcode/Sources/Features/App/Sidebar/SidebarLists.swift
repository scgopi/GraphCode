import ComposableArchitecture
import GraphcodeKit
import SwiftUI

/// The keys of a list, while the list itself has the keyboard. They only move the mark: what it
/// is at opens with Return.
private struct SidebarKeys: ViewModifier {
  let items: [SidebarItem]
  @Binding var marked: SidebarItem?
  @FocusState.Binding var hasKeyboard: Bool
  let scroll: (SidebarItem) -> Void
  let open: (SidebarItem) -> Void
  /// Opens or folds what the mark is at, and says whether there was anything to do.
  var fold: (SidebarItem, _ folds: Bool) -> Void = { _, _ in }

  func body(content: Content) -> some View {
    content
      .focusable(interactions: .edit)
      .focused($hasKeyboard)
      .focusEffectDisabled()
      .onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) { press in
        guard press.modifiers.isDisjoint(with: [.command, .option, .control]) else {
          return .ignored
        }
        marked = SidebarMark.next(after: marked, in: items, by: press.key == .upArrow ? -1 : 1)
        marked.map(scroll)
        return .handled
      }
      .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
        guard press.modifiers.isDisjoint(with: [.command, .option, .control]), let marked else {
          return .ignored
        }
        fold(marked, press.key == .leftArrow)
        return .handled
      }
      .onKeyPress(.return) {
        guard let marked else { return .ignored }
        open(marked)
        return .handled
      }
  }
}

enum SidebarMark {
  static func next(after marked: SidebarItem?, in items: [SidebarItem], by step: Int)
    -> SidebarItem?
  {
    guard let marked, let place = items.firstIndex(of: marked) else {
      return step > 0 ? items.first : items.last
    }
    return items[min(max(place + step, 0), items.count - 1)]
  }

  /// The row a left arrow goes up to from a loop that has nothing to fold.
  static func above(_ loop: CodeList.Loop, in folder: CodeList.Folder) -> SidebarItem {
    guard let place = folder.loops.firstIndex(where: { $0.id == loop.id }),
      let parent = folder.loops[..<place].last(where: { $0.depth < loop.depth })
    else { return .folder(folder.path) }
    return .loop(parent.id, in: folder.path)
  }
}

struct CodeListView: View {
  let store: StoreOf<AppFeature>
  let offersCodespaces: Bool
  let isNarrow: Bool
  let deleteLoops: (String) -> Void
  let deleteFolder: (String) -> Void

  @State private var now = Date()
  @State private var marked: SidebarItem?
  @FocusState private var hasKeyboard: Bool

  private var opened: SidebarItem? {
    switch AppSidebar.Place(store.state) {
    case .folder(let path): .folder(path)
    case .loop(let id, let path): .loop(id, in: path)
    case .chat, .chats, nil: nil
    }
  }

  var body: some View {
    let list = CodeList(
      projects: store.projects, attention: store.attentionItems, folds: store.sidebar.folds,
      now: now)
    let opened = opened
    ScrollViewReader { reader in
      ScrollView {
        LazyVStack(spacing: 0, pinnedViews: .sectionHeaders) {
          SidebarCommandRow(
            symbol: "plus", title: "New loop", keys: "⇧⌘N", look: look(.new, nil)
          ) { store.send(.sidebar(.newTapped)) }
          .id(SidebarItem.new)
          SidebarCommandRow(
            symbol: "magnifyingglass", title: "Search", keys: "⌘K", look: look(.search, nil)
          ) { store.send(.jumpPaletteRequested) }
          .id(SidebarItem.search)
          if let graph = list.graph { rows(graph, opened) }
          Section {
            projects(list, opened)
            otherComputers(list, opened)
            SidebarWithoutRows(store: store)
          } header: {
            SidebarGroupHeading(
              title: CodeList.Group.projects.title,
              isFolded: list.projects.isEmpty ? nil : list.foldedGroups.contains(.projects),
              toggle: { store.send(.sidebar(.groupToggled(.projects))) },
              trailing: { AddFolderButton(store: store, offersCodespaces: offersCodespaces) }
            )
            .background(LeftSidebarStyle.Colors.ground)
          }
        }
        .padding(.bottom, 12)
      }
      .modifier(
        SidebarKeys(
          items: list.items, marked: $marked, hasKeyboard: $hasKeyboard,
          scroll: { reader.scrollTo($0) }, open: open, fold: { fold($0, $1, in: list) }))
    }
    .onReceive(CanvasClock.tick) { now = $0 }
  }

  private func look(_ item: SidebarItem, _ opened: SidebarItem?) -> SidebarRowLook {
    SidebarRowLook(
      isOpen: item == opened, isMarked: hasKeyboard && item == marked, isNarrow: isNarrow)
  }

  @ViewBuilder
  private func projects(_ list: CodeList, _ opened: SidebarItem?) -> some View {
    if list.projects.isEmpty, list.otherComputers.isEmpty {
      VStack(alignment: .leading, spacing: 12) {
        Text("Loops work in a folder. Add one to start.")
          .font(LeftSidebarStyle.text)
          .lineSpacing(4)
          .foregroundStyle(NodStyle.secondary)
          .fixedSize(horizontal: false, vertical: true)
        AddFolderButton(store: store, offersCodespaces: offersCodespaces, isLarge: true)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(EdgeInsets(top: 8, leading: 18, bottom: 0, trailing: 18))
    } else if !list.foldedGroups.contains(.projects) {
      ForEach(list.projects) { rows($0, opened) }
    }
  }

  @ViewBuilder
  private func otherComputers(_ list: CodeList, _ opened: SidebarItem?) -> some View {
    if !list.otherComputers.isEmpty {
      let isFolded = list.foldedGroups.contains(.otherComputers)
      SidebarGroupHeading(
        title: CodeList.Group.otherComputers.title, isFolded: isFolded,
        toggle: { store.send(.sidebar(.groupToggled(.otherComputers))) },
        trailing: { EmptyView() })
      if !isFolded { ForEach(list.otherComputers) { rows($0, opened) } }
    }
  }

  @ViewBuilder
  private func rows(_ folder: CodeList.Folder, _ opened: SidebarItem?) -> some View {
    let item = SidebarItem.folder(folder.path)
    CodeFolderRow(
      folder: folder, look: look(item, opened), store: store,
      deleteLoops: { deleteLoops(folder.path) }, deleteFolder: { deleteFolder(folder.path) }
    )
    .equatable()
    .id(item)
    // A folder's canvas needs no keyboard, and a loop's terminal takes it for itself.
    .simultaneousGesture(
      TapGesture().onEnded {
        marked = item
        hasKeyboard = true
      })
    ForEach(folder.loops) { loop in
      let item = SidebarItem.loop(loop.id, in: loop.path)
      CodeLoopRow(loop: loop, look: look(item, opened), store: store)
        .equatable()
        .id(item)
    }
  }

  private func open(_ item: SidebarItem) {
    switch item {
    case .new: store.send(.sidebar(.newTapped))
    case .search: store.send(.jumpPaletteRequested)
    case .folder(let path): store.send(.projectHeaderTapped(path))
    case .loop(let id, let path):
      store.send(.projects(.element(id: path, action: .nodeTapped(id))))
    case .chat: break
    }
  }

  private func fold(_ item: SidebarItem, _ folds: Bool, in list: CodeList) {
    switch item {
    case .folder(let path):
      guard let folder = list.folder(path), folder.canFold, folder.isFolded != folds else {
        return
      }
      store.send(.sidebar(.folderToggled(path)))
    case .loop(let id, let path):
      guard let folder = list.folder(path),
        let loop = folder.loops.first(where: { $0.id == id })
      else { return }
      if loop.hasChildren, loop.isFolded != folds {
        store.send(.sidebar(.loopToggled(id)))
      } else if folds {
        marked = SidebarMark.above(loop, in: folder)
      }
    case .new, .search, .chat: break
    }
  }
}

/// Projects a machine still runs for this Mac after their row was closed or removed.
struct SidebarWithoutRows: View {
  let store: StoreOf<AppFeature>

  var body: some View {
    let paths = store.projectsWithoutRow.map(\.path)
    let idle = store.hostsWithoutProject
    if !paths.isEmpty || !idle.isEmpty {
      SidebarGroupHeading(title: "Running on other computers") { EmptyView() }
      ForEach(paths, id: \.self) { path in
        if let host = store.hosts.first(where: { $0.project(path) != nil }) {
          row {
            ProjectWithoutRow(status: host, path: path) { show(path) }
            mark(path, store.state.choreOnRow(path))
          }
          .contextMenu {
            Button("Show") { show(path) }
            HandoverMenuItems(store: store, path: path, isInHostList: true)
          }
        }
      }
      ForEach(idle, id: \.host) { host in
        row {
          HostWithoutProject(status: host)
          mark(store.state.pathOn(host), store.state.chore(on: host.host)?.chore)
        }
        .contextMenu { HandoverMenuItems(store: store, path: store.state.pathOn(host)) }
      }
    }
  }

  private func row(@ViewBuilder _ content: () -> some View) -> some View {
    HStack(spacing: 6, content: content)
      .font(LeftSidebarStyle.text)
      .frame(height: LeftSidebarStyle.row)
      .padding(.horizontal, LeftSidebarStyle.outside + LeftSidebarStyle.inside)
      .contentShape(Rectangle())
  }

  private func mark(_ path: String, _ chore: HandoverState.Chore?) -> some View {
    HandoverMark(
      progress: store.handover.underWay[path], unseen: store.handover.unseen[path], chore: chore,
      callOff: store.handover.callOffs[path]
    ) { store.send(.handover(.progressTapped(path))) }
  }

  private func show(_ path: String) {
    store.send(
      .welcome(
        .recentProjectTapped(ProjectRef(path: path, name: ProjectWithoutRow.name(of: path)))))
  }
}

struct ChatListView: View {
  let store: StoreOf<AppFeature>
  let isNarrow: Bool

  @State private var showsAll = false
  @State private var marked: SidebarItem?
  @FocusState private var hasKeyboard: Bool

  var body: some View {
    let opened: UUID? =
      if case .chat(let id) = AppSidebar.Place(store.state) { id } else { nil }
    let list = ChatList(store.quickChats, open: opened, showsAll: showsAll)
    ScrollViewReader { reader in
      ScrollView {
        LazyVStack(spacing: 0) {
          SidebarCommandRow(
            symbol: "pencil", title: "New chat", keys: "⇧⌘N", look: look(.new, nil)
          ) { store.send(.newQuickChatTapped) }
          .id(SidebarItem.new)
          SidebarCommandRow(
            symbol: "magnifyingglass", title: "Search", keys: "⌘K", look: look(.search, nil)
          ) { store.send(.jumpPaletteRequested) }
          .id(SidebarItem.search)
          if !list.pinned.isEmpty {
            SidebarGroupHeading(title: "Pinned") { EmptyView() }
            rows(list.pinned, opened)
          }
          if list.recents.isEmpty, list.pinned.isEmpty {
            empty
          } else if !list.recents.isEmpty {
            SidebarGroupHeading(title: "Recents") { EmptyView() }
            rows(list.recents, opened)
            if list.hasMore {
              Button("Show more") { showsAll = true }
                .buttonStyle(.plain)
                .focusable(false)
                .font(LeftSidebarStyle.small)
                .foregroundStyle(NodStyle.secondary)
                .frame(maxWidth: .infinity, minHeight: LeftSidebarStyle.row, alignment: .leading)
                .padding(.horizontal, LeftSidebarStyle.outside + LeftSidebarStyle.inside)
            }
          }
        }
        .padding(.bottom, 12)
      }
      .modifier(
        SidebarKeys(
          items: list.items, marked: $marked, hasKeyboard: $hasKeyboard,
          scroll: { reader.scrollTo($0) }, open: open))
    }
  }

  private func rows(_ chats: [ChatList.Chat], _ opened: UUID?) -> some View {
    ForEach(chats) { chat in
      let item = SidebarItem.chat(chat.id)
      ChatRow(chat: chat, look: look(item, opened.map(SidebarItem.chat)), store: store)
        .equatable()
        .id(item)
    }
  }

  private var empty: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text("No chats yet.").foregroundStyle(NodStyle.body)
      Text("A chat needs no folder. Ask anything, and it is kept here.")
        .lineSpacing(4)
        .foregroundStyle(NodStyle.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
    .font(LeftSidebarStyle.text)
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(EdgeInsets(top: 28, leading: 18, bottom: 0, trailing: 18))
    .accessibilityElement(children: .combine)
  }

  private func look(_ item: SidebarItem, _ opened: SidebarItem?) -> SidebarRowLook {
    SidebarRowLook(
      isOpen: item == opened, isMarked: hasKeyboard && item == marked, isNarrow: isNarrow)
  }

  private func open(_ item: SidebarItem) {
    switch item {
    case .new: store.send(.newQuickChatTapped)
    case .search: store.send(.jumpPaletteRequested)
    case .chat(let id): store.send(.quickChatTapped(id))
    case .folder, .loop: break
    }
  }
}

/// Beside the tab Chats while no chat is open.
struct NoChatOpenView: View {
  let newChat: () -> Void

  var body: some View {
    CanvasEmptyState(
      symbol: "bubble.left.and.bubble.right", title: "No chat is open",
      message: "A chat needs no folder. Ask anything, and it is kept in the list on the left.",
      actionTitle: "New Chat", action: newChat
    )
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(NodTokens.Palette.surfaceGround)
  }
}
