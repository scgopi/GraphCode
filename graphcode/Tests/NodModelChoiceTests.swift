import Foundation
import Testing

@testable import GraphcodeKit

struct NodModelChoiceTests {
  static func desk(
    _ settings: NodSettings = NodSettings(),
    signIns: [NodEngine: Bool] = [.claudeAgentSDK: true, .copilotSDK: true]
  ) -> NodModelDesk {
    NodModelDesk(
      settings: settings, engines: [.claudeAgentSDK, .copilotSDK, .codex, .antigravity],
      signIns: signIns)
  }

  static func answerWithOneSwitchedOff(_ wish: NodWish? = nil) -> NodModelAnswer {
    var answer = desk().answer(wish)
    answer.providers[1].switchedOff = [.init(id: "o-off", name: "O Off")]
    answer.providers[1].note = NodModelCatalog.onlyAutoNote
    return answer
  }

  private func create(_ options: String...) throws -> (NodeDraft, NodWish?) {
    NodAvailabilityTests.letTasksDecide
    let command = try NodRuntimeLocator.$rampHere.withValue(true) {
      try GraphcodeCommand.parse(
        ["node", "create", "/p", "--title", "A", "--type", "goal", "--goal", "g"] + options)
    }
    guard case .createNode(_, let draft, _, let wish) = command else {
      throw GraphcodeCommand.ParseError.invalidDraft
    }
    return (draft, wish)
  }

  @Test
  func aWishComesToOneExactModel() {
    let answer = Self.desk().answer(
      NodWish(provider: "copilot", model: "gpt-5.5", loopType: .goalBased))
    #expect(answer.pick == NodPick(engine: .copilotSDK, model: "gpt-5.5"))
    #expect(answer.refusal == nil)
  }

  /// A pick without a model is passed over at the start.
  @Test
  func aProviderAloneStillNamesAModel() throws {
    let pick = try #require(
      Self.desk().answer(NodWish(provider: "copilot", loopType: .goalBased)).pick)
    #expect(pick.engine == .copilotSDK && pick.model == "auto")
    let start = NodSettings().start(for: .goalBased, picked: pick)
    #expect(start.engine == .copilotSDK && start.reason == .pickedForThisLoop)
  }

  @Test
  func aTierIsThatProvidersOwn() {
    let answer = Self.desk().answer(
      NodWish(provider: "claude", model: "capable", loopType: .goalBased))
    #expect(answer.pick?.model == "opus")
  }

  @Test
  func anUnknownModelNamesThePossibleOnes() {
    let answer = Self.desk().answer(
      NodWish(provider: "claude", model: "nope", loopType: .goalBased))
    #expect(answer.pick == nil)
    #expect(answer.refusal?.contains("opus, sonnet, haiku") == true)
  }

  @Test
  func aModelOfAnotherProviderNamesThatProvider() {
    let answer = Self.desk().answer(NodWish(model: "gpt-5.5", loopType: .goalBased))
    #expect(answer.pick == nil)
    #expect(answer.refusal?.contains("--provider copilot") == true)
  }

  @Test(arguments: ["codex", "antigravity"])
  func aProviderThatIsOffIsRefused(_ provider: String) {
    let answer = Self.desk().answer(NodWish(provider: provider, loopType: .goalBased))
    #expect(answer.pick == nil)
    #expect(answer.refusal?.contains("switched off") == true)
    #expect(answer.refusal?.contains("claude, copilot") == true)
  }

  @Test
  func signedOutRefusesAndUnknownOnlyWarns() {
    let wish = NodWish(provider: "copilot", loopType: .goalBased)
    let signedOut = Self.desk(signIns: [.claudeAgentSDK: true, .copilotSDK: false]).answer(wish)
    #expect(signedOut.pick == nil && signedOut.refusal?.contains("not signed in") == true)
    let unknown = Self.desk(signIns: [:]).answer(wish)
    #expect(unknown.pick != nil && unknown.warnings.contains { $0.contains("not known") })
  }

  @Test
  func anUnknownLevelIsRefused() {
    let answer = Self.desk().answer(
      NodWish(provider: "claude", model: "opus", level: "huge", loopType: .goalBased))
    #expect(answer.pick == nil && answer.refusal?.contains("no level huge") == true)
  }

  @Test
  func theOptionsAreOnlyForNod() throws {
    let (draft, wish) = try create(
      "--backend", "nod", "--provider", "copilot", "--model", "gpt-5.5", "--level", "high")
    #expect(draft.nodPick == nil && draft.modelTier == nil)
    #expect(
      wish
        == NodWish(provider: "copilot", model: "gpt-5.5", level: "high", loopType: .goalBased))
    #expect(try create("--backend", "nod", "--model", "fast").1 == nil)
    #expect(try create("--backend", "nod").1 == nil)
    #expect(throws: GraphcodeCommand.ParseError.onlyForNod("--provider")) {
      try create("--provider", "copilot")
    }
    #expect(throws: GraphcodeCommand.ParseError.invalidValue(argument: "--model", value: "opus")) {
      try create("--backend", "codex", "--model", "opus")
    }
  }

  @Test
  func aPickThatIsGoneIsSaidOnlyWhenItIsNotUsed() {
    var node = LoopNode(title: "A", loopType: .goalBased, backend: .nod)
    let settings = NodSettings()
    node.nodPick = NodPick(engine: .claudeAgentSDK, model: "opus")
    #expect(settings.missedPick(of: node, startingOn: settings.start(for: node)) == nil)
    node.nodPick = NodPick(engine: .claudeAgentSDK, model: "gone")
    #expect(settings.missedPick(of: node, startingOn: settings.start(for: node)) == "gone")
  }

  @Test(arguments: [LoopType.sketch, .turnBased, .goalBased, .timeBased])
  func aLoopStartsOnWhatWasAcceptedAlsoInsideAComposite(_ type: LoopType) throws {
    var settings = NodSettings()
    settings.compositeChildModel = "haiku"
    for engine in ["claude", "copilot", "codex", "antigravity"] {
      let wish = NodWish(provider: engine, loopType: type)
      guard let pick = Self.desk(settings).answer(wish).pick else { continue }
      let inner = NodeDraft(title: "In", loopType: type, backend: .nod, nodPick: pick).makeNode()
      var graph = LoopGraph(project: ProjectRef(path: "/p", name: "p"))
      graph.nodes.append(inner)
      for node in [inner, try #require(graph.reIdentified().nodes.first)] {
        let start = settings.start(for: node)
        #expect(start.engine == pick.engine && start.model.id == pick.model)
        #expect(settings.missedPick(of: node, startingOn: start) == nil)
      }
    }
  }

  @Test
  func signInsHoldYesOrNoForTheOwnerAlone() throws {
    let directory = URL(fileURLWithPath: "/tmp/gc-signins-\(UUID().uuidString.prefix(8))")
    defer { try? FileManager.default.removeItem(at: directory) }
    NodSignIns.note(true, .claudeAgentSDK, in: directory)
    NodSignIns.note(false, .copilotSDK, in: directory)
    #expect(NodSignIns.read(in: directory) == [.claudeAgentSDK: true, .copilotSDK: false])
    let file = NodSignIns.file(in: directory)
    let rights = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions]
    #expect(rights as? Int == 0o600)
  }
}
