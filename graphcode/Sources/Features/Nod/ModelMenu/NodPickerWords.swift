import Foundation
import GraphcodeKit

/// Every sentence of the model menu that depends on something.
enum NodPickerWords {
  static let pickAModel = "Pick a model to see its levels."
  static let unavailable = "Switched off for your account"

  static func loops(_ loopType: LoopType) -> String {
    loopType == .sketch ? "chats" : "\(loopType.displayName.lowercased()) loops"
  }

  static func noLevel(_ model: String, comingBack level: NodEffort?) -> String {
    let words = "\(model) has no thinking level."
    guard let level else { return words }
    return words + " \(level.title) comes back when you pick a model that has one."
  }

  static func hint(_ level: NodEffort?, had picked: NodEffort?, in levels: [NodEffort]) -> String {
    guard let level else { return "" }
    if let picked, picked > level, let most = levels.max(), most < picked {
      return "You had \(picked.title). This model goes up to \(most.title)."
    }
    return level.detail
  }

  static let oneSize = "This model has one size"

  static func context(
    _ context: NodContext, on engine: NodEngine, longCostsMore: Bool = false, isNarrow: Bool
  ) -> String {
    switch (engine, context) {
    case (.claudeAgentSDK, .short):
      return isNarrow ? "Sums up sooner" : "Older messages are summed up sooner"
    case (.claudeAgentSDK, .long) where longCostsMore:
      return isNarrow ? "Costs more" : "For big projects, costs more"
    case (.claudeAgentSDK, .long):
      return isNarrow ? "For long chats" : "For big projects and long chats"
    case (_, .short): return "Good for most chats"
    case (_, .long):
      return isNarrow ? "Uses more of your plan" : "For big projects, uses more of your plan"
    }
  }

  /// "200K", "1M". Never more than the provider said.
  static func size(_ tokens: Int) -> String {
    guard tokens >= 1_000_000 else { return "\(tokens / 1000)K" }
    let (whole, tenth) = (tokens / 1_000_000, tokens % 1_000_000 / 100_000)
    return tenth == 0 ? "\(whole)M" : "\(whole).\(tenth)M"
  }

  static func picked(
    _ context: NodContext, for choice: NodModelChoice, in picker: NodModelPicker
  ) -> String {
    let words = [
      picker.name(of: choice), picker.level(of: choice)?.title, context.title,
      "from \(choice.engine.title)",
    ]
    return words.compactMap(\.self).joined(separator: ", ")
  }

  static func stillUses(_ model: String, from engine: NodEngine, isForm: Bool) -> String {
    "This \(isForm ? "loop" : "chat") still uses \(model), from \(engine.title)"
  }

  static func changing(to engine: NodEngine) -> String {
    "\(engine.title) gets what was said so far, and answers from your next message."
  }

  // MARK: Tabs

  /// What a tab says to VoiceOver and in its tooltip.
  static func tab(_ tab: NodModelPicker.Tab, in picker: NodModelPicker) -> String {
    switch tab {
    case .favorites: return "Favorites, \(models(picker.facts.favorites.count))"
    case .connect: return "Connect or set up a provider"
    case .provider(let engine):
      guard let offer = picker.offer(of: engine) else { return engine.title }
      return "\(engine.title), \(state(of: offer, in: picker))"
    }
  }

  /// Under the cost line, when the list alone would mislead.
  static func note(_ tab: NodModelPicker.Tab, in picker: NodModelPicker) -> String? {
    guard case .provider(let engine) = tab, picker.isAllowed(engine), picker.isReady(engine) else {
      return nil
    }
    return picker.offer(of: engine)?.note
  }

