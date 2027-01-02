import AppKit
import ComposableArchitecture
import Foundation
import SwiftUI
import Testing

@testable import GraphcodeKit
@testable import graphcode

/// A chat before its first message, and the way of that message to the agent.
@Suite(.serialized)
@MainActor
final class NewChatTests {
  private let folder = FileManager.default.temporaryDirectory
    .appending(path: "gc new chat's \(UUID().uuidString.prefix(8))")
  private lazy var chats = QuickChatStore(baseDirectory: folder)
  private lazy var memory = NewChatMemory.stored(in: folder)
  private let asked = LockIsolated<[UUID]>([])
  private let told = LockIsolated<[(id: UUID?, text: String)]>([])
  private let now = Date(timeIntervalSince1970: 1_800_000_000)

  deinit { try? FileManager.default.removeItem(at: folder) }

  private func app(
    _ page: NewChatPage = NewChatPage(), nod: Bool = false,
    found: [CLISessionBackendKind] = [.claudeCode, .codex],
    answer: @escaping @Sendable () throws -> Void = {}
  ) -> TestStoreOf<AppFeature> {
    var state = AppFeature.State()
    state.newChat = page
    state.quickChats = IdentifiedArray(uniqueElements: chats.load())
    let app = TestStore(initialState: state) {
      AppFeature()
    } withDependencies: { [chats, folder, memory, asked, told, now] in
      $0.quickChatStore = chats
      $0.newChatMemory = memory
      $0.chatAgents = ChatAgents(
        isNodOn: { nod }, usual: { .codex }, find: { found })
      $0.date = .constant(now)
      $0.continuousClock = ImmediateClock()
      $0.terminalLayoutStore = TerminalLayoutStore(baseDirectory: folder)
      $0.loopHistoryStore = LoopHistoryStore(baseDirectory: folder)
      $0.nodClient = NodClient(
        events: { _ in AsyncStream { $0.finish() } },
        send: { _, command in
          guard case .send(let message) = command else { return }
          told.withValue { $0.append((NodControlSocket.commandID, message.text)) }
          try answer()
        })
      $0.orchestratorClient.send = { command in
        if case .openQuickChat(let id) = command { asked.withValue { $0.append(id) } }
      }
    }
    app.exhaustivity = .off
    return app
  }

  // MARK: Who answers

  @Test func theUsualAgentAnswersUntilOneIsPicked() async {
    let app = app()
    await app.send(.newQuickChatTapped)
    await app.finish()
    await app.skipReceivedActions()
    #expect(app.state.newChat.agent == .codex)
    #expect(app.state.newChat.offered == [.claudeCode, .codex])
    await app.send(.newChat(.agentPicked(.claudeCode)))
    await app.finish()
    #expect(memory.load()?.agent == .claudeCode)
  }

  @Test func whoAnswersIsNeverSomebodyWhoIsNotThere() {
    var page = NewChatPage()
    page.usual = .nod
    #expect(page.agent == nil)
    page.found = [.pi]
    page.chat.agent = .nod
    #expect(page.agent == .pi, "Nod was picked and is off now")
    page.chat.agent = .codex
    #expect(page.agent == .pi, "Codex was picked and is gone")
    page.isNodOn = true
    #expect(page.agent == .nod)
    page.isNodOn = false
    page.found = []
    page.chat.text = "Hello"
    #expect(page.agent == nil && !page.canSend)
  }

  // MARK: Sending

