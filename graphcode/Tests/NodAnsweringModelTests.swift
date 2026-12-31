import AppKit
import ComposableArchitecture
import Foundation
import SwiftUI
import Testing

@testable import GraphcodeKit
@testable import graphcode

/// The chat names the model that answers, and the menu keeps what was picked.
@MainActor
@Suite(.serialized)
struct NodAnsweringModelTests {
  private func options(
    _ model: String, picked: String?, answering: String?, level: String? = "medium"
  ) -> [String: Any] {
    var fields: [String: Any] = [
      "model": model, "mode": "work", "efforts": ["low", "medium", "high"],
      "commands": ["setModel", "setEffort"],
      "levels": ["low", "medium", "high"],
    ]
    fields["pickedModel"] = picked
    fields["answeringModel"] = answering
    fields["level"] = level
    return fields
  }

  private func log(
    _ engine: String, _ model: String, picked: String?, answering: String?
  ) -> NodLog {
    var log = NodLog()
    log.session(model: model, engine: engine)
    log.add("options", options(model, picked: picked, answering: answering))
    return log
  }

  private func state(_ log: NodLog) -> NodChatFeature.State {
    var state = NodChatFeature.State(nodeID: UUID(), loopTitle: "Relay", loopType: .sketch)
    state.transcript = log.transcript
    return state
  }

  private struct Case: Sendable {
    var engine: String
    var model: String
    var picked: String
    var answering: String?
    var name: String
    var instead: String?
    var tick: String
  }

  private static let cases = [
    Case(
      engine: "copilot", model: "gpt-5.4-mini", picked: "gpt-5.4-mini", answering: "gpt-6-luna",
      name: "GPT-6 Luna", instead: "GPT-5.4 Mini", tick: "gpt-5.4-mini"),
    Case(
      engine: "copilot", model: "gpt-5.4-mini", picked: "gpt-5.4-mini",
      answering: "gpt-5.4-mini-2026-03-17", name: "GPT-5.4 Mini", tick: "gpt-5.4-mini"),
    Case(
      engine: "copilot", model: "claude-opus-5.5", picked: "claude-opus-5.5",
      answering: "claude-opus-5-5", name: "Claude Opus 5.5", tick: "claude-opus-5.5"),
    Case(
      engine: "copilot", model: "auto", picked: "auto", answering: "mai-code-2-flash",
      name: "Auto (MAI Code 2 Flash)", tick: "auto"),
    Case(
      engine: "copilot", model: "default", picked: "default", answering: "gpt-6-luna",
      name: "Auto (GPT-6 Luna)", tick: "auto"),
    Case(engine: "copilot", model: "auto", picked: "auto", name: "Auto", tick: "auto"),
    Case(
      engine: "codex", model: "gpt-6-sol", picked: "default", answering: "gpt-6-sol",
      name: "Auto (GPT-6 Sol)", tick: "default"),
    Case(
      engine: "antigravity", model: "gemini-3.8-flash", picked: "default",
      answering: "gemini-3.8-flash", name: "Auto (Gemini 3.8 Flash)", tick: "default"),
    Case(
      engine: "claude", model: "opus", picked: "opus", answering: "claude-sonnet-5-5-20260901",
      name: "Sonnet", instead: "Opus", tick: "opus"),
    Case(
      engine: "claude", model: "opus", picked: "opus", answering: "claude-opus-5-5",
      name: "Opus", tick: "opus"),
  ]

  @Test(arguments: cases.indices)
  func theButtonAndTheCardNameWhatAnswersAndTheTickStays(_ index: Int) throws {
    let one = Self.cases[index]
    let log = log(one.engine, one.model, picked: one.picked, answering: one.answering)
    let state = state(log)
    #expect(state.shownModel == .init(name: one.name, picked: one.instead))
    #expect(state.pickerFacts.inUse.model == one.tick)
    let card = NodCardDetail(NodSessionFold(records: log.records).cardState)
    #expect(card?.model == one.name)
  }

  @Test
  func theButtonFollowsAndANewPickWaitsForItsAnswer() async {
    var log = log("copilot", "auto", picked: "auto", answering: "gpt-6-luna")
    log.add("options", options("auto", picked: "auto", answering: "gpt-6-sol"))
    var chat = state(log)
    #expect(chat.shownModel.name == "Auto (GPT-6 Sol)")
    chat.chosenModel = "gpt-5.5"
    #expect(chat.shownModel == .init(name: "GPT-5.5"))
    chat.pendingPick = NodPick(engine: .codex, model: "default")
    #expect(chat.shownModel == .init(name: "Auto"))
  }

