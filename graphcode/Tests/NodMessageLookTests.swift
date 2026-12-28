import AppKit
import ComposableArchitecture
import Foundation
import GraphcodeKit
import SwiftUI
import Testing

@testable import graphcode

/// A chat with the person at the right and Nod at the left. `NOD_TEXT_SIZE` draws it at
/// another size, for a look at it; run it alone then, as the size is the whole app's.
@MainActor
@Suite
struct NodMessageLookTests {
  private var suffix = ""

  init() {
    guard
      let size = ProcessInfo.processInfo.environment["NOD_TEXT_SIZE"].flatMap({ Double($0) })
    else { return }
    NodTextSize.shared.step(by: size - NodTextSize.shared.points)
    suffix = "-\(Int(size))"
  }

  private func chat() -> NodLog {
    var log = NodLog(startingAt: Date().addingTimeInterval(-700))
    log.session()
    log.offers(
      "editMessage", "setMode", "undoEdits", "startFresh", "stopCommand", "sendQueuedNow",
      "editQueued", "removeQueued")
    log.user("Is `Option-Command-B` free?", id: "u1")
    log.turn(1)
    log.tool("t1", turn: 1, tool: "WebFetch", title: "https://swift.org/blog")
    log.say(
      "It is free, says [the list of shortcuts](https://swift.org/blog). The work is in "
        + "https://github.com/scgopi/GraphCode/pull/1169 since yesterday.\n\n"
        + "- It opens the side panel.\n- Nothing else in the app uses it.", turn: 1, id: "m1")
    log.endTurn(1, mark: "k1")
    log.user("Old words", id: "u2")
    log.turn(2)
    log.say("Old answer", turn: 2, id: "m2")
    log.endTurn(2, mark: "k2")
    log.rewound(from: 2, through: 2)
    log.user(
      "Then bind it to the side panel, and add it to the page about the keyboard. "
        + "The table there is sorted by what a key does, so keep it that way, "
        + "and say in one line that it can be changed in Settings.\n\nTell me when the tests pass.",
      id: "u3")
    log.turn(3)
    log.say("Bound, and the page lists it.", turn: 3, id: "m3")
    log.endTurn(3, mark: "k3")
    log.user("Run the whole suite", id: "u4")
    log.turn(4)
    log.hunk(
      "h1", turn: 4, file: "Shortcuts.swift", header: "@@ 1,2 @@", diff: " a\n+b", added: 1,
      removed: 0, auto: true)
    log.endTurn(4, mark: "k4", stopped: true, files: 1)
    return log
  }

  private func render(
    _ name: String, width: CGFloat, height: CGFloat = 1000, log: NodLog,
    slots: NodGraphSlots = NodGraphSlots(),
    configure: (inout NodChatFeature.State) -> Void = { _ in }
  ) async throws {
    var state = NodChatFeature.State(
      nodeID: UUID(), stateDirectory: URL(filePath: "/tmp/nod-look-unused"),
      loopTitle: "Shortcuts", loopType: .sketch)
    state.transcript = log.transcript
    configure(&state)
    let store = Store(initialState: state) {
      NodChatFeature()
    } withDependencies: {
      $0.nodClient = .replaying(log.records)
      $0.nodFiles.list = { _ in [] }
      $0.nodPullRequests.read = { all in
        Dictionary(uniqueKeysWithValues: all.map { ($0, "Merged") })
      }
    }
    let host = NSHostingView(
      rootView: NodChatPaneView(store: store, projectName: "graphcode")
        .environment(\.nodGraphSlots, slots)
        .frame(width: width, height: height).environment(\.colorScheme, .dark))
    host.appearance = NSAppearance(named: .darkAqua)
    host.frame = CGRect(x: 0, y: 0, width: width, height: height)
    for _ in 0..<6 {
      host.layoutSubtreeIfNeeded()
      try await Task.sleep(for: .milliseconds(80))
    }
    let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: rep)
    #expect(NodSetupRenderTests.distinctColours(rep) > 3)
    let folder = URL(fileURLWithPath: "/tmp/nod-chat-renders")
    guard FileManager.default.fileExists(atPath: folder.path) else { return }
    try #require(rep.representation(using: .png, properties: [:]))
      .write(to: folder.appendingPathComponent("look-\(name)\(suffix).png"))
  }

  @Test(arguments: [("wide", 1000.0), ("narrow", 420.0)])
  func thePersonIsAtTheRight(_ name: String, _ width: Double) async throws {
    let log = chat()
    let fork = NodForkMark(
      id: UUID(), title: "Shortcuts2",
      at: log.transcript.turns[1].startedAt.addingTimeInterval(1))
    try await render(
      name, width: width, height: width < 500 ? 1300 : 1000, log: log,
      slots: NodGraphSlots(forks: [fork]))
  }

  @Test
  func aMessageIsOpenToBeChanged() async throws {
    try await render("edit", width: 1000, log: chat()) {
      $0.editingMessage = NodMessageEdit(
        turn: 3, text: "Bind it to the side panel.", attachments: [])
      $0.folds["1.sources"] = true
    }
    try await render("earlier", width: 1000, log: chat()) { $0.shownVersions = [2: 2] }
  }

  @Test
  func aLongCommandCanBeStoppedWhileMoreWaits() async throws {
    var log = NodLog(startingAt: Date().addingTimeInterval(-60))
    log.session()
    log.offers("stopCommand", "sendQueuedNow", "editQueued", "removeQueued")
    log.user("Run the whole suite", id: "u1")
    log.turn(1)
    log.tool("t1", turn: 1, tool: "Bash", title: "swift test", status: nil)
    log.user("Only the panel's tests are enough", id: "u2", delivery: "steer")
    log.add("activity", ["line": "Running swift test"])
    try await render("stop", width: 1000, height: 420, log: log)
  }
}
