import ComposableArchitecture
import Foundation

/// The pasteboard's cut marker, behind a dependency so a reducer test never reads or
/// clears the real general pasteboard.
struct NodeClipboardClient: Sendable {
  var cutMarker: @Sendable () async -> NodeClipboard.CutMarker?
  var clearCut: @Sendable (NodeClipboard.CutMarker) async -> Void
}

extension NodeClipboardClient: DependencyKey {
  static let liveValue = Self(
    cutMarker: { await MainActor.run { NodeClipboard.cutMarker() } },
    clearCut: { cut in await MainActor.run { NodeClipboard.clearCut(cut) } })

  static let testValue = Self(cutMarker: { nil }, clearCut: { _ in })
}

extension DependencyValues {
  var nodeClipboard: NodeClipboardClient {
    get { self[NodeClipboardClient.self] }
    set { self[NodeClipboardClient.self] = newValue }
  }
}
