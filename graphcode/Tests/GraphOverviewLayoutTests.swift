import ComposableArchitecture
import Foundation
import GraphcodeKit
import IdentifiedCollections
import Testing

@testable import graphcode

/// Where a lane's cards land — the geometry half of the Graph view, split from
/// `GraphOverviewTests` so each stays inside swiftlint's body limit.
///
/// These are all statements about one thing: a graph has to stay readable as it grows.
/// A level is one column per depth — every loop the origin dot reaches, loose or not,
/// in the first — and every lane is drawn in a band of the same width so the folders
/// read as a table rather than a collage.
@Suite
struct GraphOverviewLayoutTests {
  private static let projectA = ProjectRef(path: "/tmp/project-a", name: "project-a")
  private static let projectB = ProjectRef(path: "/tmp/project-b", name: "project-b")

  @Test
  func everyLoopTheOriginReachesSharesTheFirstColumnHoweverManyThereAre() throws {
    // Reported: two loose loops, PrExplainer and Summary Fixes, read as two levels — the
    // loose block wrapped sideways once it ran past a few rows, so the overflow landed
    // where level 1 is drawn. A loop nothing hands off to is level 0, wired or loose.
    let root = LoopNode(title: "root")
    let downstream = LoopNode(title: "downstream")
    let loose = (0..<20).map { LoopNode(title: "loose-\($0)") }
    let overview = GraphOverview(graphs: [
      LoopGraph(
        project: Self.projectA,
        nodes: IdentifiedArray(uniqueElements: [root, downstream] + loose),
        edges: [LoopEdge(from: root.id, to: downstream.id)])
    ])

    let at = Dictionary(uniqueKeysWithValues: overview.loops.map { ($0.node.title, $0.position) })
    let rootAt = try #require(at["root"])
    let downstreamAt = try #require(at["downstream"])
    let looseCards = overview.loops.filter { $0.node.title.hasPrefix("loose") }
    #expect(Set(looseCards.map(\.position.x)) == [rootAt.x])
    #expect(Set(looseCards.map(\.position.y)).count == loose.count)
    #expect(downstreamAt.y == rootAt.y)
    #expect(downstreamAt.x > rootAt.x)
    let band = try #require(overview.folders.first).band
    #expect(
      overview.loops.allSatisfy {
        $0.position.y + GraphOverview.Metrics.card.height / 2 <= band.maxY
      })
  }

  @Test
  func aLevelIsOneColumnThatGrowsDownCentredOnItsParent() throws {
    // Reported: wrapping a busy level sideways put its overflow where the next level
    // should be, so the canvas stopped reading as depth from left to right.
    let parent = LoopNode(title: "parent")
    let children = (0..<14).map { LoopNode(title: "child-\($0)") }
    let overview = GraphOverview(graphs: [
      LoopGraph(
        project: Self.projectA,
        nodes: IdentifiedArray(uniqueElements: [parent] + children),
        edges: IdentifiedArray(
          uniqueElements: children.map { LoopEdge(from: parent.id, to: $0.id) }))
    ])

    let placed = overview.loops.filter { $0.node.title.hasPrefix("child") }
    #expect(placed.count == children.count)
    #expect(Set(placed.map(\.position.x)).count == 1)
    #expect(Set(placed.map(\.position.y)).count == children.count)
    let parentAt = try #require(overview.loops.first { $0.node.title == "parent" }?.position)
    #expect(placed.allSatisfy { $0.position.x > parentAt.x })
    let ys = placed.map(\.position.y)
    #expect(parentAt.y == ((ys.min() ?? 0) + (ys.max() ?? 0)) / 2)
    let band = overview.folders.first?.band ?? .zero
    #expect(placed.allSatisfy { $0.position.x + GraphOverview.Metrics.card.width / 2 <= band.maxX })
  }

  @Test
  func everyHandOffIsAColumnHoweverDeepTheChainRuns() throws {
    // Depth used to stop at four columns, so a fifth hand-off landed on top of the fourth.
    let chain = (0..<6).map { LoopNode(title: "step-\($0)") }
    let edges = zip(chain, chain.dropFirst()).map { LoopEdge(from: $0.id, to: $1.id) }
    let overview = GraphOverview(graphs: [
      LoopGraph(
        project: Self.projectA, nodes: IdentifiedArray(uniqueElements: chain),
        edges: IdentifiedArray(uniqueElements: edges))
    ])

    let at = Dictionary(uniqueKeysWithValues: overview.loops.map { ($0.node.title, $0.position) })
    let xs = (0..<6).compactMap { at["step-\($0)"]?.x }
    #expect(xs.count == 6)
    #expect(xs == xs.sorted() && Set(xs).count == 6)
    #expect(Set((0..<6).compactMap { at["step-\($0)"]?.y }).count == 1)
    let band = try #require(overview.folders.first).band
    #expect((xs.last ?? 0) + GraphOverview.Metrics.card.width / 2 <= band.maxX)
  }

  @Test
  func twoParentsFansStayInTheirOwnBlocksEachCentredOnItsParent() {
    let first = LoopNode(title: "first-parent")
    let second = LoopNode(title: "second-parent")
    var nodes = [first, second]
    var edges: [LoopEdge] = []
    for index in 0..<3 {
      let child = LoopNode(title: "first-child-\(index)")
      nodes.append(child)
      edges.append(LoopEdge(from: first.id, to: child.id))
    }
    for index in 0..<4 {
      let child = LoopNode(title: "second-child-\(index)")
      nodes.append(child)
      edges.append(LoopEdge(from: second.id, to: child.id))
    }
    let overview = GraphOverview(graphs: [
      LoopGraph(
        project: Self.projectA, nodes: IdentifiedArray(uniqueElements: nodes),
        edges: IdentifiedArray(uniqueElements: edges))
    ])

    func ys(of prefix: String) -> [CGFloat] {
      overview.loops.filter { $0.node.title.hasPrefix(prefix) }.map(\.position.y)
    }
    let firstFan = ys(of: "first-child")
    let secondFan = ys(of: "second-child")
    #expect((firstFan.max() ?? 0) < (secondFan.min() ?? 0))
    #expect(ys(of: "first-parent").first == ((firstFan.min() ?? 0) + (firstFan.max() ?? 0)) / 2)
    #expect(
      ys(of: "second-parent").first == ((secondFan.min() ?? 0) + (secondFan.max() ?? 0)) / 2)
    let childColumns = Set(
      overview.loops.filter { $0.node.title.contains("child") }.map(\.position.x))
    #expect(childColumns.count == 1)
  }

  @Test
  func aDepthCarryingSeveralRowsPushesTheNextOneFurtherOut() {
    // Several chains leaving one level fan their hand-offs across the same gap, and at
    // the ordinary width those curves bunch into a braid. Width is the cheap axis here —
    // the graph is read on a landscape monitor.
    func step(chains: Int) -> CGFloat {
      var nodes: [LoopNode] = []
      var edges: [LoopEdge] = []
      for index in 0..<chains {
        let root = LoopNode(title: "root-\(index)")
        let next = LoopNode(title: "next-\(index)")
        nodes += [root, next]
        edges.append(LoopEdge(from: root.id, to: next.id))
      }
      let overview = GraphOverview(graphs: [
        LoopGraph(
          project: Self.projectA, nodes: IdentifiedArray(uniqueElements: nodes),
          edges: IdentifiedArray(uniqueElements: edges))
      ])
      let at = Dictionary(
        uniqueKeysWithValues: overview.loops.map { ($0.node.title, $0.position.x) })
      return (at["next-0"] ?? 0) - (at["root-0"] ?? 0)
    }

    #expect(step(chains: 2) > step(chains: 1))
  }

  @Test
  func lanesKeepOneWidthSoTheyReadAsATableOfProjects() {
    // A wrapped lane is wider than an unwrapped one, and bands cut each to their own
    // contents read as a collage. The widest lane sets the width for all of them.
    let wide = (0..<20).map { LoopNode(title: "wide-\($0)") }
    let overview = GraphOverview(graphs: [
      LoopGraph(project: Self.projectA, nodes: IdentifiedArray(uniqueElements: wide)),
      LoopGraph(project: Self.projectB, nodes: [LoopNode(title: "alone")]),
    ])

    let widths = Set(overview.folders.map(\.band.width))
    #expect(widths.count == 1)
    #expect(overview.size.width >= (widths.first ?? 0))
  }
}
