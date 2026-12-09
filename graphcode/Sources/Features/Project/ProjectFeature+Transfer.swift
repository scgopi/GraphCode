import AppKit
import ComposableArchitecture
import Foundation
import GraphcodeKit
import UniformTypeIdentifiers

extension ProjectFeature {
  /// Where an import's bundle comes from: the open panel (Import Loops…), the
  /// pasteboard (Paste Loops), or a zip another folder just exported (a loop dragged
  /// across folders). Everything after the zip is in hand is the same path.
  enum BundleSource: Equatable {
    case openPanel
    case clipboard
    /// A cut loop pasted into another folder: an import, then the source is deleted once
    /// the import has landed (`RewireAction.moveImportSent`).
    case cut(NodeClipboard.CutMarker)
    case file(URL)
  }

  /// Where an export's bundle goes: a save panel (Export Loop…), a temporary zip
  /// placed on the pasteboard (Copy Loop), or a named file — the first leg of a drag
  /// to another folder, or a drag to Finder.
  enum BundleDestination: Equatable {
    case savePanel
    case clipboard
    /// Cut Loop: the clipboard zip plus a marker naming where it was cut from.
    case cut(NodeClipboard.CutMarker)
    case file(URL)
  }

  /// Import or Paste aimed from the canvas or a loop's menu. Routes into the open
  /// composite only when the named parent actually lives there (or none was named — a
  /// background import targets what you're looking at). A sidebar right-click can name
  /// a top-level loop while the canvas is inside a composite, and that import belongs
  /// at the top level.
  func importLoops(
    _ state: State, asChildOf parentID: UUID?, from source: BundleSource,
    then finished: (@Sendable (Bool) -> Action)? = nil
  ) -> Effect<Action> {
    let compositeID: UUID? =
      if let parentID {
        state.canvasGraph.nodes[id: parentID] != nil ? state.openCompositeID : nil
      } else {
        state.openCompositeID
      }
    return importLoops(
      projectPath: state.graph.project.path, asChildOf: parentID, into: compositeID,
      from: source, then: finished)
  }

  /// Bundle → daemon import, shared by every Import and Paste entry point: a card
  /// (parent set, lands under it), the canvas background (parent nil, lands in
  /// whatever graph the canvas shows), and the sidebar folder row (parent and
  /// composite both nil — the folder was named, so the project's top level is where
  /// the loops belong). `finished` hears whether the daemon took the import — what a
  /// move waits on before deleting its source.
  func importLoops(
    projectPath: String, asChildOf parentID: UUID?, into compositeID: UUID?,
    from source: BundleSource, then finished: (@Sendable (Bool) -> Action)? = nil
  ) -> Effect<Action> {
    .run { send in
      let succeeded = await importBundle(
        projectPath: projectPath, asChildOf: parentID, into: compositeID, from: source,
        send: send)
      if let finished { await send(finished(succeeded)) }
    }
  }

  private func importBundle(
    projectPath: String, asChildOf parentID: UUID?, into compositeID: UUID?,
    from source: BundleSource, send: Send<Action>
  ) async -> Bool {
    let bundle = await MainActor.run { () -> GraphExportBundle? in
      let url =
        switch source {
        case .openPanel: Self.chooseBundleToImport()
        case .clipboard, .cut: NodeClipboard.bundleURL()
        case .file(let url): url
        }
      return url.flatMap { GraphExportBundle.readFromZip(at: $0.path) }
    }
    // Re-identifies and installs any carried sessions under the fresh ids — on this
    // machine, or delivered over ssh for a remote project — so an imported loop
    // resumes its exported conversation. Off the main actor: a remote delivery is
    // ssh round-trips, and the panel is long dismissed by now.
    guard
      let bundle,
      let request = await bundle.preparedImportRequest(
        asChildOf: parentID, projectPath: projectPath
      )?.request
    else { return false }
    let command = GraphCommand.importNodes(request)
    do {
      try await orchestratorClient.send(
        .graphCommand(
          projectPath: projectPath,
          command: compositeID.map { .subGraphCommand(nodeID: $0, command: command) }
            ?? command))
    } catch {
      return false
    }
    if case .cut(let cut) = source {
      await nodeClipboard.clearCut(cut)
      await send(
        .rewire(
          .moveImportSent(
            MovePlan(
              sourcePath: cut.projectPath,
              sourceNodeIDs: bundle.graphSnapshot.nodes.map(\.id),
              importedNodeIDs: request.snapshot.nodes.map(\.id)))))
    }
    return true
  }

