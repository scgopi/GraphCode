import GraphcodeKit
import SwiftUI

/// What the transfer tray puts on a folder canvas: a dashed placeholder where a paste or
/// import will land, and a ring around loops a tray row was clicked to reveal.
extension ProjectCanvasView {
  @ViewBuilder
  var transferLandingLayer: some View {
    let landings = store.transferLandings.filter { $0.compositeID == store.openCompositeID }
    ForEach(Array(landings.enumerated()), id: \.element.id) { index, landing in
      TransferGhostCard()
        .position(
          ProjectFeature.landingCentre(
            under: landing.parentID, in: store.canvasGraph, positions: store.nodePositions,
            stackedBelow: index))
    }
  }

  var transferRevealLayer: some View {
    ForEach(Array(store.revealedNodeIDs), id: \.self) { id in
      if let centre = store.nodePositions[id] {
        RoundedRectangle(cornerRadius: LoopCardView.Metrics.radius + 4, style: .continuous)
          .strokeBorder(Color.accentColor, lineWidth: 2.5)
          .frame(
            width: LoopCardView.Metrics.size.width + 12,
            height: LoopCardView.Metrics.size.height + 12
          )
          .position(centre)
          .allowsHitTesting(false)
          .transition(.opacity)
      }
    }
  }
}

extension ProjectFeature {
  /// Where a landing's placeholder sits: below the parent's existing children (one
  /// column right of the parent when it has none), or below everything at the top
  /// level. `stackedBelow` keeps two landings aimed at the same place from overlapping.
  static func landingCentre(
    under parentID: UUID?, in graph: LoopGraph, positions: [UUID: CGPoint], stackedBelow: Int
  ) -> CGPoint {
    let metrics = LaneLayout.Metrics.self
    let stack = CGFloat(stackedBelow) * metrics.rowHeight
    if let parentID, let parent = positions[parentID] {
      let childIDs = Set(
        graph.edges.filter { $0.from == parentID }.map(\.to)
          + graph.nodes.filter { $0.createdBy == parentID }.map(\.id))
      let children = childIDs.compactMap { positions[$0] }
      guard let lowest = children.max(by: { $0.y < $1.y }) else {
        return CGPoint(x: parent.x + metrics.depthWidth, y: parent.y + stack)
      }
      return CGPoint(x: lowest.x, y: lowest.y + metrics.rowHeight + stack)
    }
    let placed = graph.nodes.compactMap { positions[$0.id] }
    guard let lowest = placed.map(\.y).max() else {
      return CGPoint(x: metrics.origin.x, y: metrics.origin.y + stack)
    }
    return CGPoint(x: metrics.origin.x, y: lowest + metrics.rowHeight + stack)
  }
}

/// The placeholder itself: a card-sized dashed outline with a spinner, standing in for
/// loops that are still on their way.
struct TransferGhostCard: View {
  var body: some View {
    RoundedRectangle(cornerRadius: LoopCardView.Metrics.radius, style: .continuous)
      .strokeBorder(
        Color.white.opacity(0.35), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4])
      )
      .background(
        RoundedRectangle(cornerRadius: LoopCardView.Metrics.radius, style: .continuous)
          .fill(Color.white.opacity(0.03))
      )
      .overlay {
        HStack(spacing: 8) {
          ProgressView().controlSize(.small)
          Text("Arriving…")
            .font(.callout)
            .foregroundStyle(.white.opacity(0.6))
        }
      }
      .frame(width: LoopCardView.Metrics.size.width, height: LoopCardView.Metrics.size.height)
      .allowsHitTesting(false)
  }
}
