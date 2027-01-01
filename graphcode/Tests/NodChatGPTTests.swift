import ComposableArchitecture
import Foundation
import GraphcodeKit
import Testing

@testable import graphcode

/// Signing in with ChatGPT, against a stand-in for graphcoded.
@MainActor
@Suite
struct NodChatGPTTests {
  final class StandIn: @unchecked Sendable {
    var account: ChatGPTAccount?
    var answer: Result<ChatGPTAccount, ChatGPTError> = .success(
      ChatGPTAccount(email: "ada@example.com", canUsePlan: true))
    var asked: [String] = []
    var reads = 0
    /// The person has not finished in the browser yet.
    var isWaiting = false
    var pages = ["https://auth.openai.com/x"]
    var isRevoked = true

    var client: ChatGPTClient {
      ChatGPTClient(
        account: {
          self.reads += 1
          return self.account
        },
        signIn: { asNew, open in
          self.asked.append(asNew ? "new" : "same")
          for page in self.pages { await open(URL(string: page)!) }
          while self.isWaiting { try await Task.sleep(for: .milliseconds(5)) }
          self.account = try self.answer.get()
          return try self.answer.get()
        },
        signOut: {
          self.asked.append("out")
          self.account = nil
          return self.isRevoked ? .revoked : .notConfirmed
        })
    }
  }

  @Test
  func continueWithChatGPT() async {
    await NodEngine.$offeredOverride.withValue(NodEngine.allCases) {
      let chatGPT = StandIn()
      let (opened, seen) = (LockIsolated<[URL]>([]), LockIsolated(false))
      @MainActor func model() -> NodSetupModel {
        Self.setup(
          .notSignedIn, box: .init(), chatGPT: chatGPT, seen: seen,
          open: { url in opened.withValue { $0.append(url) } })
      }
      let first = model()
      first.startChatGPTSignIn()
      await first.waitForChatGPTSignIn()
      #expect(opened.value == [URL(string: "https://auth.openai.com/x")!])
      #expect(first.isSignedIn(.codex) && first.chatGPTAccount?.email == "ada@example.com")
      #expect(first.chatGPTPhase == .idle && first.showsPlanNote)
      first.closePlanNote()
      #expect(!first.showsPlanNote)

      let second = model()
      second.startChatGPTSignIn(asNew: true)
      await second.waitForChatGPTSignIn()
      #expect(!second.showsPlanNote && chatGPT.asked == ["same", "new"])

      chatGPT.isRevoked = false
      await second.signOutOfChatGPT()
      #expect(!second.isSignedIn(.codex) && second.chatGPTAccount == nil)
      #expect(second.offersAnotherChatGPT)
      guard case .failed(let words) = second.chatGPTPhase else {
        Issue.record("an end OpenAI did not confirm is not said")
        return
      }
      #expect(words.contains("did not confirm"))
    }
  }

  @Test
  func aSecondPageIsOpenedTooAndNoneAfterCancel() async throws {
    try await NodEngine.$offeredOverride.withValue(NodEngine.allCases) {
      let chatGPT = StandIn()
      chatGPT.pages = ["https://auth.openai.com/1", "https://auth.openai.com/2"]
      chatGPT.isWaiting = true
      let opened = LockIsolated<[String]>([])
      let model = Self.setup(
        .notSignedIn, box: .init(), chatGPT: chatGPT,
        open: { url in opened.withValue { $0.append(url.lastPathComponent) } })
      model.startChatGPTSignIn()
      while opened.value.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
      #expect(model.chatGPTPhase == .waiting(URL(string: "https://auth.openai.com/2")!))
      model.cancelChatGPTSignIn()
      await model.waitForChatGPTSignIn()
      #expect(opened.value == ["1", "2"] && model.chatGPTPhase == .idle)
      #expect(model.offersAnotherChatGPT)

      chatGPT.isWaiting = false
      chatGPT.pages = ["https://auth.openai.com/3"]
      model.startChatGPTSignIn(asNew: true)
      await model.waitForChatGPTSignIn()
      #expect(chatGPT.asked == ["same", "new"] && model.isSignedIn(.codex))
    }
  }

  @Test(arguments: [
    NodEngineOffer.Status.notInstalled, .notSignedIn, .tooNew(version: "9", tested: "1"),
  ])
  func setupLeavesTheProviderThatWorks(_ status: NodEngineOffer.Status) async {
    await NodEngine.$offeredOverride.withValue(NodEngine.allCases) {
      let box = NodSetupRenderTests.Box()
      box.settings.switchEngine(to: .copilotSDK)
      box.settings.rememberPick("gpt-5.6", on: .copilotSDK)
      let before = box.settings
      let chatGPT = StandIn()
      let model = Self.setup(status, box: box, chatGPT: chatGPT)
      for engine in [NodEngine.codex, .antigravity] {
        model.beginSetup()
        model.selectEngine(engine)
        await model.checkPrograms()
        #expect(box.settings.engine == engine)
        model.endSetup()
        #expect(box.settings == before)
      }
      model.beginSetup()
      model.selectEngine(.codex)
      chatGPT.account = ChatGPTAccount(email: nil, canUsePlan: true)
      await model.checkPrograms()
      model.endSetup()
      #expect(box.settings.engine == .codex)
    }
  }

