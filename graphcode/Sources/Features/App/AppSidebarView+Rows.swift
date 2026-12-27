import ComposableArchitecture
import GraphcodeKit
import SwiftUI

/// The sidebar's project and loop rows — header, nested tree, and their menus. Split
/// out of `AppSidebarView` purely for size, the same split `ProjectCanvasView` got;
/// the stored state these read (`collapsedProjectPaths`, `expandedNodeIDs`, the
/// pending-dialog fields) stays on the struct, which is why none of it is `private`.
extension AppSidebarView {
  @ViewBuilder
  func projectGroup(for project: ProjectFeature.State) -> some View {
    projectHeaderRow(for: project)
      .loopDropTarget(.folder(project.id), in: project, sidebar: self)
      .tag(SidebarSelection.project(project.id))
      // No menu on the Graph row: it can't be closed, forgotten, or deleted, and a
      // menu of three disabled items reads as a bug rather than as a rule.
      .contextMenu {
        if !project.graph.isGlobal {
          projectMenu(for: project)
        }
      }

    if !collapsedProjectPaths.contains(project.id) {
      let rows = flattenedNodeRows(in: project)
      ForEach(rows) { entry in
        nestedNodeRow(entry, in: project)
      }
      // Drag-to-reorder, scoped to this project's own ForEach: SwiftUI only moves
      // rows within the ForEach the modifier hangs off, which is exactly the rule —
      // a loop rearranges inside its project and can never be dropped into another.
      // Only top-level rows reorder; a child's place is under its parent, so a drag
      // that includes one is ignored rather than half-applied.
      .onMove { offsets, target in
        guard offsets.allSatisfy({ rows[$0].depth == 0 }) else { return }
        var ids = rows.map(\.id)
        ids.move(fromOffsets: offsets, toOffset: target)
        let rootIDs = ids.filter { id in rows.first { $0.id == id }?.depth == 0 }
        store.send(
          .projects(.element(id: project.id, action: .sidebarNodesReordered(rootIDs))))
      }
    }
  }