  @Test
  func theNameIsWorkedOutOncePerListAndNotWithEachPieceOfAnAnswer() {
    withCopilot(["auto", "o-next"]) {
      var log = log("copilot", "gpt-5.4-mini", picked: "gpt-5.4-mini", answering: "o-next")
      log.add("turnStarted", ["turn": 1, "origin": "user"])
      let before = NodModelCatalog.namesWorkedOut
      for piece in 0..<50 {
        log.say("piece \(piece)", turn: 1, id: "m1", final: false)
        #expect(
          state(log).shownModel.name == NodModelCatalog.copilotModel(id: "o-next").displayName)
      }
      #expect(NodModelCatalog.namesWorkedOut - before == 2, "the pick and the answer, once each")

      NodModelCatalog.discoveredCopilotModels = [
        NodModel(id: "o-next", displayName: "Renamed", family: .other, tier: .standard)
      ]
      #expect(state(log).shownModel.name == "Renamed", "a new list counts at once")
    }
  }

  @Test
  func anOlderNodIsShownAsBefore() {
    let codex = log("codex", "gpt-6-sol", picked: nil, answering: nil)
    #expect(state(codex).shownModel == .init(name: state(codex).shownModelName))
    #expect(state(codex).pickerFacts.inUse.model == "gpt-6-sol")
    let copilot = log("copilot", "default", picked: nil, answering: nil)
    #expect(NodCardDetail(NodSessionFold(records: copilot.records).cardState) == nil)
  }

  @Test
  func aCardFromAHostKeepsWhatAnswersAndAnOldHostsCardIsStillRead() throws {
    let log = log("copilot", "auto", picked: "auto", answering: "gpt-6-luna")
    let sent = try JSONEncoder().encode(NodSessionFold(records: log.records).cardState)
    #expect(
      NodCardDetail(try JSONDecoder().decode(NodCardState.self, from: sent))?.model
        == "Auto (GPT-6 Luna)")
    let old = Data(#"{"running":{"engine":"copilot","model":"gpt-6-sol"}}"#.utf8)
    #expect(
      NodCardDetail(try JSONDecoder().decode(NodCardState.self, from: old))?.model == "GPT-6 Sol")
  }

  @Test
  func theTooltipNamesThePickOnlyWhenItIsAnother() {
    func help(_ picked: String?) -> String {
      NodModelButton(
        choice: NodModelChoice(engine: .copilotSDK, model: "x"), name: "GPT-6 Luna",
        picked: picked, level: .medium, isOpen: false
      ) {}.help
    }
    let usual = "GPT-6 Luna, Medium\nFrom GitHub Copilot, on your Copilot plan"
    #expect(help(nil) == usual)
    #expect(help("GPT-5.4 Mini") == usual + "\nPicked: GPT-5.4 Mini")
  }

  @Test
  func theNarrowButtonDropsAutoAndThenTheMakersName() {
    let shown = NodModelButton.shown
    #expect(shown("Auto (Claude Opus 5.5)", .copilotSDK, true) == "Opus 5.5")
    #expect(shown("Auto (Claude Opus 5.5)", .copilotSDK, false) == "Auto (Claude Opus 5.5)")
    #expect(shown("Auto (GPT-6 Luna)", .codex, true) == "GPT-6 Luna")
    #expect(shown("Auto", .copilotSDK, true) == "Auto")
    let button = NodModelButton(
      choice: NodModelChoice(engine: .copilotSDK, model: "auto"), name: "Auto (GPT-6 Luna)",
      level: .medium, isCompact: true, isOpen: false
    ) {}
    #expect(button.help.hasPrefix("Auto (GPT-6 Luna), Medium\n"))
  }

  @Test
  func theMenuSaysWhatTheChatUsesAsTheButtonDoesAndSavesThePick() {
    var facts = state(log("copilot", "gpt-5.5", picked: "gpt-5.5", answering: "gpt-6-luna"))
      .pickerFacts
    facts.offers = [NodEngineOffer(engine: .copilotSDK, status: .signedIn, models: models)]
    var picker = NodModelPicker(facts: facts)
    #expect(picker.foot.newLoops?.detail.contains("GPT-5.5") == true)
    picker.open(.connect)
    #expect(picker.foot.line == "This chat still uses GPT-6 Luna, Medium, from GitHub Copilot")
  }

  // MARK: Only Auto

  private let models = ["gpt-5.5", "gpt-6-luna", "auto"].map {
    NodModelCatalog.copilotModel(id: $0)
  }

  private func withCopilot<Result>(
    _ listed: [String], off: [String] = [], _ body: () throws -> Result
  ) rethrows -> Result {
    let before = (
      NodModelCatalog.discoveredCopilotModels, NodModelCatalog.unavailableCopilotModels
    )
    defer {
      NodModelCatalog.discoveredCopilotModels = before.0
      NodModelCatalog.unavailableCopilotModels = before.1
    }
    NodModelCatalog.discoveredCopilotModels = listed.map { NodModelCatalog.copilotModel(id: $0) }
    NodModelCatalog.unavailableCopilotModels = off.map { NodModelCatalog.copilotModel(id: $0) }
    return try body()
  }

  private func offer(isSignedIn: Bool = true, hasFailed: Bool = false) -> NodEngineOffer {
    NodEngineOffers.offers(
      [.copilotSDK], programs: [:], hasCopilotFailed: hasFailed, isSignedIn: { _ in isSignedIn })[0]
  }

  @Test
  func theLineIsThereOnlyWhenCopilotNamedNothingButAuto() {
    #expect(
      NodModelCatalog.onlyAutoNote
        == "Copilot lists only Auto for your account. It may not have the other models.")
    withCopilot(["auto"]) {
      let offer = offer()
      #expect(offer.note == NodModelCatalog.onlyAutoNote)
      #expect(offer.models.count > 1, "the others can still be picked")
      #expect(self.offer(hasFailed: true).note == nil)
      #expect(self.offer(isSignedIn: false).note == nil)
    }
    withCopilot(["auto", "gpt-5.5"]) { #expect(offer().note == nil) }
    withCopilot(["auto"], off: ["gpt-5.5"]) { #expect(offer().note == nil) }
    withCopilot([]) { #expect(offer().note == nil) }
  }

  @Test
  func theCommandLineSaysTheSame() {
    func desk(_ isSignedIn: Bool?) -> NodModelAnswer {
      NodModelDesk(
        settings: NodSettings(), engines: [.claudeAgentSDK, .copilotSDK],
        signIns: isSignedIn.map { [.copilotSDK: $0] } ?? [:]
      ).answer(nil)
    }
    withCopilot(["auto"]) {
      #expect(desk(true).providers.map(\.note) == [nil, NodModelCatalog.onlyAutoNote])
      #expect(desk(nil).providers[1].note != nil)
      #expect(desk(false).providers[1].note == nil)
      let lines = GraphcodeCommand.render(desk(true)).split(separator: "\n").map(String.init)
      let line = lines.firstIndex(of: "  " + NodModelCatalog.onlyAutoNote)
      #expect(line.map { lines[$0 - 1].hasPrefix("copilot  ") } == true)
    }
    withCopilot(["auto", "gpt-5.5"]) {
      #expect(!GraphcodeCommand.render(desk(true)).contains("only Auto"))
    }
  }

  private func factsWithNote(usedUp: Bool = false) -> NodPickerFacts {
    let listed = NodModelCatalog.models(for: .copilotSDK)
    var facts = NodPickerFacts(
      offers: [
        NodEngineOffer(
          engine: .claudeAgentSDK, status: .signedIn,
          models: NodModelCatalog.models(for: .claudeAgentSDK)),
        NodEngineOffer(
          engine: .copilotSDK, status: .signedIn, models: listed, note: NodModelCatalog.onlyAutoNote
        ),
      ],
      engine: .copilotSDK, model: "auto", modelName: "Auto", picked: nil)
    if usedUp {
      facts.usedUp[.copilotSDK] = .some(Calendar.current.date(byAdding: .day, value: 2, to: Date()))
    }
    return facts
  }

  @Test
  func voiceOverReadsTheLineWhenTheTabOpens() {
    var said: [String] = []
    let menu = NodPickerModel(
      facts: factsWithNote(), actions: NodPickerActions(say: { said.append($0) }))
    menu.sayNote()
    #expect(said == [NodModelCatalog.onlyAutoNote])
    menu.open(.provider(.claudeAgentSDK))
    #expect(said.last?.contains("only Auto") == false)
    menu.sayNote()
    #expect(said.count == 2)
    menu.open(.provider(.copilotSDK))
    #expect(said.last?.hasPrefix("GitHub Copilot, ") == true)
    #expect(said.last?.hasSuffix(". " + NodModelCatalog.onlyAutoNote) == true)
  }

  // MARK: Drawn

  @discardableResult
  private func draw(_ name: String, _ size: CGSize, _ view: some View) async throws
    -> NSBitmapImageRep
  {
    let host = NSHostingView(
      rootView: view.frame(width: size.width, height: size.height)
        .background(NodStyle.paneBackground).environment(\.colorScheme, .dark))
    host.appearance = NSAppearance(named: .darkAqua)
    host.frame = CGRect(origin: .zero, size: size)
    let window = NSWindow(
      contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    defer { window.close() }
    for _ in 0..<4 {
      host.layoutSubtreeIfNeeded()
      try await Task.sleep(for: .milliseconds(80))
    }
    let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: rep)
    #expect(NodSetupRenderTests.distinctColours(rep) > 3)
    let folder = NodSetupRenderTests.directory.appending(path: "answering-model")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try #require(rep.representation(using: .png, properties: [:]))
      .write(to: folder.appending(path: "\(name).png"))
    return rep
  }

  /// How wide the model button and the mode button are when nothing is cut.
  private func ideal(_ name: String) -> CGFloat {
    NSHostingView(
      rootView: HStack(spacing: 2) {
        NodModelButton(
          choice: NodModelChoice(engine: .copilotSDK, model: "auto"), name: name, level: .medium,
          isOpen: false
        ) {}
        Button {
        } label: {
          NodChoiceLabel("Auto")
        }.buttonStyle(NodPickerFill(radius: 6))
      }
    ).fittingSize.width
  }

  /// Where the two buttons end, before the hint at the right.
  private func end(of picture: NSBitmapImageRep, before right: CGFloat = 488) -> CGFloat {
    let scale = CGFloat(picture.pixelsWide) / picture.size.width
    return stride(from: right, to: 60, by: -0.5).first { x in
      stride(from: 254, to: 266, by: 0.5).contains { y in
        (picture.colorAt(x: Int(x * scale), y: Int(y * scale))?.usingColorSpace(.sRGB)?
          .brightnessComponent ?? 0) > 0.45
      }
    } ?? 0
  }

  @Test(arguments: [false, true])
  func theButtonIsDrawn(isNarrow: Bool) async throws {
    let looks: [(String, String, String?)] = [
      ("pick-answers", "claude-opus-5.5", "claude-opus-5.5"),
      ("pick-differs", "gpt-5.4-mini", "claude-opus-5.5"),
      ("auto", "auto", "gpt-6-luna"), ("auto-long-name", "auto", "claude-opus-4.8-fast"),
      ("auto-before-the-first-answer", "auto", nil),
    ]
    for (name, picked, answering) in looks {
      var log = NodLog(startingAt: Date())
      log.session(model: picked, engine: "copilot")
      log.add("options", options(picked, picked: picked, answering: answering))
      log.add("turnStarted", ["turn": 1, "origin": "user"])
      log.say("The relay saves before it answers.", turn: 1, id: "m1")
      log.endTurn(1)
      let store = Store(initialState: state(log)) {
        NodChatFeature()
      } withDependencies: {
        $0.nodClient = .replaying(log.records)
      }
      let pane = NodChatPaneView(store: store, projectName: "graphcode")
        .environment(\.nodGraphSlots, NodGraphSlots(loops: { _ in [] }))
      let picture = try await draw(
        "button-\(name)-\(isNarrow ? "narrow" : "wide")",
        CGSize(width: isNarrow ? 380 : 760, height: 300), pane)
      guard name == "auto-long-name" else { continue }
      if isNarrow {
        let provider = NSHostingView(rootView: Text("Copilot · ").font(.nod(size: 12.5)))
          .fittingSize.width
        let whole = 56 + ideal("Opus 4.8 Fast") - provider - 8
        #expect(abs(end(of: picture, before: 312) - whole) < 4, "the provider goes, not the name")
      } else {
        #expect(end(of: picture) > 88 + ideal("Auto (Claude Opus 4.8 Fast)") - 20)
      }
    }
  }

  @Test(arguments: [false, true])
  func theLineIsDrawnAlsoBesideAUsedUpPlan(isNarrow: Bool) async throws {
    for usedUp in [false, true] {
      let size = NodModelPickerView.size(isNarrow: isNarrow)
      try await draw(
        "only-auto\(usedUp ? "-used-up" : "")-\(isNarrow ? "narrow" : "wide")", size,
        NodModelPickerView(
          model: NodPickerModel(
            facts: factsWithNote(usedUp: usedUp), actions: NodPickerActions(say: { _ in })),
          isNarrow: isNarrow))
    }
  }
}
