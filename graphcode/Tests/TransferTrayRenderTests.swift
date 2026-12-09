import AppKit
import ComposableArchitecture
import Foundation
import SwiftUI
import Testing

@testable import GraphcodeKit
@testable import graphcode

/// The transfer tray drawn headless in each state, light and dark, for review. PNGs land
/// in the repo's `.build/transfer-tray-renders`; every render must draw something.
@MainActor
@Suite
struct TransferTrayRenderTests {
  private static let outputDirectory = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent(".build/transfer-tray-renders", isDirectory: true)

  private func render<V: View>(_ name: String, width: CGFloat, height: CGFloat, _ view: V)
    throws
  {
    for scheme in [ColorScheme.light, .dark] {
      let host = NSHostingView(
        rootView:
          view
          .frame(width: width, height: height, alignment: .bottom)
          .background(Color(nsColor: .windowBackgroundColor))
          .environment(\.colorScheme, scheme))
      host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
      host.frame = CGRect(x: 0, y: 0, width: width, height: height)
      host.layoutSubtreeIfNeeded()
      let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
      host.cacheDisplay(in: host.bounds, to: rep)
      #expect(Self.distinctColours(in: rep) > 3, "\(name) drew nothing")
      try FileManager.default.createDirectory(
        at: Self.outputDirectory, withIntermediateDirectories: true)
      let png = try #require(rep.representation(using: .png, properties: [:]))
      let suffix = scheme == .dark ? "dark" : "light"
      try png.write(to: Self.outputDirectory.appendingPathComponent("\(name)-\(suffix).png"))
    }
  }

  private static func distinctColours(in rep: NSBitmapImageRep) -> Int {
    var seen = Set<String>()
    for x in stride(from: 0, to: rep.pixelsWide, by: 7) {
      for y in stride(from: 0, to: rep.pixelsHigh, by: 5) {
        if let colour = rep.colorAt(x: x, y: y) {
          seen.insert(
            String(
              format: "%.2f-%.2f-%.2f", colour.redComponent, colour.greenComponent,
              colour.blueComponent))
        }
      }
    }
    return seen.count
  }

  private func tray(_ transfers: [TransferTrayFeature.Transfer]) -> TransferTrayView {
    TransferTrayView(
      store: Store(
        initialState: TransferTrayFeature.State(
          transfers: IdentifiedArray(uniqueElements: transfers))
      ) { EmptyReducer<TransferTrayFeature.State, TransferTrayFeature.Action>() })
  }

  private func transfer(
    _ verb: TransferJob.Verb, _ subject: String, into destination: String? = nil,
    loops: Int? = nil, _ phase: TransferTrayFeature.Transfer.Phase
  ) -> TransferTrayFeature.Transfer {
    var transfer = TransferTrayFeature.Transfer(
      job: TransferJob(verb: verb, subject: subject, destination: destination) { _ in .copied })
    transfer.phase = phase
    transfer.loopCount = loops
    return transfer
  }

  @Test
  func inProgress() throws {
    try render(
      "1-in-progress", width: 720, height: 150,
      tray([
        transfer(.copy, "Lead", .running(.fetchingSessions(done: 2, total: 5))),
        transfer(
          .paste, "box", into: "ssh://box", loops: 3,
          .running(.installingSessions(done: 1, total: 3))),
      ]))
  }

  @Test
  func succeeded() throws {
    try render(
      "2-succeeded", width: 720, height: 150,
      tray([
        transfer(.copy, "Lead", .succeeded(.copied)),
        transfer(
          .paste, "box", into: "ssh://box", loops: 3,
          .succeeded(.landed(TransferLanded(projectPath: "ssh://me@box/srv", nodeIDs: [UUID()])))),
      ]))
  }

  @Test
  func failed() throws {
    try render(
      "3-failed", width: 720, height: 160,
      tray([
        transfer(.paste, "box", into: "ssh://box", .failed(.unreachable("ssh://box"))),
        transfer(.paste, "app", into: "app", .failed(.nothingToPaste)),
      ]))
  }

  @Test
  func placeholderCardOnTheCanvas() throws {
    let view = ZStack {
      Theme.canvasBackground
      TransferGhostCard()
    }
    try render("4-placeholder", width: 320, height: 150, view)
  }
}