  @Test
  func launchStartsAProgramOnlyForWhoUsesOne() async {
    func asks(_ change: (inout NodSettings) -> Void) async -> Bool {
      var settings = NodSettings()
      change(&settings)
      let isAsked = LockIsolated(false)
      await NodEngineOffers.refreshAtLaunch(settings) { isAsked.setValue(true) }
      return isAsked.value
    }
    #expect(await !asks { _ in })
    #expect(await !asks { $0.rememberPick("gpt-5.6", on: .copilotSDK) })
    #expect(await asks { $0.switchEngine(to: .antigravity) })
    #expect(await asks { $0.rememberPick("gpt-5.6-luna", on: .codex) })
    #expect(await asks { $0.setDefault("gpt-5.6-luna", on: .codex, for: .sketch) })
  }

  @Test(arguments: [
    (NodEngine.copilotSDK, "Copilot"), (.codex, "Codex"), (.antigravity, "Antigravity"),
    (.claudeAgentSDK, "Claude"),
  ])
  func autoSaysWhoDecidesWhenToAsk(_ engine: NodEngine, _ name: String) {
    let words = NodChatMode.auto.detail(on: engine)
    #expect(words.hasPrefix("Works on its own, \(name) decides when to ask"))
    #expect(words.contains("can cost a little extra on your key") == (engine == .claudeAgentSDK))
  }