  static func state(of offer: NodEngineOffer, in picker: NodModelPicker) -> String {
    if !picker.isAllowed(offer.engine) { return notHere(offer.engine, picker.facts.loopType) }
    if let until = picker.facts.usedUp[offer.engine] {
      return "needs attention. " + usedUp(until: until)
    }
    switch offer.status {
    case .signedIn: return models(offer.models.count)
    case .notSignedIn: return offer.engine == .claudeAgentSDK ? "no API key" : "not signed in"
    case .notInstalled: return "not installed"
    case .loading: return "loading"
    case .failed: return "needs attention. The models did not load"
    case .tooOld: return "needs attention. Too old for Nod"
    case .tooNew: return "needs attention. Newer than Nod knows"
    case .unusable: return "needs attention"
    }
  }

  static func notHere(_ engine: NodEngine, _ loopType: LoopType) -> String {
    "not for \(loops(loopType))"
  }

  private static func models(_ count: Int) -> String { "\(count) model\(count == 1 ? "" : "s")" }

  // MARK: Who is billed

  static func billed(_ engine: NodEngine) -> String {
    switch engine {
    case .claudeAgentSDK: return "Your API key, in dollars"
    case .copilotSDK: return "Your Copilot plan"
    case .codex: return "Your ChatGPT plan"
    case .openCode: return "Your OpenCode sign-in"
    case .antigravity: return "Your Google sign-in"
    }
  }

  static func inlineBilled(_ engine: NodEngine) -> String {
    let words = billed(engine)
    return words.prefix(1).lowercased() + words.dropFirst()
  }

  static func capitalized(_ words: String) -> String {
    words.prefix(1).uppercased() + words.dropFirst()
  }

  static func costLine(_ engine: NodEngine, in picker: NodModelPicker, now: Date = Date())
    -> (who: String, left: String?)
  {
    let isReady = picker.isReady(engine)
    let who = engine == .codex && isReady ? "Using ChatGPT plan" : billed(engine)
    guard isReady || picker.offer(of: engine)?.status == .loading else { return (who, nil) }
    if let until = picker.facts.usedUp[engine] {
      return (
        who,
        ["Nothing left", until.map { "resets \(time($0, now: now))" }]
          .compactMap(\.self).joined(separator: ", ")
      )
    }
    if let plan = left(picker.offer(of: engine)?.plan ?? [], now: now) { return (who, plan) }
    guard engine == picker.facts.engine, let used = picker.facts.used else { return (who, nil) }
    return (who, "This chat has used \(used)")
  }

  /// The limit that is nearest: one that is far away stops nobody.
  static func left(
    _ plan: [NodPlanLeft], now: Date = Date(), calendar: Calendar = .current,
    locale: Locale = .current
  ) -> String? {
    let names = ["fiveHours": "five hours", "week": "this week", "month": "this month"]
    let known = plan.filter { names[$0.window] != nil && $0.left.isFinite }
    guard let least = known.min(by: { $0.left < $1.left }), let name = names[least.window] else {
      return nil
    }
    let share = Int((min(max(least.left, 0), 1) * 100).rounded(.down))
    let words = share == 0 ? "Nothing left" : "\(share)% of \(name) left"
    guard let resets = least.resetsAt, resets > now else { return words }
    return words + ", resets \(time(resets, now: now, calendar: calendar, locale: locale))"
  }

  /// "5:25 PM" today, "January 1" on another day.
  static func time(
    _ date: Date, now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current
  ) -> String {
    let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
    return calendar.isDate(date, inSameDayAs: now)
      ? date.formatted(style.hour().minute()) : date.formatted(style.month(.wide).day())
  }

  static func usedUp(until: Date?) -> String {
    until.map { "Used up until \(time($0))" } ?? "Used up"
  }
}

extension NodEffort {
  var title: String {
    self == .xhigh ? "Extra High" : rawValue.prefix(1).uppercased() + rawValue.dropFirst()
  }

  var detail: String {
    switch self {
    case .low: return "Quick answers"
    case .medium: return "Everyday work"
    case .high: return "Hard problems"
    case .xhigh: return "Long, difficult work"
    case .max: return "Slowest, uses most"
    }
  }
}

extension NodContext {
  var title: String { self == .short ? "Short" : "Long" }
}

