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
      NodEngineOffers.programs
  ) {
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

  func refreshSignIn() {
    for engine in NodEngine.allCases where !engine.isInstalledProgram {
      signedIn[engine] = credentials.isSignedIn(engine)
    }
    usesCopilotCLISignIn = !isSignedIn(.copilotSDK) && copilotCLISignInFound()
    if usesCopilotCLISignIn { signedIn[.copilotSDK] = true }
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
