import AppKit
import GraphcodeKit
import SwiftUI
import Testing

@testable import graphcode

/// The menu in its real window, with real key presses and drags. No window takes the keyboard.
@MainActor
struct NodPickerPanelTests {
  @MainActor
  private final class Rig {
    let window: NSWindow
    let anchor = NSView(frame: CGRect(x: 20, y: 20, width: 760, height: 80))
    let panel: NodPickerPanel
    var words: [String] = []
    var favorites: [NodModelChoice] = []
    var closedByKey: [Bool] = []

    init(size: CGSize = CGSize(width: 800, height: 700), reducesMotion: Bool = true) {
      window = NSWindow(
        contentRect: CGRect(origin: CGPoint(x: 100, y: 100), size: size),
        styleMask: [.titled, .resizable], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.contentView?.addSubview(anchor)
      panel = NodPickerPanel(reducesMotion: { reducesMotion })
      panel.anchor = anchor
    }

    var menu: NSWindow? { window.childWindows?.first }

    func open(_ facts: NodPickerFacts, isNarrow: Bool = false) throws -> NodPickerModel {
      let model = NodPickerModel(
        facts: facts,
        actions: NodPickerActions(
          pick: { self.words.append("pick \($0.model)") },
          setFavorites: { self.favorites = $0 },
          close: { self.panel.close() }, say: { self.words.append($0) }))
      panel.open(model, side: .above, isNarrow: isNarrow) { self.closedByKey.append($0) }
      try #require(menu).contentView?.layoutSubtreeIfNeeded()
      return model
    }

    func press(_ words: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) throws {
      let menu = try #require(menu)
      let event = try #require(
        NSEvent.keyEvent(
          with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
          windowNumber: menu.windowNumber, context: nil, characters: words,
          charactersIgnoringModifiers: words, isARepeat: false, keyCode: code))
      if flags.contains(.command) {
        _ = menu.performKeyEquivalent(with: event)
      } else {
        menu.sendEvent(event)
      }
    }
  }

  private static func choice(_ engine: NodEngine, _ id: String) -> NodModelChoice {
    NodModelChoice(engine: engine, model: id)
  }

  private let favorites = [
    choice(.claudeAgentSDK, "opus"), choice(.claudeAgentSDK, "haiku"), choice(.codex, "sol"),
  ]

  private var facts: NodPickerFacts {
    func model(_ id: String, _ name: String) -> NodModel {
      NodModel(
        id: id, displayName: name, family: .other, tier: .standard,
        levels: [.low, .medium, .high], defaultLevel: .medium)
    }
    var facts = NodPickerFacts(
      offers: [
        NodEngineOffer(
          engine: .claudeAgentSDK, status: .signedIn,
          models: [model("opus", "Opus"), model("sonnet", "Sonnet"), model("haiku", "Haiku")]
            + (1...12).map { model("m\($0)", "Model \($0)") }),
        NodEngineOffer(engine: .codex, status: .signedIn, models: [model("sol", "GPT-6 Sol")]),
      ], engine: .claudeAgentSDK, model: "sonnet", modelName: "Sonnet", picked: nil)
    facts.favorites = favorites
    return facts
  }

  @Test
  func typedLettersSearchAndEscapeClearsThenCloses() throws {
    let rig = Rig()
    let model = try rig.open(facts)
    try rig.press("s", 1)
    try rig.press("o", 31)
    #expect(model.picker.query == "so")
    #expect(model.picker.rows.first?.name == "Sonnet")
    try rig.press("\u{1B}", 53)
    #expect(model.picker.query.isEmpty && rig.panel.isOpen)
    try rig.press("\u{1B}", 53)
    #expect(!rig.panel.isOpen && rig.menu == nil)
    #expect(rig.closedByKey == [true])
  }

  @Test
  func arrowsAndReturnPickAndClose() throws {
    let rig = Rig()
    _ = try rig.open(facts)
    try rig.press("\u{F700}", 126)
    #expect(rig.words.last?.contains("Opus") == true, "VoiceOver hears the row")
    try rig.press("\r", 36)
    #expect(rig.words.contains("pick opus") && !rig.panel.isOpen)
  }

