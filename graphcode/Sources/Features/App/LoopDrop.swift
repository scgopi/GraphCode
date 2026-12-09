import Foundation
import GraphcodeKit
import UniformTypeIdentifiers

/// What a dragged sidebar row carries: which loop, from which folder.
struct LoopDragPayload: Codable, Equatable, Hashable, Sendable {
  var projectPath: String
  var nodeID: UUID
}

/// Where a loop row was let go: a folder row (or that folder's canvas background) or a
/// loop row (or that loop's canvas card).
enum LoopDropTarget: Equatable, Hashable, Sendable {
  case folder(String)
  case loop(UUID, in: String)

  var projectPath: String {
    switch self {
    case .folder(let path), .loop(_, let path): path
    }
  }
}

/// A loop (with everything descended from it) travelling between two folders through
/// an export zip: exported from `sourcePath`, imported into `targetPath`, and — for a
/// move — deleted from the source only once the import has succeeded.
struct LoopTransfer: Equatable, Sendable {
  var id: UUID
  var sourcePath: String
  var rootID: UUID
  /// The loop and its descendants, exactly the set its export carries — what a move
  /// deletes from the source.
  var nodeIDs: [UUID]
  var title: String
  var targetPath: String
  var parentID: UUID?
  var isMove: Bool
  var zipURL: URL
}

enum LoopDropRefusal: Equatable, Sendable {
  case ontoItself
  case ontoDescendant
  case alreadyThere
  case missing
  case globalGraph
}

enum LoopDropPlan: Equatable, Sendable {
  /// Same folder: re-parent in place — EdgeRewire's verb. `nil` is the folder's top level.
  case reparent(UUID, under: UUID?, in: String)
  case transfer(LoopTransfer)
  case refused(LoopDropRefusal)
}

enum LoopDropPlanner {
  /// A plain drag moves the loop and ⌥ copies it, as Finder does inside one disk: a loop
  /// dragged to another folder is usually being relocated, and a copy left behind would
  /// keep running beside the one that arrived.
  static func movesDrop(optionHeld: Bool) -> Bool { !optionHeld }

  /// Decides what dropping `payload` on `target` does: across folders a move or a copy
  /// (`movesDrop`); inside one folder a loop row adopts the dragged loop
  /// whichever was held. A loop can never land on itself or under its own descendant.
  static func plan(
    _ payload: LoopDragPayload, onto target: LoopDropTarget, move: Bool,
    graphs: [String: LoopGraph], transferID: UUID, zipFolder: URL
  ) -> LoopDropPlan {
    guard let source = graphs[payload.projectPath],
      let node = source.nodes[id: payload.nodeID],
      let destination = graphs[target.projectPath]
    else { return .refused(.missing) }
    if source.isGlobal || destination.isGlobal { return .refused(.globalGraph) }

    let subtree = transferredNodeIDs(of: node.id, in: source)
    let sameFolder = payload.projectPath == target.projectPath
    let parentID: UUID?
    switch target {
    case .folder:
      parentID = nil
    case .loop(let targetID, _):
      guard destination.nodes[id: targetID] != nil else { return .refused(.missing) }
      if sameFolder {
        if targetID == node.id { return .refused(.ontoItself) }
        if subtree.contains(targetID) { return .refused(.ontoDescendant) }
      }
      parentID = targetID
    }

    if sameFolder {
      let currentParent = source.edges.first { $0.to == node.id }?.from
      switch target {
      case .loop(let targetID, _):
        if currentParent == targetID { return .refused(.alreadyThere) }
        return .reparent(node.id, under: targetID, in: payload.projectPath)
      case .folder where move:
        if currentParent == nil { return .refused(.alreadyThere) }
        return .reparent(node.id, under: nil, in: payload.projectPath)
      case .folder:
        break
      }
    }

    return .transfer(
      LoopTransfer(
        id: transferID, sourcePath: payload.projectPath, rootID: node.id,
        nodeIDs: subtree, title: node.title, targetPath: target.projectPath,
        parentID: parentID, isMove: move && !sameFolder,
        zipURL: zipFolder.appendingPathComponent(transferID.uuidString, isDirectory: true)
          .appendingPathComponent(NodeClipboard.fileName(for: node.title))))
  }

  /// The loop and everything descended from it, by the same two relationships its
  /// export follows — drawn edges out of a node and `createdBy` custody — root first.
  static func transferredNodeIDs(of rootID: UUID, in graph: LoopGraph) -> [UUID] {
    var ordered: [UUID] = [rootID]
    var seen: Set<UUID> = [rootID]
    var index = 0
    while index < ordered.count {
      let id = ordered[index]
      index += 1
      let children =
        graph.edges.filter { $0.from == id }.map(\.to)
        + graph.nodes.filter { $0.createdBy == id }.map(\.id)
      for child in children where graph.nodes[id: child] != nil && seen.insert(child).inserted {
        ordered.append(child)
      }
    }
    return ordered
  }

  static let zipFolder = FileManager.default.temporaryDirectory
    .appendingPathComponent("GraphCode Transfers", isDirectory: true)
}

extension UTType {
  /// A loop row in flight inside the app. Finder never sees it: it gets the zip.
  static let graphcodeLoop = UTType(exportedAs: "dev.graphcode.loop-reference", conformingTo: .data)
}

/// The drag in progress. A drop target has to say "yes", "no" or "move" while the
/// pointer hovers, and an `NSItemProvider` only hands its payload over asynchronously
/// once dropped — so the row that starts a drag records it here for targets to read.
@MainActor
enum LoopDragSession {
  static var current: LoopDragPayload?
}
