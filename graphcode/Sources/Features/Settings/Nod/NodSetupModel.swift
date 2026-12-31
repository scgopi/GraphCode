import AppKit
import Foundation
import GraphcodeKit
import Observation

/// The state behind "Set up Nod", shared by the Welcome sheet and Settings › Agents › Nod:
/// which engine, whether each one is signed in, the API-key field, and the Copilot
/// device flow's progress.
///
/// Settings are read and written through `settings`, which the app points at
/// `SettingsModel.shared` so a choice here is saved the moment it is made.
@MainActor
@Observable
final class NodSetupModel {
  enum CopilotPhase: Equatable {
    case idle
    case requesting
    case waiting(CopilotDeviceFlow.DeviceCode)
    case signedIn(CopilotDeviceFlow.Account?)
    case failed(String)
  }

  enum ChatGPTPhase: Equatable {
    case idle
    case opening
    /// The person goes on in the browser, on this page.
    case waiting(URL)
    case failed(String)
  }

  var settings: NodSettings {
    get { readSettings() }
    set { writeSettings(newValue) }
  }

  var apiKeyDraft = ""
  var apiKeyError: String?
  var showsAPIKeyField = false
  private(set) var isCheckingKey = false
  var copilotPhase: CopilotPhase = .idle
  private(set) var signedIn: [NodEngine: Bool] = [:]
  private(set) var claudeCodeSignInFound = false
  private(set) var programs: [NodEngine: NodEngineOffer.Status] = [:]
  private(set) var isCheckingPrograms = false
  /// Signed in only through the Copilot CLI's login, which Nod uses but cannot sign out of.
  private(set) var usesCopilotCLISignIn = false

  var chatGPTPhase: ChatGPTPhase = .idle {
    didSet { if chatGPTPhase != .idle { wasChatGPTTried = true } }
  }
  var chatGPTAccount: ChatGPTAccount?
  private var wasChatGPTTried = false
  /// OpenAI's page can refuse an account without telling GraphCode, so also after Cancel.
  var offersAnotherChatGPT: Bool { chatGPTAccount != nil || wasChatGPTTried }
  /// Said once, after the first sign-in: whose plan Codex uses from now on.
  var showsPlanNote = false

  @ObservationIgnored private var beforeSetup: NodSettings?
  @ObservationIgnored private let chatGPT: ChatGPTClient
  @ObservationIgnored private var chatGPTTask: Task<Void, Never>?
  @ObservationIgnored private let wasPlanNoteShown: () -> Bool
  @ObservationIgnored private let planNoteWasShown: () -> Void
  @ObservationIgnored private let credentials: NodCredentialStore
  @ObservationIgnored private let deviceFlow: CopilotDeviceFlow
  @ObservationIgnored private let readSettings: () -> NodSettings
  @ObservationIgnored private let writeSettings: (NodSettings) -> Void
  @ObservationIgnored private let openURL: (URL) -> Void
  @ObservationIgnored private var copilotTask: Task<Void, Never>?
  @ObservationIgnored private let copilotCLISignInFound: () -> Bool
  @ObservationIgnored private let isKeyRejected: @Sendable (String) async -> Bool
  @ObservationIgnored private let readPrograms: @Sendable (_ again: Bool) async -> [NodEngineOffer]