  @Test func autoSaysThatProviderAsksNothingOnlyWhereThatIsSo() {
    for (engine, page) in [
      (NodEngine.copilotSDK, "Copilot CLI"), (.antigravity, "Antigravity"),
    ] {
      let words = NodChatMode.auto.detail(on: engine, asksNothing: true)
      #expect(words.hasPrefix("Runs everything without asking."))
      #expect(words.contains("Settings › Agents › \(page)"))
    }
    for engine in [NodEngine.codex, .claudeAgentSDK] {
      #expect(
        NodChatMode.auto.detail(on: engine, asksNothing: true)
          == NodChatMode.auto.detail(on: engine))
    }
    #expect(GraphcodeSettings().asksNothingInNod(on: .copilotSDK))
    #expect(GraphcodeSettings(copilotPermissions: .yoloAutopilot).asksNothingInNod(on: .copilotSDK))
    #expect(!GraphcodeSettings(copilotPermissions: .ask).asksNothingInNod(on: .copilotSDK))
    #expect(!GraphcodeSettings(copilotPermissions: .allowTools).asksNothingInNod(on: .copilotSDK))
    #expect(GraphcodeSettings().asksNothingInNod(on: .antigravity))
    #expect(!GraphcodeSettings(antigravityPermissions: .ask).asksNothingInNod(on: .antigravity))
    #expect(!GraphcodeSettings(antigravityPermissions: .auto).asksNothingInNod(on: .antigravity))
    #expect(CLIAgentSettingsPane.nodNote(for: .copilotCLI) == CLIAgentSettingsPane.copilotInNod)
    #expect(
      CLIAgentSettingsPane.nodNote(for: .antigravity)
        == "Nod follows this in Auto with Antigravity: with Skip permissions it asks nothing, "
        + "otherwise Antigravity decides when to ask.")
    let limits: [(inout NodSettings) -> Void] = [
      { $0.shell = .never }, { $0.network = .never }, { $0.messagesOtherLoops = .never },
      { $0.messagesOtherLoops = .draftForMe },
    ]
    for limit in limits {
      var settings = GraphcodeSettings()
      limit(&settings.nod)
      #expect(!settings.asksNothingInNod(on: .copilotSDK))
      #expect(!settings.asksNothingInNod(on: .antigravity))
    }
    #expect(NodSettings.EditPolicy.auto.explanation.contains("write outside the worktree"))
  }

  @Test func autoSaysThatItAsksWhereGraphCodesOwnFolderIs() {
    for engine in [NodEngine.copilotSDK, .codex, .antigravity, .claudeAgentSDK] {
      let words = NodChatMode.auto.detail(
        on: engine, asksNothing: true, holdsOwnFolder: true)
      #expect(words == "Asks you in this folder, because GraphCode's own settings are in it")
    }
  }

  @Test func aProjectHoldsGraphCodesOwnFolder() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("own-\(UUID())", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let home = root.appendingPathComponent("home").path
    for folder in ["home/.graphcode-second", "home/project", "home/.graphcoder", "away", "kept"] {
      try FileManager.default.createDirectory(
        at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
    }
    func holds(_ project: String, support: String = "away/.graphcode") -> Bool {
      NodOwnFolders.lie(
        in: root.appendingPathComponent(project).path, home: home,
        support: root.appendingPathComponent(support).path)
    }
    #expect(holds("home"))
    #expect(holds("home/.graphcode-second"))
    #expect(holds("away"), "also before it is there")
    #expect(holds(""))
    #expect(!holds("home/project"))
    #expect(!holds("home/.graphcoder"))
    #expect(!holds("nowhere"))

    try FileManager.default.createSymbolicLink(
      at: root.appendingPathComponent("home/project/mine"),
      withDestinationURL: root.appendingPathComponent("kept"))
    #expect(holds("home/project", support: "home/project/mine"))
    #expect(holds("kept", support: "home/project/mine"))
  }

  @Test(arguments: [ChatGPTError.declined, .timedOut, .refused("invalid_grant")])
  func aRefusalSaysWhatToDoWithTheWrongAccount(_ error: ChatGPTError) async {
    await NodEngine.$offeredOverride.withValue(NodEngine.allCases) {
      let chatGPT = StandIn()
      chatGPT.answer = .failure(error)
      let model = Self.setup(.notSignedIn, box: .init(), chatGPT: chatGPT)
      model.startChatGPTSignIn()
      await model.waitForChatGPTSignIn()
      guard case .failed(let words) = model.chatGPTPhase else {
        Issue.record("the refusal is not said")
        return
      }
      #expect(words.contains("Use another account") && !words.contains("You did not"))
      #expect(model.offersAnotherChatGPT)
    }
  }

  @Test
  func aSignInThatDoesNotHappen() async throws {
    try await NodEngine.$offeredOverride.withValue(NodEngine.allCases) {
      let chatGPT = StandIn()
      let model = Self.setup(.notSignedIn, box: .init(), chatGPT: chatGPT)
      #expect(!model.offersAnotherChatGPT)
      chatGPT.answer = .failure(.declined)
      model.startChatGPTSignIn()
      await model.waitForChatGPTSignIn()
      #expect(model.chatGPTPhase == .failed(NodSetupModel.describe(chatGPT: ChatGPTError.declined)))
      #expect(!model.showsPlanNote && !model.isSignedIn(.codex))

      chatGPT.answer = .failure(.refused("time"))
      model.startChatGPTSignIn()
      await model.waitForChatGPTSignIn()
      guard case .failed(let words) = model.chatGPTPhase, words.contains("clock") else {
        Issue.record("a wrong clock is not named")
        return
      }

      chatGPT.isWaiting = true
      model.startChatGPTSignIn()
      while model.chatGPTPhase == .opening { try await Task.sleep(for: .milliseconds(5)) }
      model.cancelChatGPTSignIn()
      await model.waitForChatGPTSignIn()
      #expect(model.chatGPTPhase == .idle && model.chatGPTAccount == nil)

      // Signed in, but without leave to use the plan: no word that the plan is in use.
      chatGPT.isWaiting = false
      chatGPT.answer = .success(ChatGPTAccount(email: nil, canUsePlan: false))
      model.startChatGPTSignIn()
      await model.waitForChatGPTSignIn()
      #expect(!model.showsPlanNote)
    }
  }

  @Test(arguments: [[NodEngine.claudeAgentSDK, .copilotSDK], [.copilotSDK, .openCode]])
  func nothingIsAskedOfGraphcodedWhileCodexIsOff(_ offered: [NodEngine]) async {
    let chatGPT = StandIn()
    chatGPT.account = ChatGPTAccount(email: "ada@example.com", canUsePlan: true)
    let model = Self.setup(.notSignedIn, box: .init(), chatGPT: chatGPT)
    await NodEngine.$offeredOverride.withValue(offered) { await model.checkPrograms() }
    #expect(chatGPT.reads == 0 && model.chatGPTAccount == nil)
    await NodEngine.$offeredOverride.withValue(offered + [.codex]) { await model.checkPrograms() }
    #expect(chatGPT.reads == 1 && model.chatGPTAccount != nil)
  }

  /// The engine is signed in as soon as the stand-in is, whatever `status` it began with.
  static func setup(
    _ status: NodEngineOffer.Status, box: NodSetupRenderTests.Box,
    chatGPT: StandIn = .init(), seen: LockIsolated<Bool> = .init(false),
    open: @escaping (URL) -> Void = { _ in }
  ) -> NodSetupModel {
    NodSetupModel(
      credentials: .inMemory(),
      deviceFlow: CopilotDeviceFlow(clientID: "app", transport: { _ in (Data(), 500) }),
      readSettings: { box.settings }, writeSettings: { box.settings = $0 }, openURL: open,
      claudeCodeSignInFound: { false }, copilotCLISignInFound: { true },
      readPrograms: { _ in
        [
          NodEngineOffer(
            engine: .codex, status: chatGPT.account?.canUsePlan == true ? .signedIn : status,
            models: []),
          NodEngineOffer(engine: .openCode, status: .notInstalled, models: []),
          NodEngineOffer(engine: .antigravity, status: status, models: []),
        ]
      },
      chatGPT: chatGPT.client, wasPlanNoteShown: { seen.value },
      planNoteWasShown: { seen.setValue(true) })
  }
}
