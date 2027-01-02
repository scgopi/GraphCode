import AppKit
import ComposableArchitecture
import GraphcodeKit
import SwiftUI

/// Three verbs, deliberately distinct: closing is undone from the add menu, removing forgets the
/// folder but keeps its loops, and deleting throws the loops away.
struct SidebarFolderMenu: View {
  let folder: CodeList.Folder
  let store: StoreOf<AppFeature>
  let deleteLoops: () -> Void
  let deleteFolder: () -> Void

  private func send(_ action: ProjectFeature.Action) {
    store.send(.projects(.element(id: folder.path, action: action)))
  }

  var body: some View {
    Button("Move Up") { store.send(.projectMoveUpTapped(folder.path)) }
    Button("Move Down") { store.send(.projectMoveDownTapped(folder.path)) }
    Divider()
    FolderHygieneMenuItems(store: store, projectPath: folder.path)
    RemoteConnectionMenuItems(store: store, projectPath: folder.path)
    HandoverMenuItems(store: store, path: folder.path)
    Divider()
    Button("Close") { store.send(.projectCloseTapped(folder.path)) }
    Button("Remove from GraphCode") { store.send(.projectRemoveTapped(folder.path)) }
    Divider()
    HostMenu(reason: folder.awayReason) {
      if folder.loopCount > 0 {
        Button("Export All Loops…") { send(.projectExportRequested) }
      }
      Button("Import Loops…") { send(.projectImportRequested) }
      Button("Paste Loops") { send(.projectPasteRequested) }
      Divider()
      Button("Delete Loops…", role: .destructive, action: deleteLoops)
    }
    Button("Delete \"\(folder.name)\"…", role: .destructive, action: deleteFolder)
  }
}

/// The same entries as the menu of a card on the canvas: two menus on one loop that disagree
/// would be worse than either.
struct SidebarLoopMenu: View {
  let loop: CodeList.Loop
  let store: StoreOf<AppFeature>

  private func send(_ action: ProjectFeature.Action) {
    store.send(.projects(.element(id: loop.path, action: action)))
  }

  var body: some View {
    Button("Open Terminal") { send(.nodeTapped(loop.id)) }
    if !loop.isResolved {
      Button("New Child Node…") {
        // The folder first: it is what Escape goes back to.
        store.send(.projectHeaderTapped(loop.path))
        send(.newChildLoopTapped(loop.id))
      }
    }
    if loop.type == .composite {
      Button("Pilot Once…") { send(.pilotCompositeTapped(loop.id)) }
      Button("Arm Schedule") { send(.armCompositeTapped(loop.id)) }.disabled(!loop.canArm)
    }
    Button("Rename…") { send(.renameNodeRequested(loop.id)) }
    if !loop.isResolved { Button("Stop Loop") { send(.stopNodeTapped(loop.id)) } }
    Divider()
    Button("Export Loop…") { send(.exportNodeRequested(loop.id)) }
    Button("Import Loops Here…") { send(.importLoopsRequested(asChildOf: loop.id)) }
    Button("Copy Loop") { send(.copyNodeRequested(loop.id)) }
    Button("Paste Loops Here") { send(.pasteLoopsRequested(asChildOf: loop.id)) }
    Divider()
    Button("Delete Loop…", role: .destructive) { send(.deleteNodeRequested(loop.id)) }
  }
}

struct SidebarChatMenu: View {
  let chat: SidebarChats.Chat
  let store: StoreOf<AppFeature>

  var body: some View {
    Button(chat.isPinned ? "Unpin" : "Pin", systemImage: chat.isPinned ? "pin.slash" : "pin") {
      store.send(.sidebar(.pinToggled(chat.id)))
    }
    Button("Rename…", systemImage: "pencil") { store.send(.quickChatRenameRequested(chat.id)) }
    Divider()
    Button("Delete…", systemImage: "trash", role: .destructive) {
      store.send(.quickChatDeleteRequested(chat.id))
    }
  }
}

// MARK: The menu that adds a folder

/// As values, so that what it offers is tested without opening it.
struct AddFolderMenu: Equatable {
  enum Choice: Equatable {
    case newLoop(in: String)
    case openFolder, clone, remote, codespace
    case recent(ProjectRef)
  }

  struct Item: Equatable {
    let title: String
    var symbol: String?
    let choice: Choice
    /// Why it cannot be chosen now.
    var obstacle: String?
  }

  struct Part: Equatable {
    var title: String?
    let items: [Item]
  }

  let parts: [Part]

  /// `forNewLoop` asks for the folder of a new loop: the open ones come first.
  init(_ state: AppFeature.State, offersCodespaces: Bool, forNewLoop: Bool) {
    var parts: [Part] = []
    let folders = state.projects.filter { !$0.graph.isGlobal }
    if forNewLoop, !folders.isEmpty {
      parts.append(
        Part(
          title: "New loop in",
          items: folders.map {
            Item(
              title: $0.graph.project.name, symbol: "folder", choice: .newLoop(in: $0.id),
              obstacle: $0.hostAwayReason)
          }))
    }
    var add = [
      Item(title: "Open folder…", symbol: "folder", choice: .openFolder),
      Item(
        title: "Clone repository…", symbol: "square.and.arrow.down.on.square", choice: .clone),
      Item(title: "Add remote repository…", symbol: "network", choice: .remote),
    ]
    if offersCodespaces {
      add.append(Item(title: "Add codespace…", symbol: "cloud", choice: .codespace))
    }
    parts.append(Part(items: add))
    let recent = state.welcome.recentProjects.filter { state.projects[id: $0.path] == nil }
    if !recent.isEmpty {
      parts.append(
        Part(title: "Recent", items: recent.map { Item(title: $0.name, choice: .recent($0)) }))
    }
    self.parts = parts
  }

