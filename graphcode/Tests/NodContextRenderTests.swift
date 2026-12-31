import AppKit
import GraphcodeKit
import SwiftUI
import Testing

@testable import graphcode

/// Draws every state of the Context line, in the frame of the design's own pictures.
@MainActor
@Suite(.serialized)
struct NodContextRenderTests {
  enum State: String, CaseIterable {
    case copilotLong, copilotShort, claudeShort, claudeLong, tooLong, modelTooLong
    case oneSize, sizeNotSaid, locked, noChoice, savedForNewChats, haikuShort, haikuLong
    case focus, focusAnswer, focusKeep, pressed
  }

  private nonisolated static let sizes = [200_000, 1_000_000]

  private nonisolated static func model(
    _ id: String, _ name: String, _ sizes: [Int]?, _ levels: [NodEffort]
  ) -> NodModel {
    var model = NodModel(
      id: id, displayName: name, family: .other, tier: .standard, levels: levels,
      defaultLevel: .medium)
    model.contextSizes = sizes
    return model
  }

  private nonisolated static let offers: [NodEngineOffer] = {
    var haiku = model("haiku", "Haiku", sizes, NodEffort.allCases)
    haiku.longCostsMore = true
    let four: [NodEffort] = [.low, .medium, .high, .xhigh]
    func copilot(_ id: String, _ name: String, _ sizes: [Int]? = sizes) -> NodModel {
      model(id, name, sizes, four)
    }
    return [
      NodEngineOffer(
        engine: .claudeAgentSDK, status: .signedIn,
        models: [
          model("opus", "Opus", sizes, NodEffort.allCases),
          model("sonnet", "Sonnet", sizes, NodEffort.allCases), haiku,
        ]),
      NodEngineOffer(
        engine: .copilotSDK, status: .signedIn,
        models: [
          model("auto", "Auto", nil, []), copilot("gpt-6-sol", "GPT-6 Sol"),
          copilot("gpt-5.6-luna", "GPT-5.6 Luna"), copilot("claude-opus-5.5", "Claude Opus 5.5"),
          copilot("claude-sonnet-5", "Claude Sonnet 5"),
          copilot("gemini-3.8-flash", "Gemini 3.8 Flash"),
          copilot("gpt-5-mini", "GPT-5 Mini", [128_000]),
          copilot("kimi-k2.7", "Kimi K2.7 Code", [128_000]),
        ],
        plan: [
          NodPlanLeft(
            window: "month", left: 0.71, resetsAt: Date(timeIntervalSince1970: 1_798_797_600))
        ]),
      NodEngineOffer(
        engine: .codex, status: .signedIn, models: [model("sol", "GPT-6 Sol", nil, four)]),
      NodEngineOffer(
        engine: .antigravity, status: .signedIn, models: [model("pro", "Gemini 3 Pro", nil, four)]),
    ]
  }()

  private func facts(_ state: State) -> NodPickerFacts {
    let isHaiku = [.haikuShort, .haikuLong].contains(state)
    let isClaude = isHaiku || [.claudeShort, .claudeLong, .locked].contains(state)
    var facts = NodPickerFacts(
      offers: Self.offers, engine: isClaude ? .claudeAgentSDK : .copilotSDK,
      model: isHaiku ? "haiku" : isClaude ? "opus" : "claude-opus-5.5",
      modelName: isHaiku ? "Haiku" : isClaude ? "Opus" : "Claude Opus 5.5",
      picked: isClaude ? .medium : .high)
    facts.favorites = [facts.inUse]
    switch state {
    case .copilotShort, .claudeLong, .haikuShort, .oneSize, .sizeNotSaid, .noChoice: break
    case .claudeShort: facts.pickedContext = .short
    default: facts.pickedContext = .long
    }
    if state == .locked { facts.isWorking = true }
    if [.tooLong, .modelTooLong, .focusAnswer, .focusKeep].contains(state) {
      facts.contextNeeds = 300_000
    }
    if state == .savedForNewChats {
      facts.defaults.setDefault(
        "claude-opus-5.5", level: .high, context: .long, on: .copilotSDK, for: .sketch)
    }
    return facts
  }

  private func menu(_ state: State) -> NodPickerModel {
    let menu = NodPickerModel(facts: facts(state), actions: NodPickerActions(say: { _ in }))
    func mark(_ id: String) { menu.pick(NodModelChoice(engine: .copilotSDK, model: id)) }
    switch state {
    case .tooLong: menu.pickContext(.short, closes: true)
    case .modelTooLong, .oneSize: mark("gpt-5-mini")
    case .sizeNotSaid: mark("auto")
    case .locked: menu.open(.provider(.copilotSDK))
    case .noChoice: menu.open(.provider(.codex))
    case .focus: while menu.stop != .context { _ = menu.press(.tab) }
    case .focusAnswer, .focusKeep:
      while menu.stop != .context { _ = menu.press(.tab) }
      _ = menu.press(.left)
      if state == .focusKeep { _ = menu.press(.right) }
    default: break
    }
    return menu
  }

  private struct Picture: View {
    let menu: NodPickerModel
    let isNarrow: Bool