/// A short heading, one or two sentences and at most two buttons, in place of the list.
struct NodPickerMessage: Equatable {
  enum Action: Equatable {
    case show(NodEngine)
    case clearSearch
    case signIn(NodEngine)
    case changeAccount(NodEngine)
    case open(URL)
    case checkAgain
    case lookForUpdate
    case use(NodModelChoice)
    case connect
  }

  struct Button: Equatable {
    var title: String
    var action: Action
    var isMain = false

    var opensPage: Bool { if case .open = action { return true } else { return false } }
  }

  var title: String
  var text: String
  var isAttention = false
  var buttons: [Button] = []
}

extension NodModelPicker {
  struct Question: Equatable {
    var title: String
    var text = "Nod would sum up the older messages first. You can still read them here."
    var yes = "Sum up and switch"
    var keep: String
  }

  /// What stands in place of the foot while the chat is too long for a pick.
  var question: Question? {
    guard let change = tooLong else { return nil }
    if case .context(let choice, let context) = change, choice == facts.inUse {
      return Question(
        title: "This chat is too long for \(context.title)",
        keep: "Keep \(context == .short ? NodContext.long.title : NodContext.short.title)")
    }
    return Question(
      title: "This chat is too long for \(name(of: change.choice))",
      keep: "Keep \(name(of: facts.inUse))")
  }

  /// What stands in place of the list, or over it when a plan is used up.
  var message: NodPickerMessage? {
    if isSearching { return rows.isEmpty ? noHits : nil }
    switch tab {
    case .connect: return nil
    case .favorites:
      guard rows.isEmpty else { return nil }
      return NodPickerMessage(
        title: "No favorites yet",
        text: "Point at a model and press its star. Your favorites from every provider then wait "
          + "here, on ⌘1 to ⌘9.",
        buttons: [showModels])
    case .provider(let engine):
      guard let offer = offer(of: engine) else { return nil }
      if !isAllowed(engine) { return onlyChats(engine) }
      if let until = facts.usedUp[engine] { return usedUp(engine, until) }
      return message(for: offer)
    }
  }

  private var showModels: NodPickerMessage.Button {
    let engine =
      isReady(facts.engine)
      ? facts.engine : facts.offers.map(\.engine).first(where: isReady) ?? facts.engine
    return .init(title: "Show \(engine.title) models", action: .show(engine))
  }

  private var noHits: NodPickerMessage {
    let ready = facts.offers.filter { isReady($0.engine) }.map(\.engine.title)
    return NodPickerMessage(
      title: "No model called \"\(query.trimmingCharacters(in: .whitespaces))\"",
      text: ready.isEmpty
        ? "No provider is set up yet."
        : "Nod looked in \(ready.formatted(.list(type: .and).locale(Locale(identifier: "en_GB")))).",
      buttons: [.init(title: "Clear the search", action: .clearSearch)])
  }

  private func onlyChats(_ engine: NodEngine) -> NodPickerMessage {
    let kind = facts.loopType.displayName.lowercased()
    return NodPickerMessage(
      title: NodPickerWords.capitalized(NodPickerWords.notHere(engine, facts.loopType)),
      text: "A \(kind) loop also works when nobody is there. "
        + "\(engine.title) needs a person to answer its questions.",
      buttons: [showModels])
  }

  private func usedUp(_ engine: NodEngine, _ until: Date?) -> NodPickerMessage {
    let plan = String(NodPickerWords.billed(engine))
    let back = until.map { date in
      let day = Calendar.current.isDateInToday(date) ? "today at" : "on"
      return "It comes back \(day) \(NodPickerWords.time(date))."
    }
    let others = facts.offers.map(\.engine).filter {
      $0 != engine && isReady($0) && !isUsedUp($0) && !isLocked($0)
    }
    var sentences = [back]
    var buttons: [NodPickerMessage.Button] = []
    if let first = others.first, let model = firstModel(of: first) {
      let isPaid = first == .claudeAgentSDK ? ", billed in dollars" : ""
      sentences.append("\(first.title) is ready now\(isPaid).")
      buttons.append(
        .init(title: "Use \(first.title), \(name(of: model))", action: .use(model), isMain: true))
      if others.count > 1, let model = firstModel(of: others[1]) {
        sentences.append("\(others[1].title) is ready too.")
        buttons.append(.init(title: "Use \(others[1].title)", action: .use(model)))
      }
    } else if !facts.isWorking, !facts.isSideChat, !facts.isOnHost {
      sentences.append("No other provider is set up.")
      buttons.append(.init(title: "Connect a provider", action: .connect, isMain: true))
    }
    return NodPickerMessage(
      title: "\(plan) is used up", text: sentences.compactMap(\.self).joined(separator: " "),
      isAttention: true, buttons: buttons)
  }