  @MainActor
  static func choose(_ choice: Choice, _ store: StoreOf<AppFeature>) {
    switch choice {
    case .newLoop(let path): store.send(.sidebar(.newLoopTapped(in: path)))
    case .openFolder: store.send(.welcome(.openFolderButtonTapped))
    case .clone: store.send(.welcome(.cloneRepositoryButtonTapped))
    case .remote: store.send(.welcome(.addRemoteRepositoryButtonTapped))
    case .codespace:
      // With none there, one can be made for a repository that is open here.
      let local = store.projects.map(\.id).filter {
        $0 != LoopGraphScope.globalPath && RemoteProjectLocation.parse(projectPath: $0) == nil
      }
      store.send(.welcome(.addCodespaceButtonTapped(localProjectPaths: local)))
    case .recent(let project): store.send(.welcome(.recentProjectTapped(project)))
    }
  }

  @MainActor
  func menu(_ choose: @escaping (Choice) -> Void) -> NSMenu {
    let menu = NSMenu()
    menu.autoenablesItems = false
    for (index, part) in parts.enumerated() {
      if index > 0 { menu.addItem(.separator()) }
      if let title = part.title { menu.addItem(.sectionHeader(title: title)) }
      for item in part.items {
        let entry = AddFolderMenuItem(item.title) { choose(item.choice) }
        entry.image = item.symbol.flatMap {
          NSImage(systemSymbolName: $0, accessibilityDescription: nil)
        }
        entry.isEnabled = item.obstacle == nil
        entry.toolTip = item.obstacle
        menu.addItem(entry)
      }
    }
    return menu
  }
}

private final class AddFolderMenuItem: NSMenuItem {
  private let run: () -> Void

  init(_ title: String, run: @escaping () -> Void) {
    self.run = run
    super.init(title: title, action: #selector(chosen), keyEquivalent: "")
    target = self
  }

  @available(*, unavailable)
  required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

  @objc private func chosen() { run() }
}

/// An `NSMenu` and not SwiftUI's own: a key has to be able to open it.
struct AddFolderButton: View {
  let store: StoreOf<AppFeature>
  let offersCodespaces: Bool
  /// With its words, where there is no folder yet.
  var isLarge = false

  @State private var anchor = MenuAnchor.Holder()

  private func open(forNewLoop: Bool) {
    anchor.open(
      AddFolderMenu(store.state, offersCodespaces: offersCodespaces, forNewLoop: forNewLoop)
        .menu { AddFolderMenu.choose($0, store) })
  }

  var body: some View {
    Button {
      open(forNewLoop: false)
    } label: {
      if isLarge {
        Label("Add a folder", systemImage: "folder.badge.plus")
          .font(.system(size: 13, weight: .semibold))
          .foregroundStyle(NodStyle.ink)
          .padding(.horizontal, 12)
          .frame(height: 28)
          .background(
            RoundedRectangle(cornerRadius: 7).fill(LeftSidebarStyle.Colors.open))
      } else {
        Image(systemName: "folder.badge.plus")
          .font(.system(size: 13))
          .foregroundStyle(NodStyle.secondary)
          .frame(width: 24, height: 24)
          .contentShape(Rectangle())
      }
    }
    .buttonStyle(.plain)
    .focusable(false)
    .background(MenuAnchor(holder: anchor))
    .help("Add a folder")
    .accessibilityLabel("Add a folder")
    .onChange(of: store.sidebar.addMenuRequests) {
      if !isLarge { open(forNewLoop: true) }
    }
  }
}

/// Where an `NSMenu` opens.
struct MenuAnchor: NSViewRepresentable {
  @MainActor
  final class Holder {
    weak var view: NSView?

    /// After the turn that asked: the menu holds the main thread until it closes.
    func open(_ menu: NSMenu) {
      DispatchQueue.main.async { [weak self] in
        guard let view = self?.view, let window = view.window else { return }
        if view.visibleRect.isEmpty, let content = window.contentView {
          // The sidebar is hidden.
          let top = content.isFlipped ? content.bounds.minY + 60 : content.bounds.maxY - 60
          menu.popUp(positioning: nil, at: NSPoint(x: 20, y: top), in: content)
        } else {
          let below = view.isFlipped ? view.bounds.maxY + 4 : view.bounds.minY - 4
          menu.popUp(positioning: nil, at: NSPoint(x: 0, y: below), in: view)
        }
      }
    }
  }

  let holder: Holder

  func makeNSView(context: Context) -> NSView {
    let view = NSView()
    holder.view = view
    return view
  }

  func updateNSView(_ view: NSView, context: Context) { holder.view = view }
}
