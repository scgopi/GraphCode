import AppKit
import ComposableArchitecture
import Foundation
import GraphcodeKit
import UniformTypeIdentifiers

extension ProjectFeature {
  /// Where an import's bundle comes from: the open panel (Import Loops…), the
  /// pasteboard (Paste Loops), or a cut loop's pasteboard zip (a move). Everything after
  /// the zip is in hand is the same path.
  enum BundleSource: Equatable {
    case openPanel
    case clipboard
    /// A cut loop pasted into another folder: an import, then the source is deleted once
    /// the import has landed (`AppFeature` on the tray's `.landed`).
    case cut(NodeClipboard.CutMarker)

    var verb: TransferJob.Verb {
      switch self {
      case .openPanel: .importBundle
      case .clipboard: .paste
      case .cut: .move
      }
    }
  }

  /// Where an export's bundle goes: a save panel (Export Loop…), a temporary zip
  /// placed on the pasteboard (Copy Loop, or Cut Loop with its marker), or a named file
  /// — the first half of a loop dragged to another folder, or to Finder.
  enum BundleDestination: Equatable {
    case savePanel
    case clipboard
    /// Cut Loop: the clipboard zip plus a marker naming where it was cut from.
    case cut(NodeClipboard.CutMarker)
    case file(URL)

    var verb: TransferJob.Verb {
      switch self {
      case .savePanel, .file: .export
      case .clipboard, .cut: .copy
      }
    }
  }

  /// Import or Paste aimed from the canvas or a loop's menu. Routes into the open
  /// composite only when the named parent actually lives there (or none was named — a
  /// background import targets what you're looking at). A sidebar right-click can name
  /// a top-level loop while the canvas is inside a composite, and that import belongs
  /// at the top level.
  func importLoops(
    _ state: State, asChildOf parentID: UUID?, from source: BundleSource
  ) -> Effect<Action> {
    let compositeID: UUID? =
      if let parentID {
        state.canvasGraph.nodes[id: parentID] != nil ? state.openCompositeID : nil
      } else {
        state.openCompositeID
      }
    let parentTitle = parentID.flatMap {
      (state.canvasGraph.nodes[id: $0] ?? state.graph.nodes[id: $0])?.title
    }
    return importLoops(
      projectPath: state.graph.project.path, asChildOf: parentID, into: compositeID,
      from: source, destination: parentTitle.map { "“\($0)”" })
  }

  /// Bundle → daemon import, shared by every Import and Paste entry point: a card
  /// (parent set, lands under it), the canvas background (parent nil, lands in
  /// whatever graph the canvas shows), and the sidebar folder row (parent and
  /// composite both nil — the folder was named, so the project's top level is where
  /// the loops belong).
  ///
  /// Only the open panel runs here; the rest is a `TransferJob` the window's transfer
  /// tray runs, so it shows progress, can be cancelled, and can be retried. A dismissed
  /// panel starts nothing.
  func importLoops(
    projectPath: String, asChildOf parentID: UUID?, into compositeID: UUID?,
    from source: BundleSource, destination: String? = nil
  ) -> Effect<Action> {
    let client = orchestratorClient
    return .run { send in
      var chosen: URL?
      switch source {
      case .openPanel:
        chosen = await MainActor.run { Self.chooseBundleToImport() }
        guard chosen != nil else { return }
      case .cut:
        // Read now: the marker is cleared below, and that empties the pasteboard.
        chosen = await MainActor.run { NodeClipboard.bundleURL() }
      case .clipboard:
        break
      }
      let place = TransferJob.placeName(forProjectPath: projectPath)
      let job = TransferJob(
        verb: source.verb, subject: place, destination: destination ?? place,
        landing: .init(projectPath: projectPath, parentID: parentID, compositeID: compositeID),
        work: Self.importWork(
          chosen: chosen, projectPath: projectPath, place: place, parentID: parentID,
          compositeID: compositeID, client: client))
      await send(.transfer(.requested(job)))
      if case .cut(let marker) = source { await nodeClipboard.clearCut(marker) }
    }
  }

  /// How an import reaches a project that its host's own daemon runs.
  struct HostedImport: Sendable {
    /// The host's name, or `nil` when this Mac runs the project.
    var host: @Sendable (_ projectPath: String) throws -> String?
    var graph: @Sendable (_ projectPath: String) async throws -> LoopGraph
    /// Returns only once the loops are in the project's graph.
    var deliver:
      @Sendable (GraphImportRequest, GraphCommand, _ projectPath: String, _ host: String)
        async throws -> Void

    static let live = HostedImport(
      host: { try HostedTransfer.owner(ofProjectPath: $0).map(HostedTransfer.displayName) },
      graph: { try await HostedTransfer.currentGraph(ofProjectPath: $0) },
      deliver: { try await HostedTransfer.deliver($0, as: $1, toProjectPath: $2, host: $3) })
  }

  private struct UnconfirmedImport: Sendable {
    var request: GraphImportRequest
    var command: GraphCommand
    var host: String
    var landed: TransferLanded
  }