  @Test func theFirstMessageMakesTheChat() async throws {
    let app = app()
    let id = app.state.newChat.chat.id
    await app.send(.newQuickChatTapped)
    await app.send(.newChat(.sendTapped))
    #expect(chats.load().isEmpty, "nothing is made of nothing")
    await app.send(.newChat(.textChanged("Why does ps\nshow \"$HOME\"?\n")))
    await app.send(.newChat(.sendTapped))
    await app.finish()
    let chat = try #require(chats.load().first)
    #expect(chats.load().count == 1)
    #expect(chat.id == id && chat.title == "Why does ps" && chat.backend == .codex)
    #expect(chat.awaitsName == nil && chat.lastUsedAt == now)
    #expect(
      chats.firstMessage(of: id).read() == Data("Why does ps\nshow \"$HOME\"?".utf8))
    #expect(app.state.openLoop?.node.id == id)
    #expect(app.state.openLoop?.waitsForDaemon == true, "only the daemon hands the message over")
    #expect(asked.value == [id])
    #expect(app.state.newChat.chat.isEmpty && app.state.newChat.chat.id != id)
    #expect(app.state.newChat.agent == .codex)
  }

  @Test func whatIsTypedStaysWhileAnotherChatIsOpen() async throws {
    let old = QuickChat(title: "old")
    try chats.save([old])
    let app = app()
    await app.send(.newQuickChatTapped)
    await app.send(.newChat(.textChanged("Half a thou")))
    await app.send(.quickChatTapped(old.id))
    await app.send(.newQuickChatTapped)
    await app.finish()
    #expect(app.state.newChat.chat.text == "Half a thou")
    #expect(app.state.openLoop == nil)
    #expect(memory.load()?.text == "Half a thou")
  }

  @Test func aChatThatCannotBeSavedKeepsItsMessageOnThePage() async throws {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data().write(to: folder.appending(path: "first-messages"))
    let app = app()
    await app.send(.newChat(.textChanged("Hello you")))
    await app.send(.newChat(.sendTapped))
    await app.finish()
    #expect(app.state.newChat.chat.text == "Hello you")
    #expect(app.state.openLoop == nil && chats.load().isEmpty)
    #expect(app.state.welcome.errorMessage?.contains("could not be started") == true)
  }

  @Test func closedAfterTheChatWasMadeThePageIsEmpty() async throws {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var typed = NewChat()
    typed.text = "Hello you"
    typed.agent = .codex
    memory.save(typed)
    let before = app()
    await before.send(.task)
    #expect(before.state.newChat.chat == typed, "closed before: it is still on the page")
    await before.skipInFlightEffects(strict: false)
    try chats.create(QuickChat(id: typed.id, title: "Hello you"))
    let after = app()
    await after.send(.task)
    #expect(after.state.newChat.chat.isEmpty && after.state.newChat.chat.agent == .codex)
    await after.skipInFlightEffects(strict: false)
  }

  // MARK: To Nod

  private func open(
    _ text: String, answer: @escaping @Sendable () throws -> Void = {}
  ) async -> (TestStoreOf<AppFeature>, UUID) {
    let app = app(nod: true, answer: answer)
    let id = app.state.newChat.chat.id
    await app.send(.newQuickChatTapped)
    await app.skipReceivedActions(strict: false)
    await app.send(.newChat(.textChanged(text)))
    await app.send(.newChat(.sendTapped))
    #expect(chats.firstMessage(of: id).isWaiting)
    await app.send(.openLoop(.chatSurfaceAppeared))
    await app.skipReceivedActions(strict: false)
    await app.send(.openLoop(.chatSurfaceAppeared))
    await app.finish()
    await app.skipReceivedActions(strict: false)
    return (app, id)
  }

  @Test func nodIsToldOnceAndUnderOneNumber() async throws {
    let (_, id) = await open("Hello Nod")
    #expect(chats.load().first?.backend == .nod)
    #expect(told.value.map(\.text) == ["Hello Nod"])
    #expect(told.value.map(\.id) == [id])
    #expect(!chats.firstMessage(of: id).isWaiting)
  }

  @Test func whatNodRefusedIsKeptAndInTheBox() async throws {
    let (app, id) = await open("Hello Nod") { throw NodControlError.rejected("no") }
    #expect(chats.firstMessage(of: id).isWaiting)
    #expect(app.state.openLoop?.nodChat?.draft == "Hello Nod")
  }

  // MARK: To a terminal agent

  private static let agents = CLISessionBackendKind.agentsOffered(nodEnabled: false)
  private static let message = """
    -n "quotes" and 'these', $HOME `id` $(id) \\n ! * ~

    third line; rm -rf x & | > é 日本 👍
    """

  /// Runs what the launch would, through the real shell, with a stand-in for the agent.
  private func launch(
    _ agent: CLISessionBackendKind, _ message: FirstMessage?, isInstalled: Bool = true
  ) throws -> [String]? {
    let program = try #require(agent.executableName)
    let bin = folder.appending(path: "bin")
    let out = folder.appending(path: "out")
    try? FileManager.default.removeItem(at: bin)
    try? FileManager.default.removeItem(at: out)
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    if isInstalled {
      let stand = bin.appending(path: program)
      try "#!/bin/sh\nprintf '%s\\0' \"$@\" > \"$OUT\"\n".write(
        to: stand, atomically: true, encoding: .utf8)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o755], ofItemAtPath: stand.path)
    }
    try "path=(\"$BIN\" /usr/bin /bin)\nalias mv='mv -i' cat='cat -n'\n".write(
      to: folder.appending(path: ".zshrc"), atomically: true, encoding: .utf8)
    let words = ZmxSessionLauncher.sessionInvocation(
      of: program, arguments: ["--first", "two words"], environment: [:], backend: agent,
      isRemote: false, firstMessage: message)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: words[0])
    process.arguments = Array(words.dropFirst())
    process.environment = [
      "HOME": folder.path, "ZDOTDIR": folder.path, "BIN": bin.path, "OUT": out.path,
    ]
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    return (try? Data(contentsOf: out)).map {
      $0.split(separator: 0, omittingEmptySubsequences: false).dropLast()
        .map { String(decoding: $0, as: UTF8.self) }
    }
  }

  private func waiting(_ text: String) throws -> FirstMessage {
    var chat = NewChat()
    chat.text = text
    let message = chats.firstMessage(of: chat.id)
    try message.write(Data(chat.words.utf8))
    return message
  }

  @Test(arguments: agents)
  func everySignArrivesAsItWasTyped(_ agent: CLISessionBackendKind) throws {
    let message = try waiting(Self.message)
    let first = ["--first", "two words"] + (agent.promptFlag.map { [$0] } ?? [])
    #expect(try launch(agent, message) == first + [" " + Self.message])
    #expect(!message.isWaiting)
    #expect(try launch(agent, message) == ["--first", "two words"], "a second start says nothing")
  }

  @Test func aLongMessageArrivesWhole() throws {
    let long = String(repeating: "a line of it\n", count: 8000) + "end"
    #expect(try launch(.claudeCode, try waiting(long))?.last == long)
  }

  @Test func aMessageStaysWhenTheAgentIsNotThereOrDoesNotStart() throws {
    let message = try waiting("Hello you")
    #expect(try launch(.claudeCode, message, isInstalled: false) == nil)
    #expect(message.isWaiting)
    #expect(try launch(.claudeCode, message)?.last == "Hello you")
    message.giveBack()
    #expect(message.isWaiting)
    message.arrived()
    message.giveBack()
    #expect(!message.isWaiting)
  }

  @Test func aSessionThatNeverTakesTheMessageIsFound() async throws {
    let message = try waiting("Hello you")
    #expect(await message.isLeftBehind(after: .milliseconds(300)))
    async let isLeft = message.isLeftBehind(after: .seconds(20))
    try await Task.sleep(for: .milliseconds(300))
    message.arrived()
    #expect(await isLeft == false)
  }

  @Test(arguments: [
    ("update", " update"), ("-p x", " -p x"), ("@file is", " @file is"), ("/goal x", "/goal x"),
    ("/clear", "/clear"), (" Hi there\n", "Hi there"), ("", ""),
  ])
  func noWordIsTakenAsACommandOfTheAgent(_ typed: String, _ words: String) {
    #expect(FirstMessage.words(typed) == words)
  }

  @Test func withoutAMessageTheLaunchIsWhatItWas() {
    let words = ZmxSessionLauncher.sessionInvocation(
      of: "claude", arguments: ["--x"], environment: [:], backend: .claudeCode, isRemote: false)
    #expect(Array(words.suffix(3)) == ["exec claude \"$@\"", "graphcode", "--x"])
  }

  @Test func aDeletedChatLeavesNoWordsBehind() throws {
    let chat = QuickChat(title: "x")
    try chats.create(chat)
    let message = chats.firstMessage(of: chat.id)
    try message.write(Data("secret".utf8))
    try FileManager.default.createDirectory(
      at: message.pictures, withIntermediateDirectories: true)
    _ = try chats.delete(id: chat.id)
    let left = try FileManager.default.contentsOfDirectory(
      atPath: folder.appending(path: "first-messages").path)
    #expect(left.isEmpty)
  }

}