  func projectHeaderRow(for project: ProjectFeature.State) -> some View {
    HStack(spacing: 6) {
      // The Graph is not a folder and its row doesn't open one — it opens the whole
      // workspace drawn as one graph (`GraphOverviewView`), so it carries the same
      // connected-nodes glyph the canvas uses for itself rather than a folder icon it
      // would otherwise be indistinguishable from. A remote repository isn't a local
      // folder either: it gets the same `network` glyph the Add Remote Repository menu
      // item wears, so "this one lives on another machine" is readable at a glance —
      // the name alone ("widget @ build-box") only says so once you've read it.
      //
      // `folder`, not `folder.fill`, and in label ink rather than `.secondary`: a filled
      // folder at this size is a grey rectangle, and dimmed on top of that it was the
      // least legible thing in the window. See `SidebarIcon`.
      // Label ink for every row's icon, the Graph's included — its accent-blue tint
      // was the one coloured glyph in an otherwise monochrome column and read as a
      // link, not a row.
      if let host = project.host {
        let look = HostAppearance(host, path: project.id)
        SidebarIcon(systemName: look.glyph, tint: look.tint).help(host.summary(of: project.id))
      } else {
        SidebarIcon(systemName: sidebarGlyph(for: project), tint: .primary)
      }
      Text(project.graph.project.name).lineLimit(1)
      Spacer()
      HandoverMark(
        progress: store.handover.underWay[project.id], unseen: store.handover.unseen[project.id],
        chore: store.state.choreOnRow(project.id), callOff: store.handover.callOffs[project.id]
      ) { store.send(.handover(.progressTapped(project.id))) }
      if let host = project.host, host.waitingMessages > 0 {
        Label("\(host.waitingMessages)", systemImage: "envelope")
          .font(.caption2)
          .foregroundStyle(.secondary)
          .help(host.summary(of: project.id))
      }

      // Trailing and hover-only: + to start a loop in this project,
      // then the disclosure chevron, at the very end. Icons on the left start every
      // row at the same edge; controls live where the pointer already is.
      if hoveredRowKey == project.id {
        Button {
          // Select first so the project's canvas — which hosts the node form's
          // sheet — becomes the visible detail before the form opens.
          store.send(.projectHeaderTapped(project.id))
          store.send(
            .projects(.element(id: project.id, action: .addNodeButtonTapped(parentBackend: nil))))
        } label: {
          Image(systemName: "plus")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .disabled(project.isHostAway)
        .help(project.hostAwayReason ?? "New Node in \(project.graph.project.name)")
        if canExpand(project) {
          Button {
            toggleExpanded(project.id)
          } label: {
            Image(
              systemName: collapsedProjectPaths.contains(project.id)
                ? "chevron.right" : "chevron.down"
            )
            .font(.caption2)
            .foregroundStyle(.secondary)
            .frame(width: 12)
          }
          .buttonStyle(.plain)
        }
      }
    }
    .contentShape(Rectangle())
    .onHover { hovering in
      if hovering {
        hoveredRowKey = project.id
      } else if hoveredRowKey == project.id {
        hoveredRowKey = nil
      }
    }
  }

  /// Projects a machine still runs for this Mac after their row was closed or removed.
  @ViewBuilder
  var withoutRowGroup: some View {
    let paths = store.projectsWithoutRow.map(\.path)
    let idle = store.hostsWithoutProject
    if !paths.isEmpty || !idle.isEmpty {
      Text("Running on Other Machines")
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
        .selectionDisabled()
      ForEach(paths, id: \.self) { path in
        if let host = store.hosts.first(where: { $0.project(path) != nil }) {
          HStack(spacing: 6) {
            ProjectWithoutRow(status: host, path: path) { show(path) }
            mark(path, store.state.choreOnRow(path))
          }
          .contextMenu {
            Button("Show") { show(path) }
            HandoverMenuItems(store: store, path: path, isInHostList: true)
          }
          .selectionDisabled()
        }
      }
      ForEach(idle, id: \.host) { host in
        HStack(spacing: 6) {
          HostWithoutProject(status: host)
          mark(store.state.pathOn(host), store.state.chore(on: host.host)?.chore)
        }
        .contextMenu { HandoverMenuItems(store: store, path: store.state.pathOn(host)) }
        .selectionDisabled()
      }
    }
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

  func sidebarGlyph(for project: ProjectFeature.State) -> String {
    if project.graph.isGlobal { return "point.3.connected.trianglepath.dotted" }
    if RemoteProjectLocation.parse(projectPath: project.id) != nil { return "network" }
    return "folder"
  }

  /// Three verbs, deliberately distinct: closing is reversible from the Add Folder menu,
  /// removing forgets the project but keeps its loops for whenever you re-add it, and
  /// deleting throws the loops away. Only the last is destructive, so only it confirms
  /// and carries the destructive role.
  @ViewBuilder
  func projectMenu(for project: ProjectFeature.State) -> some View {
    Button("Move Up") { store.send(.projectMoveUpTapped(project.id)) }
    Button("Move Down") { store.send(.projectMoveDownTapped(project.id)) }
    Divider()
    FolderHygieneMenuItems(store: store, projectPath: project.id)
    RemoteConnectionMenuItems(store: store, projectPath: project.id)
    HandoverMenuItems(store: store, path: project.id)
    Divider()
    Button("Close") { store.send(.projectCloseTapped(project.id)) }
    Button("Remove from GraphCode") { store.send(.projectRemoveTapped(project.id)) }
    Divider()
    // The folder-level counterparts to a loop row's Export/Import: everything in this
    // folder as one bundle, and an import that lands at the folder's top level —
    // regardless of where its canvas happens to be parked.
    HostMenu(reason: project.hostAwayReason) {
      if !project.graph.nodes.isEmpty {
        Button("Export All Loops…") { send(.projectExportRequested, to: project.id) }
      }
      Button("Import Loops…") { send(.projectImportRequested, to: project.id) }
      Button("Paste Loops") { send(.projectPasteRequested, to: project.id) }
      Divider()
      Button("Delete Loops…", role: .destructive) { projectPendingLoopDeletion = project }
    }
    Button("Delete \"\(project.graph.project.name)\"…", role: .destructive) {
      projectPendingDelete = project
    }
  }

  /// The sidebar lists every loop across every open project, so it's where people
  /// actually reach for a loop — right-clicking one here previously did nothing at all,
  /// with the same actions available only on the canvas card.
  ///
  /// Mirrors `ProjectCanvasView`'s node menu rather than offering a different subset:
  /// two right-click menus on the same object that disagree about what you can do to it
  /// is worse than either menu alone. The actions route into that loop's own project
  /// scope, since the sidebar spans several.
  @ViewBuilder
  func nodeMenu(for node: LoopNode, in projectPath: String) -> some View {
    Button("Open Terminal") { send(.nodeTapped(node.id), to: projectPath) }

    // Selects the project first: the creation sheet presents from that project's
    // canvas, and a form opened on a canvas that isn't showing opens nowhere.
    if !node.isResolved {
      Button("New Child Node…") {
        store.send(.projectHeaderTapped(projectPath))
        send(.newChildLoopTapped(node.id), to: projectPath)
      }
    }

    if node.loopType == .composite {
      Button("Pilot Once…") { send(.pilotCompositeTapped(node.id), to: projectPath) }
      Button("Arm Schedule") { send(.armCompositeTapped(node.id), to: projectPath) }
        .disabled(!node.pilotState.canArm)
    }

    Button("Rename…") { send(.renameNodeRequested(node.id), to: projectPath) }

    if !node.isResolved {
      Button("Stop Loop") { send(.stopNodeTapped(node.id), to: projectPath) }
    }

    Divider()

    Button("Export Loop…") { send(.exportNodeRequested(node.id), to: projectPath) }
    Button("Import Loops Here…") {
      send(.importLoopsRequested(asChildOf: node.id), to: projectPath)
    }
    Button("Copy Loop") { send(.copyNodeRequested(node.id), to: projectPath) }
    Button("Paste Loops Here") {
      send(.pasteLoopsRequested(asChildOf: node.id), to: projectPath)
    }

    Divider()

    Button("Delete Loop…", role: .destructive) {
      send(.deleteNodeRequested(node.id), to: projectPath)
    }
  }

  func send(_ action: ProjectFeature.Action, to projectPath: String) {
    store.send(.projects(.element(id: projectPath, action: action)))
  }

  /// Whether this row has child rows at all — nothing does until it has a loop in it.
  /// The Graph row counts now too: its own loops (watchers and other cross-cutting
  /// triggers, creatable from its canvas since the overview gained "New Node") list
  /// under it like any folder's.
  func canExpand(_ project: ProjectFeature.State) -> Bool {
    !project.graph.nodes.isEmpty
  }

  func toggleExpanded(_ path: String) {
    if collapsedProjectPaths.contains(path) {
      collapsedProjectPaths.remove(path)
    } else {
      collapsedProjectPaths.insert(path)
    }
  }

  /// This project's top-level rows, in the human's arrangement (`sidebarNodeOrder`).
  func orderedRootNodes(in project: ProjectFeature.State) -> [LoopNode] {
    let roots = project.graph.sidebarRoots.compactMap { project.graph.nodes[id: $0] }
    let order = project.sidebarNodeOrder
    return roots.sorted { a, b in
      (order.firstIndex(of: a.id) ?? .max) < (order.firstIndex(of: b.id) ?? .max)
    }
  }

  /// One visible row of the nested loop tree: the node, how deep it sits, and whether
  /// it has children to disclose.
  struct NodeRowEntry: Identifiable {
    let node: LoopNode
    let depth: Int
    let hasChildren: Bool
    var id: UUID { node.id }
  }

  /// The loop tree flattened to the rows currently visible, depth-first — parents
  /// first, each expanded parent followed by its children one level deeper.
  func flattenedNodeRows(in project: ProjectFeature.State) -> [NodeRowEntry] {
    var rows: [NodeRowEntry] = []
    var visited = Set<UUID>()

    func orderedChildren(of parentID: UUID) -> [LoopNode] {
      let childIDs = project.graph.edges.filter { $0.from == parentID }.map(\.to)
      let order = project.sidebarNodeOrder
      return childIDs.compactMap { project.graph.nodes[id: $0] }
        .sorted { a, b in
          (order.firstIndex(of: a.id) ?? .max) < (order.firstIndex(of: b.id) ?? .max)
        }
    }

    func visit(_ node: LoopNode, depth: Int) {
      guard visited.insert(node.id).inserted else { return }
      let children = orderedChildren(of: node.id)
      rows.append(NodeRowEntry(node: node, depth: depth, hasChildren: !children.isEmpty))
      guard expandedNodeIDs.contains(node.id) else { return }
      for child in children { visit(child, depth: depth + 1) }
    }

    for root in orderedRootNodes(in: project) { visit(root, depth: 0) }
    return rows
  }

  func nestedNodeRow(_ entry: NodeRowEntry, in project: ProjectFeature.State) -> some View {
    HStack(spacing: 4) {
      nodeRow(for: entry.node)
      if entry.hasChildren {
        Button {
          toggleNodeExpanded(entry.node.id)
        } label: {
          Image(
            systemName: expandedNodeIDs.contains(entry.node.id)
              ? "chevron.down" : "chevron.right"
          )
          .font(.caption2)
          .foregroundStyle(
            hoveredRowKey == entry.node.id.uuidString ? .secondary : .tertiary
          )
          .frame(width: 12)
        }
        .buttonStyle(.plain)
      }
    }
    .padding(.leading, CGFloat(entry.depth) * 16)
    .contentShape(Rectangle())
    .itemProvider {
      project.graph.isGlobal ? nil : LoopDragProvider.make(for: entry.node, in: project.graph)
    }
    .loopDropTarget(.loop(entry.node.id, in: project.id), in: project, sidebar: self)
    .onHover { hovering in
      if hovering {
        hoveredRowKey = entry.node.id.uuidString
      } else if hoveredRowKey == entry.node.id.uuidString {
        hoveredRowKey = nil
      }
    }
    .tag(SidebarSelection.node(entry.node.id))
    .contextMenu {
      HostMenu(reason: project.hostAwayReason) { nodeMenu(for: entry.node, in: project.id) }
    }
  }

  func toggleNodeExpanded(_ id: UUID) {
    if expandedNodeIDs.contains(id) {
      expandedNodeIDs.remove(id)
    } else {
      expandedNodeIDs.insert(id)
    }
  }

  /// Every edge id across the open projects — what `onChange` watches to notice a loop
  /// being put under a parent.
  var allEdgeIDs: Set<UUID> {
    Set(store.projects.flatMap { $0.graph.edges.map(\.id) })
  }

  /// The parents to disclose after a graph change: the ancestor chain of every loop an
  /// edge that wasn't there before now points at.
  ///
  /// Watching the *edges* rather than the nodes is the whole point. A loop created from
  /// a card's + handle is two daemon commands, so it arrives in two broadcasts: the node
  /// first, with no inbound edge and therefore no chain to disclose, and the hand-off
  /// edge second — which moves it from a root row to a child row under a parent that may
  /// well be collapsed. The node set is unchanged by that second broadcast, so keying on
  /// nodes meant nothing looked again and the loop simply had no visible row.
  static func parentsToExpand(
    forEdgesNotIn known: Set<UUID>, in graphs: [LoopGraph]
  ) -> Set<UUID> {
    let targets = graphs.flatMap { $0.edges }.filter { !known.contains($0.id) }.map(\.to)
    return parentsToExpand(for: Set(targets), in: graphs)
  }

  /// The parents to disclose so every newly created loop is visible: each new node's
  /// full inbound-edge chain, walked across every open graph. The sidebar tree nests
  /// by edges, so visibility means the whole chain up to a root — a grandchild behind
  /// a collapsed grandparent is exactly as hidden as one behind its parent. The
  /// visited set guards the walk against edge cycles, which the graph allows.
  static func parentsToExpand(for newIDs: Set<UUID>, in graphs: [LoopGraph]) -> Set<UUID> {
    var parents: Set<UUID> = []
    for newID in newIDs {
      var id = newID
      var visited: Set<UUID> = [newID]
      while let parent = graphs.lazy.compactMap({ graph in
        graph.edges.first { $0.to == id }?.from
      }).first,
        visited.insert(parent).inserted
      {
        parents.insert(parent)
        id = parent
      }
    }
    return parents
  }
}

extension View {
  /// A sidebar row that takes dropped loop rows, handing them to the folder it names.
  func loopDropTarget(
    _ target: LoopDropTarget, in project: ProjectFeature.State, sidebar: AppSidebarView
  ) -> some View {
    loopDropTarget(target, graph: project.graph, hover: sidebar.$loopDropHover) {
      sidebar.send(.loopDropped($0, onto: target, move: $1), to: project.id)
    }
  }
}