  /// Bundle → zip, shared by a card's Export Loop… and Copy Loop (`nodeIDs` names the
  /// loop, descendants ride along) and the background's Export All Loops… (`nil`).
  ///
  /// Export is read-only, so unlike import it never goes near the daemon: the graph in
  /// hand is the daemon's own latest broadcast, and memory logs are read straight off
  /// disk. A remote project's sessions are fetched from its host over ssh — off the
  /// main actor, since that is round-trips. A saved zip is revealed in Finder and a
  /// copied one lands on the pasteboard — each is the success feedback.
  func exportBundle(
    from graph: LoopGraph, projectPath: String, nodeIDs: [UUID]?, suggestedName: String,
    to destination: BundleDestination, then finished: (@Sendable (Bool) -> Action)? = nil
  ) -> Effect<Action> {
    .run { send in
      let succeeded = await Self.writeBundle(
        from: graph, projectPath: projectPath, nodeIDs: nodeIDs,
        suggestedName: suggestedName, to: destination)
      if let finished { await send(finished(succeeded)) }
    }
  }

  /// The zip-writing half of `exportBundle`, static so a drag to Finder's file promise
  /// (`LoopDragProvider`) writes through the same code with no store in reach.
  static func writeBundle(
    from graph: LoopGraph, projectPath: String, nodeIDs: [UUID]?, suggestedName: String,
    to destination: BundleDestination
  ) async -> Bool {
    @Dependency(\.nodeClipboard) var nodeClipboard
    let destinationURL: URL? =
      switch destination {
      case .savePanel:
        await MainActor.run { Self.chooseExportDestination(suggestedName: suggestedName) }
      case .clipboard, .cut:
        NodeClipboard.freshZipURL(named: suggestedName)
      case .file(let url):
        (try? FileManager.default.createDirectory(
          at: url.deletingLastPathComponent(), withIntermediateDirectories: true))
          .map { url }
      }
    guard let url = destinationURL else { return false }

    let persistence = ProjectPersistence(baseDirectory: SupportDirectory.url)
    let createdBy = NSUserName()
    let bundle: GraphExportBundle? =
      if let nodeIDs {
        await persistence.createExportBundle(
          for: nodeIDs, from: graph, projectPath: projectPath, createdBy: createdBy)
      } else {
        await persistence.createFullGraphExportBundle(
          for: graph, projectPath: projectPath, createdBy: createdBy)
      }
    guard let bundle, bundle.writeToZip(at: url.path) != nil else { return false }
    switch destination {
    case .savePanel:
      await MainActor.run { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    case .clipboard:
      await MainActor.run { _ = NodeClipboard.place(url) }
    case .cut(let cut):
      await nodeClipboard.placeCut(url, cut)
    case .file:
      break
    }
    return true
  }

  @MainActor
  private static func chooseBundleToImport() -> URL? {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.zip]
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = false
    panel.message = "Choose a GraphCode export bundle"
    guard panel.runModal() == .OK else { return nil }
    return panel.url
  }

  @MainActor
  private static func chooseExportDestination(suggestedName: String) -> URL? {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.zip]
    panel.nameFieldStringValue =
      suggestedName.replacingOccurrences(of: "/", with: "-") + ".zip"
    panel.message = "Export loops as a shareable bundle"
    guard panel.runModal() == .OK else { return nil }
    return panel.url
  }
}