    var body: some View {
      let facts = menu.picker.facts
      let size = NodModelPickerView.size(isNarrow: isNarrow)
      VStack(alignment: .leading, spacing: 8) {
        NodModelPickerView(model: menu, isNarrow: isNarrow)
        HStack {
          NodModelButton(
            choice: facts.inUse, name: facts.modelName, level: menu.picker.level(of: facts.inUse),
            context: menu.picker.unusualContext(of: facts.inUse), isCompact: isNarrow,
            isOpen: true, action: {})
          Spacer(minLength: 0)
        }
        .padding(8)
        .frame(width: isNarrow ? size.width : 584)
        .background(RoundedRectangle(cornerRadius: 14).fill(NodTokens.Palette.surfaceMenu))
      }
      .padding(.leading, isNarrow ? 16 : 28)
      .padding(.top, isNarrow ? 16 : 24)
      .frame(
        width: isNarrow ? 380 : 640, height: isNarrow ? 640 : 600, alignment: .topLeading
      )
      .background(NodStyle.paneBackground)
      .environment(\.colorScheme, .dark)
    }
  }

  private func draw(_ view: some View, _ size: CGSize, _ name: String, at point: CGPoint? = nil)
    async throws
  {
    let host = NSHostingView(rootView: view)
    let window = NSWindow(
      contentRect: CGRect(origin: CGPoint(x: -9000, y: -9000), size: size), styleMask: .borderless,
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.appearance = NSAppearance(named: .darkAqua)
    window.contentView = host
    if point != nil { window.orderFrontRegardless() }
    defer { window.orderOut(nil) }
    for _ in 0..<4 {
      host.layoutSubtreeIfNeeded()
      try await Task.sleep(for: .milliseconds(80))
    }
    if let point {
      let event = try #require(
        NSEvent.mouseEvent(
          with: .leftMouseDown,
          location: CGPoint(x: point.x, y: size.height - point.y), modifierFlags: [],
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
          context: nil, eventNumber: 1, clickCount: 1, pressure: 0))
      window.sendEvent(event)
      try await Task.sleep(for: .milliseconds(250))
    }
    let rep = try #require(
      NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
    rep.size = size
    host.cacheDisplay(in: host.bounds, to: rep)
    #expect(NodSetupRenderTests.distinctColours(rep) > 3)
    let folder = NodSetupRenderTests.directory.appending(path: "context")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try #require(rep.representation(using: .png, properties: [:]))
      .write(to: folder.appending(path: "\(name).png"))
  }

  @Test(arguments: State.allCases, [false, true])
  func theContextLineIsDrawn(state: State, isNarrow: Bool) async throws {
    let size = isNarrow ? CGSize(width: 380, height: 640) : CGSize(width: 640, height: 600)
    // On "Short".
    let point = CGPoint(x: isNarrow ? 240 : 357, y: isNarrow ? 446 : 432)
    try await draw(
      Picture(menu: menu(state), isNarrow: isNarrow), size,
      "\(state.rawValue)-\(isNarrow ? "narrow" : "wide")",
      at: state == .pressed ? point : nil)
  }

  /// A pointer cannot rest on a window that is off screen, so hover is drawn with the style's own fill.
  @Test
  func theHoverFillIsDrawn() async throws {
    func size(_ title: String, isOn: Bool) -> some View {
      let style = NodPickerFill.segment(isOn: isOn, isEnabled: true, hasRing: false)
      return Button {
      } label: {
        Text(title).font(.nod(size: 12.5, weight: isOn ? .semibold : .regular))
          .foregroundStyle(NodStyle.ink).padding(.horizontal, 11).frame(minHeight: 28)
      }
      .buttonStyle(NodPickerFill(normal: style.hover, radius: style.radius))
    }
    try await draw(
      HStack(spacing: 24) {
        size("Short", isOn: false)
        size("Long", isOn: true)
      }
      .frame(width: 220, height: 60).background(NodTokens.Palette.surfaceMenu)
      .environment(\.colorScheme, .dark), CGSize(width: 220, height: 60), "hoverFill")
  }

  @Test
  func theButtonIsDrawn() async throws {
    func button(
      _ engine: NodEngine, _ name: String, _ level: NodEffort, _ context: NodContext?,
      isCompact: Bool = false, width: CGFloat? = nil
    ) -> some View {
      NodModelButton(
        choice: NodModelChoice(engine: engine, model: ""), name: name, level: level,
        context: context, isCompact: isCompact, isOpen: false, action: {}
      )
      .frame(maxWidth: width ?? .infinity, alignment: .leading)
    }
    let view = VStack(alignment: .leading, spacing: 10) {
      button(.claudeAgentSDK, "Sonnet", .medium, nil)
      button(.claudeAgentSDK, "Sonnet", .medium, .short)
      button(.copilotSDK, "Claude Opus 5.5", .high, nil)
      button(.copilotSDK, "Claude Opus 5.5", .high, .long)
      button(.copilotSDK, "Claude Opus 5.5", .high, .long, isCompact: true)
      button(
        .copilotSDK, "Claude Opus 5.5 with a long name", .xhigh, .long, isCompact: true,
        width: 250)
    }
    .padding(16)
    .frame(width: 380, height: 260, alignment: .topLeading)
    .background(NodStyle.paneBackground)
    .environment(\.colorScheme, .dark)
    try await draw(view, CGSize(width: 380, height: 260), "button")
  }
}