  /// Unpack → install sessions → import. A pasteboard bundle is read inside the work,
  /// so Retry after copying something picks the new copy up.
  ///
  /// Session installation runs client-side and off the main actor: it re-identifies
  /// the snapshot and installs each carried session under its fresh id — on this
  /// machine, or over ssh for a remote project — before the import is sent, because
  /// the daemon ensures an imported loop's session the moment it arrives.
  static func importWork(
    chosen: URL?, projectPath: String, place: String, parentID: UUID?, compositeID: UUID?,
    client: OrchestratorClient, hosted: HostedImport = .live
  ) -> TransferJob.Work {
    // Survives Retry, which runs this same work again: ids made anew would add the loops
    // twice when the host had taken them after all.
    let unconfirmed = LockIsolated<UnconfirmedImport?>(nil)
    return { report in
      if let earlier = unconfirmed.value {
        report(.step(.importing))
        try await hosted.deliver(earlier.request, earlier.command, projectPath, earlier.host)
        return .landed(earlier.landed)
      }
      report(.step(.unpacking))
      let url: URL? =
        if let chosen { chosen } else { await MainActor.run { NodeClipboard.bundleURL() } }
      guard let url else { throw TransferFailure.nothingToPaste }
      guard let bundle = GraphExportBundle.readFromZip(at: url.path),
        !bundle.graphSnapshot.nodes.isEmpty
      else { throw TransferFailure.notABundle }
      report(.counted(loops: bundle.graphSnapshot.nodes.count))
      try Task.checkCancellation()
      let host = try hosted.host(projectPath)
      if let host {
        try HostedTransfer.checkSize(
          of: bundle.importRequest(asChildOf: parentID), into: try await hosted.graph(projectPath),
          host: host)
      }
      let prepared = await bundle.preparedImportRequest(
        asChildOf: parentID, projectPath: projectPath, progress: { report(.step($0)) })
      try Task.checkCancellation()
      guard let prepared else { throw TransferFailure.notABundle }
      if RemoteProjectLocation.parse(projectPath: projectPath) != nil,
        !bundle.sessionsByNodeID.isEmpty, prepared.resumingSessions == 0
      {
        throw TransferFailure.unreachable(place)
      }
      report(.step(.importing))
      let importing = GraphCommand.importNodes(prepared.request)
      let command =
        compositeID.map { .subGraphCommand(nodeID: $0, command: importing) } ?? importing
      let landed = TransferLanded(
        projectPath: projectPath, nodeIDs: prepared.request.snapshot.nodes.map(\.id),
        sourceProject: bundle.manifest.contents.sourceProject,
        sourceNodeIDs: bundle.graphSnapshot.nodes.map(\.id))
      if let host {
        unconfirmed.setValue(
          UnconfirmedImport(
            request: prepared.request, command: command, host: host, landed: landed))
        try await hosted.deliver(prepared.request, command, projectPath, host)
        return .landed(landed)
      }
      do {
        try await client.send(.graphCommand(projectPath: projectPath, command: command))
      } catch {
        throw TransferFailure.daemonRefused(error)
      }
      return .landed(landed)
    }
  }

  /// Bundle → zip, shared by a card's Export Loop… and Copy Loop (`nodeIDs` names the
  /// loop, descendants ride along) and the background's Export All Loops… (`nil`).
  ///
  /// Export is read-only, so unlike import it never goes near the daemon: the graph in
  /// hand is the daemon's own latest broadcast, and memory logs are read straight off
  /// disk. A remote project's sessions are fetched from its host over ssh. A saved zip
  /// is revealed in Finder and a copied one lands on the pasteboard; the tray row says
  /// which.
  func exportBundle(
    from graph: LoopGraph, projectPath: String, nodeIDs: [UUID]?, suggestedName: String,
    to destination: BundleDestination
  ) -> Effect<Action> {
    .run { send in
      var chosen: URL?
      if destination == .savePanel {
        chosen = await MainActor.run { Self.chooseExportDestination(suggestedName: suggestedName) }
        guard chosen != nil else { return }
      }
      let job = TransferJob(
        verb: destination.verb, subject: suggestedName,
        work: Self.exportWork(
          graph: graph, projectPath: projectPath, nodeIDs: nodeIDs,
          suggestedName: suggestedName, chosen: chosen, destination: destination))
      await send(.transfer(.requested(job)))
    }
  }

  /// Fetch sessions → pack zip → reveal, place on the pasteboard, or leave it where a
  /// drag asked for it.
  static func exportWork(
    graph: LoopGraph, projectPath: String, nodeIDs: [UUID]?, suggestedName: String,
    chosen: URL?, destination: BundleDestination
  ) -> TransferJob.Work {
    { report in
      let persistence = ProjectPersistence(baseDirectory: SupportDirectory.url)
      let createdBy = NSUserName()
      let progress: TransferProgress = { report(.step($0)) }
      let bundle: GraphExportBundle? =
        if let nodeIDs {
          try await persistence.createExportBundle(
            for: nodeIDs, from: graph, projectPath: projectPath, createdBy: createdBy,
            progress: progress)
        } else {
          try await persistence.createFullGraphExportBundle(
            for: graph, projectPath: projectPath, createdBy: createdBy, progress: progress)
        }
      try Task.checkCancellation()
      guard let bundle, !bundle.graphSnapshot.nodes.isEmpty else {
        throw TransferFailure.nothingToExport
      }
      report(.step(.packing))
      let target: URL? =
        switch destination {
        case .savePanel: chosen
        case .clipboard, .cut: NodeClipboard.freshZipURL(named: suggestedName)
        case .file(let url):
          (try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true))
            .map { url }
        }
      guard let url = target, bundle.writeToZip(at: url.path) != nil
      else { throw TransferFailure.couldNotWrite }
      switch destination {
      case .savePanel:
        await MainActor.run { NSWorkspace.shared.activateFileViewerSelecting([url]) }
      case .clipboard:
        await MainActor.run { _ = NodeClipboard.place(url) }
      case .cut(let marker):
        @Dependency(\.nodeClipboard) var nodeClipboard
        await nodeClipboard.placeCut(url, marker)
      case .file:
        break
      }
      switch destination {
      case .clipboard, .cut: return .copied
      case .savePanel, .file: return .exported(url)
      }
    }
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