  init(
    credentials: NodCredentialStore = .live,
    deviceFlow: CopilotDeviceFlow = .live,
    readSettings: @escaping () -> NodSettings = { SettingsModel.shared.settings.nod },
    writeSettings: @escaping (NodSettings) -> Void = { SettingsModel.shared.settings.nod = $0 },
    openURL: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) },
    claudeCodeSignInFound: () -> Bool = { NodClaudeSignIn.claudeCodeSignInFound() },
    copilotCLISignInFound: @escaping () -> Bool = { NodCredentialStore.copilotCLISignInFound() },
    isKeyRejected: @escaping @Sendable (String) async -> Bool = NodClaudeSignIn.isKeyRejected,
    readPrograms: @escaping @Sendable (_ again: Bool) async -> [NodEngineOffer] =
      NodEngineOffers.programs,
    chatGPT: ChatGPTClient = .live,
    wasPlanNoteShown: @escaping () -> Bool = { UserDefaults.standard.bool(forKey: "nodPlanNote") },
    planNoteWasShown: @escaping () -> Void = {
      UserDefaults.standard.set(true, forKey: "nodPlanNote")
    }
  ) {
    self.chatGPT = chatGPT
    self.wasPlanNoteShown = wasPlanNoteShown
    self.planNoteWasShown = planNoteWasShown
    self.readPrograms = readPrograms
    self.isKeyRejected = isKeyRejected
    self.copilotCLISignInFound = copilotCLISignInFound
    self.credentials = credentials
    self.deviceFlow = deviceFlow
    self.readSettings = readSettings
    self.writeSettings = writeSettings
    self.openURL = openURL
    self.claudeCodeSignInFound =
      NodClaudeSignIn.subscriptionLoginAllowed && claudeCodeSignInFound()
    refreshSignIn()
  }

  func isSignedIn(_ engine: NodEngine) -> Bool { signedIn[engine] ?? false }

  /// Whether this build can run GitHub's device flow — it needs GraphCode's OAuth app id.
  var canStartDeviceFlow: Bool { deviceFlow.clientID != nil }

  func selectEngine(_ engine: NodEngine) {
    settings.switchEngine(to: engine)
  }

  /// A choice in setup is the default at once. One that turns out to be of no use here must not
  /// stay it, so what was set before comes back when setup closes.
  func beginSetup() {
    if beforeSetup == nil { beforeSetup = settings }
  }

  func endSetup() {
    guard let before = beforeSetup else { return }
    beforeSetup = nil
    let engine = settings.engine
    switch programs[engine] {
    case nil, .signedIn, .loading, .failed: return
    case .notSignedIn, .notInstalled, .tooOld, .tooNew, .unusable:
      if engine != before.engine { settings = before }
    }
  }

  func refreshSignIn() {
    for engine in NodEngine.allCases where !engine.isInstalledProgram {
      signedIn[engine] = credentials.isSignedIn(engine)
    }
    usesCopilotCLISignIn = !isSignedIn(.copilotSDK) && copilotCLISignInFound()
    if usesCopilotCLISignIn { signedIn[.copilotSDK] = true }
    for (engine, isSignedIn) in signedIn where !engine.isInstalledProgram {
      NodSignIns.noteFromApp(isSignedIn, engine)
    }
    if let pick = settings.lastPicked, pick.isSignedOut == true, isSignedIn(pick.engine) {
      settings.notePick(on: pick.engine, isSignedIn: true)
    }
    if isSignedIn(.copilotSDK), copilotPhase == .idle {
      copilotPhase = .signedIn(nil)
    }
  }

  /// What is known of the person's own programs, and then, asked `again`, what is so now.
  func checkPrograms(again: Bool = true) async {
    guard NodEngine.offered.contains(where: \.isInstalledProgram) else { return }
    isCheckingPrograms = again
    defer { isCheckingPrograms = false }
    for offer in await readPrograms(again) {
      programs[offer.engine] = offer.status
      signedIn[offer.engine] = offer.status == .signedIn
    }
    if NodEngine.offered.contains(.codex) { chatGPTAccount = try? await chatGPT.account() }
  }

  func saveAPIKey() {
    switch NodClaudeSignIn.validateAPIKey(apiKeyDraft) {
    case .failure(.empty):
      apiKeyError = "Paste a key from console.anthropic.com."
    case .failure(.notAnAnthropicKey):
      apiKeyError = "That doesn't look like an Anthropic API key (sk-ant-…)."
    case .success(let key):
      do {
        try credentials.write(key, .anthropicAPIKey)
        apiKeyDraft = ""
        apiKeyError = nil
        showsAPIKeyField = false
      } catch {
        apiKeyError = "The Keychain refused the key (\(error))."
      }
    }
    refreshSignIn()
  }

  /// Asks Anthropic about the key before it is kept. A key nobody could ask about, for want
  /// of a network, is kept: the first message will tell.
  func checkAndSaveAPIKey() async -> Bool {
    guard case .success(let key) = NodClaudeSignIn.validateAPIKey(apiKeyDraft) else {
      saveAPIKey()
      return false
    }
    isCheckingKey = true
    defer { isCheckingKey = false }
    apiKeyError = nil
    if await isKeyRejected(key) {
      apiKeyError = "Anthropic did not accept this key. Check that you copied all of it."
      return false
    }
    saveAPIKey()
    return apiKeyError == nil
  }

  func signOut(_ engine: NodEngine) {
    try? credentials.signOut(engine)
    if engine == .copilotSDK {
      copilotTask?.cancel()
      copilotPhase = .idle
    }
    refreshSignIn()
    settings.notePick(on: engine, isSignedIn: isSignedIn(engine))
  }

  /// Requests a device code, opens github.com/login/device, and polls in the background
  /// until GitHub answers. Starting again cancels a sign-in already in flight.
  func startCopilotSignIn() {
    copilotTask?.cancel()
    copilotPhase = .requesting
    let flow = deviceFlow
    let credentials = credentials
    copilotTask = Task { [weak self] in
      do {
        let code = try await flow.requestCode()
        guard let self, !Task.isCancelled else { return }
        self.copilotPhase = .waiting(code)
        self.openURL(code.verificationURL)
        let token = try await flow.pollForToken(code)
        try credentials.write(token, .githubCopilot)
        let account = try? await flow.account(token: token)
        guard !Task.isCancelled else { return }
        self.copilotPhase = .signedIn(account)
        self.refreshSignIn()
      } catch is CancellationError {
      } catch {
        guard let self, !Task.isCancelled else { return }
        self.copilotPhase = .failed(Self.describe(error))
      }
    }
  }

  func cancelCopilotSignIn() {
    copilotTask?.cancel()
    copilotPhase = isSignedIn(.copilotSDK) ? .signedIn(nil) : .idle
  }

  /// Waits for the sign-in started by `startCopilotSignIn`, for tests.
  func waitForCopilotSignIn() async {
    await copilotTask?.value
  }

  func copyToPasteboard(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
  }

  // MARK: ChatGPT

  /// `asNew` lets the person choose another account than the last one.
  func startChatGPTSignIn(asNew: Bool = false) {
    chatGPTTask?.cancel()
    chatGPTPhase = .opening
    let chatGPT = chatGPT
    chatGPTTask = Task { [weak self] in
      do {
        let account = try await chatGPT.signIn(asNew) { page in
          await self?.showChatGPT(page)
        }
        guard let self, !Task.isCancelled else { return }
        self.chatGPTAccount = account
        await self.checkPrograms()
        guard !Task.isCancelled else { return }
        self.chatGPTPhase = .idle
        if account.canUsePlan, !self.wasPlanNoteShown() { self.showsPlanNote = true }
      } catch {
        guard let self, !Task.isCancelled else { return }
        self.chatGPTPhase = .failed(Self.describe(chatGPT: error))
      }
    }
  }

  private func showChatGPT(_ page: URL) {
    switch chatGPTPhase {
    case .opening, .waiting: chatGPTPhase = .waiting(page)
    case .idle, .failed: return
    }
    openURL(page)
  }

  func openAgain(_ page: URL) { openURL(page) }

  func cancelChatGPTSignIn() {
    chatGPTTask?.cancel()
    chatGPTPhase = .idle
  }

  func signOutOfChatGPT() async {
    chatGPTTask?.cancel()
    chatGPTPhase = .idle
    wasChatGPTTried = true
    do {
      if try await chatGPT.signOut() == .notConfirmed {
        chatGPTPhase = .failed(
          "You are signed out here, but OpenAI did not confirm it. "
            + "You can end GraphCode's access in ChatGPT's own settings.")
      }
    } catch {
      chatGPTPhase = .failed(Self.describe(chatGPT: error))
    }
    await checkPrograms()
  }

  func closePlanNote() {
    showsPlanNote = false
    planNoteWasShown()
  }

  /// Waits for the sign-in started by `startChatGPTSignIn`, for tests.
  func waitForChatGPTSignIn() async {
    await chatGPTTask?.value
  }

  static func describe(chatGPT error: Error) -> String {
    switch error as? ChatGPTError {
    case .declined:
      return "The sign-in was not allowed in the browser, so nothing changed. "
        + "If it was the wrong account, choose “Use another account”."
    case .timedOut:
      return "The sign-in in the browser was not finished. Try again. "
        + "If ChatGPT refused the account, choose “Use another account”."
    case .anotherAccount:
      return "That is another account than before. To change it, choose “Use another account”."
    case .unreachable: return "Nod could not reach OpenAI. Check your connection, then try again."
    case .noService:
      return "GraphCode's background service does not answer. Restart GraphCode, then try again."
    case .keychain(let status):
      return "The Keychain did not take the sign-in (\(status)). Try again."
    case .busy: return "Another sign-in is still running. Try again in a minute."
    case .refused("time"):
      return "The clock of this Mac is wrong, so the sign-in cannot be checked. "
        + "Set the time in System Settings, then try again."
    case .refused(let code):
      return "OpenAI refused the sign-in (\(code)). Try again. "
        + "If it was the wrong account, choose “Use another account”."
    case .signedOut, .ended, nil: return "The sign-in did not work. Try again."
    }
  }

  static func describe(_ error: Error) -> String {
    switch error as? CopilotDeviceFlow.Failure {
    case .notConfigured:
      return "This build has no GitHub sign-in configured."
    case .expired:
      return "The code expired before GitHub saw it. Try again for a new one."
    case .denied:
      return "GitHub sign-in was cancelled."
    case .unexpected(let detail):
      return "GitHub sign-in failed: \(detail)"
    case nil:
      return "GitHub sign-in failed: \(error.localizedDescription)"
    }
  }
}

extension NodSetupModel: Identifiable {
  nonisolated var id: ObjectIdentifier { ObjectIdentifier(self) }
}