/// How the page looks, and what is said of it.
@Suite(.serialized)
@MainActor
struct NewChatLookTests {
  // MARK: Without Nod

  /// Everything VoiceOver could say of the window. A program may always ask about itself.
  private func spoken(_ window: NSWindow) async throws -> [String] {
    window.title = "new-chat-\(UUID().uuidString)"
    let app = AXUIElementCreateApplication(getpid())
    AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    for _ in 0..<5 {
      window.contentView?.layoutSubtreeIfNeeded()
      try await Task.sleep(for: .milliseconds(80))
    }
    func value(_ element: AXUIElement, _ name: String) -> AnyObject? {
      var value: AnyObject?
      AXUIElementCopyAttributeValue(element, name as CFString, &value)
      return value
    }
    func words(_ element: AXUIElement, _ depth: Int) -> [String] {
      guard depth < 60 else { return [] }
      let own = [
        kAXDescriptionAttribute, kAXTitleAttribute, kAXValueAttribute, kAXHelpAttribute,
        kAXPlaceholderValueAttribute,
      ].compactMap { value(element, $0) as? String }
      return own
        + (value(element, kAXChildrenAttribute) as? [AXUIElement] ?? [])
        .flatMap { words($0, depth + 1) }
    }
    let windows = value(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
    return words(
      try #require(windows.first { value($0, kAXTitleAttribute) as? String == window.title }), 0)
  }

  @Test(arguments: [false, true])
  func nodIsNamedOnlyWhileItIsOn(_ isOn: Bool) async throws {
    var state = AppFeature.State()
    state.sidebar.tab = .chats
    state.detailSelection = .quickChats
    state.newChat.isNodOn = isOn
    state.newChat.usual = .nod
    state.newChat.found = [.claudeCode, .codex]
    let store = Store(initialState: state) {
      EmptyReducer<AppFeature.State, AppFeature.Action>()
    }
    let size = CGSize(width: 1200, height: 800)
    let window = SidebarBench.window(
      HStack(spacing: 0) {
        AppSidebarView(store: store, offersCodespaces: false).frame(width: 236)
        NewChatView(store: store)
      }
      .frame(width: size.width, height: size.height), size)
    defer { window.close() }
    let words = try await spoken(window)
    #expect(words.contains("First message") && words.contains("New chat"), "\(words)")
    #expect(words.contains { $0.contains("Nod") } == isOn, "\(words)")
    #expect(isOn || words.contains("Who answers: Claude Code"), "\(words)")
  }

  // MARK: Pictures

  enum Picture: String, CaseIterable {
    case nod22 = "22-new-chat-nod"
    case claude23 = "23-new-chat-claude"
    case typed = "x-new-chat-typed"
    case nobody = "x-new-chat-no-agent"
  }

  @Test(arguments: Picture.allCases)
  func draw(_ picture: Picture) async throws {
    var state = LeftSidebarBench.state()
    state.sidebar.tab = .chats
    state.detailSelection = .quickChats
    state.newChat.isNodOn = picture == .nod22
    state.newChat.found =
      picture == .nobody ? [] : [.claudeCode, .copilotCLI, .codex, .antigravity]
    if picture == .typed {
      state.newChat.chat.text =
        "Compare these two for a small desktop app.\n\nI need it to be fast."
      state.newChat.chat.files = [NodAttachment(kind: .file, reference: "/etc/hosts")]
    }
    let store = Store(initialState: state) {
      EmptyReducer<AppFeature.State, AppFeature.Action>()
    }
    let size = CGSize(width: 1200, height: 800)
    let window = SidebarBench.window(
      HStack(spacing: 0) {
        AppSidebarView(store: store, offersCodespaces: false)
          .padding(.top, 52).background(LeftSidebarStyle.Colors.ground).frame(width: 236)
        NewChatView(store: store)
      }
      .frame(width: size.width, height: size.height), size)
    defer { window.close() }
    let host = try #require(window.contentView)
    for _ in 0..<4 {
      host.layoutSubtreeIfNeeded()
      try await Task.sleep(for: .milliseconds(80))
    }
    let rep = try #require(
      NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 2400, pixelsHigh: 1600, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0))
    rep.size = size
    host.cacheDisplay(in: host.bounds, to: rep)
    #expect(NodSetupRenderTests.distinctColours(rep) > 3)
    let pictures = NodSetupRenderTests.directory.appending(path: "left-sidebar")
    try FileManager.default.createDirectory(at: pictures, withIntermediateDirectories: true)
    try #require(rep.representation(using: .png, properties: [:]))
      .write(to: pictures.appending(path: "\(picture.rawValue).png"))
  }
}