  @Test
  func theSideArrowsChangeTheProvider() throws {
    let rig = Rig()
    let model = try rig.open(facts)
    try rig.press("\u{F703}", 124)
    #expect(model.picker.tab == .provider(.codex))
    #expect(rig.words.last == "Codex, 1 model")
    try rig.press("\t", 48)
    #expect(model.stop != .search)
    try rig.press("\u{19}", 48, .shift)
    #expect(model.stop == .search)
    try rig.press("\u{F702}", 123)
    #expect(model.picker.tab == .provider(.claudeAgentSDK))
  }

  @Test
  func commandNumbersPickOnlyWhileTheMenuIsOpen() throws {
    let rig = Rig()
    _ = try rig.open(facts)
    let menu = try #require(rig.menu)
    try rig.press("1", 18, .command)
    #expect(rig.words.contains("pick opus") && !rig.panel.isOpen)
    rig.words = []
    let key = try #require(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
        windowNumber: rig.window.windowNumber, context: nil, characters: "3",
        charactersIgnoringModifiers: "3", isARepeat: false, keyCode: 20))
    let isTaken = rig.window.performKeyEquivalent(with: key)
    #expect(!isTaken)
    _ = menu.performKeyEquivalent(with: key)
    #expect(rig.words.isEmpty)
  }

  @Test
  func theMenuNeverChangesTheWindowItBelongsTo() throws {
    for size in [CGSize(width: 800, height: 700), CGSize(width: 380, height: 420)] {
      let rig = Rig(size: size)
      let (frame, least) = (rig.window.frame, rig.window.contentMinSize)
      let model = try rig.open(facts, isNarrow: size.width < 512)
      let menu = try #require(rig.menu)
      let own = menu.frame
      model.open(.favorites)
      model.open(.connect)
      model.search("no such model at all")
      menu.contentView?.layoutSubtreeIfNeeded()
      menu.layoutIfNeeded()
      #expect(menu.frame == own)
      rig.panel.close()
      #expect(rig.window.frame == frame && rig.window.contentMinSize == least)
    }
  }

  @Test(arguments: [false, true])
  func fourRowsStayInTheLowestMenu(isNarrow: Bool) throws {
    let rig = Rig(size: CGSize(width: 800, height: 420))
    _ = try rig.open(facts, isNarrow: isNarrow)
    let menu = try #require(rig.menu)
    #expect(menu.frame.height == NodModelPickerView.minimumHeight)
    func lists(_ view: NSView) -> [NSScrollView] {
      ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(lists)
    }
    let list = try #require(menu.contentView.flatMap { lists($0).first })
    #expect(list.frame.height >= 4 * 30)
  }

  @Test
  func withReducedMotionTheMenuIsThereAndGoneAtOnce() throws {
    let still = Rig(reducesMotion: true)
    _ = try still.open(facts)
    #expect(still.menu?.alphaValue == 1)
    still.panel.close()
    #expect(still.menu == nil)

    let moving = Rig(reducesMotion: false)
    _ = try moving.open(facts)
    moving.panel.close()
    #expect(moving.menu != nil, "it fades first")
  }

  @Test
  func aFavoriteIsDraggedToAnotherPlace() async throws {
    let rig = Rig()
    let model = try rig.open(facts)
    model.open(.favorites)
    let menu = try #require(rig.menu)
    // A window that is not shown is sent no clicks. This one is off every screen.
    menu.setFrameOrigin(CGPoint(x: -9000, y: -9000))
    menu.orderFrontRegardless()
    defer { rig.panel.close() }
    let content = try #require(menu.contentView)
    for _ in 0..<3 {
      content.layoutSubtreeIfNeeded()
      try await Task.sleep(for: .milliseconds(50))
    }
    func mouse(_ type: NSEvent.EventType, _ fromTop: CGFloat) throws {
      menu.sendEvent(
        try #require(
          NSEvent.mouseEvent(
            with: type, location: CGPoint(x: 120, y: menu.frame.height - fromTop),
            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: menu.windowNumber, context: nil, eventNumber: 1, clickCount: 1,
            pressure: 1)))
    }
    let firstRow: CGFloat = 145
    try mouse(.leftMouseDown, firstRow)
    for step in stride(from: CGFloat(0), through: 60, by: 10) {
      try mouse(.leftMouseDragged, firstRow + step)
      try await Task.sleep(for: .milliseconds(20))
    }
    try mouse(.leftMouseUp, firstRow + 60)
    try await Task.sleep(for: .milliseconds(100))
    #expect(rig.favorites == [favorites[1], favorites[2], favorites[0]])
    #expect(!rig.words.contains("pick opus"), "a drag is not a click")
  }
}