  /// What a loop of this kind would start on there.
  func firstModel(of engine: NodEngine) -> NodModelChoice? {
    guard let models = offer(of: engine)?.models, let first = models.first else { return nil }
    let usual = NodModelCatalog.model(
      of: NodPick(engine: engine, model: nil), for: facts.loopType)
    return NodModelChoice(
      engine: engine, model: models.contains { $0.id == usual.id } ? usual.id : first.id)
  }

  private func message(for offer: NodEngineOffer) -> NodPickerMessage? {
    let engine = offer.engine
    let name = engine.title
    let again = NodPickerMessage.Button(title: "Check again", action: .checkAgain)
    func page(_ title: String) -> [NodPickerMessage.Button] {
      (engine.installPage.map { [.init(title: title, action: .open($0), isMain: true)] } ?? [])
        + [again]
    }
    switch offer.status {
    case .signedIn, .loading: return nil
    case .notSignedIn: return notSignedIn(engine)
    case .notInstalled:
      return NodPickerMessage(
        title: "Not installed",
        text: "Nod works through the \(name) program, and it is not on this Mac yet.",
        buttons: page("How to install it"))
    case .tooOld(let version, let oldest):
      return NodPickerMessage(
        title: "\(name) is too old for Nod",
        text: "You have \(version). Nod needs \(oldest) or later, because older versions may act "
          + "without asking you.",
        isAttention: true, buttons: page("How to update it"))
    case .tooNew(let version, let tested):
      return NodPickerMessage(
        title: "\(name) is newer than Nod knows",
        text: "You have \(version). Nod works with \(tested). GraphCode looks for newly tested "
          + "versions each time it starts.",
        isAttention: true,
        buttons: [.init(title: "Look for an update", action: .lookForUpdate, isMain: true), again])
    case .unusable(let words):
      return NodPickerMessage(
        title: "\(name) cannot be used", text: words, isAttention: true, buttons: [again])
    case .failed:
      return NodPickerMessage(
        title: "The models did not load",
        text:
          "\(engine == .copilotSDK ? "GitHub" : name) did not answer. Check that this Mac is online, then try again.",
        isAttention: true,
        buttons: [.init(title: "Try again", action: .checkAgain, isMain: true)])
    }
  }

  private func notSignedIn(_ engine: NodEngine) -> NodPickerMessage {
    let (title, text, button): (String, String, String)
    switch engine {
    case .claudeAgentSDK:
      title = "No API key"
      text =
        "Add a key from your Anthropic account. It stays in the Keychain on this Mac, and "
        + "Anthropic bills you for what you use."
      button = "Add an API key"
    case .copilotSDK:
      title = "Not signed in"
      text = "Sign in with the GitHub account that has your Copilot plan."
      button = "Sign in with GitHub"
    case .codex:
      title = "Not signed in"
      text = "Sign in with your ChatGPT account. The sign-in opens in your browser."
      button = "Continue with ChatGPT"
    case .openCode:
      title = "Not signed in"
      text = "Sign in to \(engine.title) in a terminal, then come back."
      button = "Set up \(engine.title)"
    case .antigravity:
      title = "Not signed in"
      text = "Sign in with your Google account in Antigravity, then come back."
      button = "Open Antigravity"
    }
    return NodPickerMessage(
      title: title, text: text,
      buttons: [.init(title: button, action: .signIn(engine), isMain: true)])
  }
}
