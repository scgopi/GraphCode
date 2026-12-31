import Foundation
import GraphcodeKit
import Observation
import SwiftUI

/// What the open menu asks of the chat or the form it belongs to.
struct NodPickerActions {
  var pick: (NodModelChoice) -> Void = { _ in }
  var pickLevel: (NodModelChoice, NodEffort) -> Void = { _, _ in }
  var pickContext: (NodModelChoice, NodContext) -> Void = { _, _ in }
  var setFavorites: ([NodModelChoice]) -> Void = { _ in }
  var useForNewLoops: (NodModelChoice, NodEffort?, NodContext?) -> Void = { _, _, _ in }
  var signIn: (NodEngine) -> Void = { _ in }
  var changeAccount: (NodEngine) -> Void = { _ in }
  var openPage: (URL) -> Void = { _ in }
  var checkAgain: () -> Void = {}
  var lookForUpdate: () -> Void = {}
  var close: () -> Void = {}
  /// The search field keeps the keyboard, so VoiceOver is told what the keys do elsewhere.
  var say: (String) -> Void = { AccessibilityNotification.Announcement($0).post() }
}

/// The open menu with the keyboard in it. The search field stays the first responder all the
/// time, so letters always reach it, and `stop` is where Tab has gone to.
@MainActor
@Observable
final class NodPickerModel {
  enum Stop: Hashable {
    case search
    case link(Int)
    case button(Int)
    case level
    case context
    case newLoops
    /// To sum up the chat, or to leave it as it is.
    case answer(isYes: Bool)
    case tab(NodModelPicker.Tab)
  }

  enum Key: Equatable {
    case up, down, left, right, tab, backTab, enter, optionEnter, escape, space
    case command(Int)
  }

  private(set) var picker: NodModelPicker
  private(set) var stop = Stop.search
  @ObservationIgnored let actions: NodPickerActions

  init(facts: NodPickerFacts, actions: NodPickerActions = NodPickerActions()) {
    picker = NodModelPicker(facts: facts)
    self.actions = actions
  }

  func update(_ facts: NodPickerFacts) {
    guard facts != picker.facts else { return }
    picker.update(facts)
    if !stops.contains(stop) { stop = .search }
  }

  func open(_ tab: NodModelPicker.Tab) {
    picker.open(tab)
    stop = .search
    sayTab()
  }

  private func sayTab() {
    let words = [
      NodPickerWords.tab(picker.tab, in: picker), NodPickerWords.note(picker.tab, in: picker),
    ]
    actions.say(words.compactMap(\.self).joined(separator: ". "))
  }

  /// The tab the menu opens on is told by the window, all but this.
  func sayNote() {
    if let note = NodPickerWords.note(picker.tab, in: picker) { actions.say(note) }
  }

  func search(_ words: String) {
    guard words != picker.query else { return }
    picker.search(words)
    stop = .search
  }

  // MARK: Picking

  func pick(_ choice: NodModelChoice, closes: Bool = false) {
    guard picker.rows.contains(where: { $0.choice == choice && $0.isEnabled }) else { return }
    use(choice, closes: closes)
  }

  private func use(_ choice: NodModelChoice, closes: Bool) {
    if choice != picker.facts.inUse {
      if asksBefore(.model(choice)) { return }
      actions.pick(choice)
    }
    picker.mark(choice)
    actions.say("\(picker.title(of: choice)), from \(choice.engine.title)")
    if closes { actions.close() }
  }

  func pickLevel(_ level: NodEffort, closes: Bool) {
    guard case .strip(let levels, let selected, _, true) = picker.levels, levels.contains(level),
      let marked = picker.marked
    else { return }
    if level != selected || picker.facts.picked == nil || marked != picker.facts.inUse {
      if asksBefore(.level(marked, level)) { return }
      actions.pickLevel(marked, level)
    }
    if closes { actions.close() }
  }

  func pickContext(_ context: NodContext, closes: Bool) {
    guard case .strip(_, _, let selected, true) = picker.contexts, let marked = picker.marked else {
      return
    }
    if context != selected || marked != picker.facts.inUse {
      if asksBefore(.context(marked, context)) { return }
      useContext(marked, context)
    }
    if closes { actions.close() }
  }

  private func useContext(_ choice: NodModelChoice, _ context: NodContext) {
    actions.pickContext(choice, context)
    actions.say(NodPickerWords.picked(context, for: choice, in: picker))
  }

  // MARK: A chat that is too long

  private func asksBefore(_ change: NodModelPicker.Change) -> Bool {
    guard picker.asksBefore(change) else { return false }
    if let question = picker.question { actions.say("\(question.title). \(question.text)") }
    return true
  }

  func answer(isYes: Bool) {
    guard let change = picker.tooLong else { return }
    stop = .search
    guard isYes else { return picker.keep() }
    picker.mark(change.choice)
    switch change {
    case .model(let choice):
      actions.pick(choice)
      actions.say("\(picker.title(of: choice)), from \(choice.engine.title)")
    case .level(let choice, let level): actions.pickLevel(choice, level)
    case .context(let choice, let context): useContext(choice, context)
    }
    actions.close()
  }

  func star(_ choice: NodModelChoice) {
    var favorites = picker.facts.favorites
    if let index = favorites.firstIndex(of: choice) {
      favorites.remove(at: index)
    } else {
      favorites.append(choice)
    }
    actions.setFavorites(favorites)
  }

  /// `step` counts the rows that are shown; a favorite of a provider that is off keeps its place.
  func moveFavorite(_ choice: NodModelChoice, by step: Int) {
    let shown = picker.rows.map(\.choice)
    guard let from = shown.firstIndex(of: choice) else { return }
    let to = min(max(from + step, 0), shown.count - 1)
    guard to != from else { return }
    var favorites = picker.facts.favorites.filter { $0 != choice }
    guard let target = favorites.firstIndex(of: shown[to]) else { return }
    favorites.insert(choice, at: to > from ? target + 1 : target)
    actions.setFavorites(favorites)
  }

  func useForNewLoops() {
    guard let marked = picker.marked, picker.foot.newLoops?.isDone == false else { return }
    actions.useForNewLoops(marked, picker.level(of: marked), picker.unusualContext(of: marked))
  }

  func perform(_ action: NodPickerMessage.Action) {
    switch action {
    case .show(let engine): open(.provider(engine))
    case .clearSearch: search("")
    case .signIn(let engine):
      actions.close()
      actions.signIn(engine)
    case .changeAccount(let engine):
      actions.close()
      actions.changeAccount(engine)
    case .open(let page): actions.openPage(page)
    case .checkAgain: actions.checkAgain()
    case .lookForUpdate:
      actions.close()
      actions.lookForUpdate()
    case .use(let choice):
      picker.open(.provider(choice.engine))
      stop = .search
      use(choice, closes: false)
    case .connect: open(.connect)
    }
  }

  // MARK: Links

  struct Link: Equatable {
    var title: String
    var page: URL?
  }

  /// Under the cost line of a provider that works.
  var links: [Link] {
    guard !picker.isSearching, case .provider(let engine) = picker.tab, picker.isReady(engine),
      engine.isInstalledProgram
    else { return [] }
    return (engine.usagePage.map { [Link(title: "Manage usage", page: $0)] } ?? [])
      + [Link(title: "Change the account")]
  }

  func follow(_ link: Link) {
    if let page = link.page { return actions.openPage(page) }
    if case .provider(let engine) = picker.tab { perform(.changeAccount(engine)) }
  }

  // MARK: Keys

  private var stops: [Stop] {
    var stops = [Stop.search]
    stops += links.indices.map(Stop.link)
    stops += (picker.message?.buttons ?? connectButtons).indices.map(Stop.button)
    if case .strip(_, _, _, true) = picker.levels { stops.append(.level) }
    if case .strip(_, _, _, true) = picker.contexts { stops.append(.context) }
    if picker.tooLong != nil {
      stops += [.answer(isYes: true), .answer(isYes: false)]
    } else if picker.foot.newLoops?.isDone == false {
      stops.append(.newLoops)
    }
    return stops + picker.tabs.map(Stop.tab)
  }

  /// Returns whether the key meant something here. What it does not take is typed.
  func press(_ key: Key) -> Bool {
    let wasAsked = picker.tooLong
    let isTaken = take(key)
    if let asked = picker.tooLong, asked != wasAsked { stop = .answer(isYes: true) }
    return isTaken
  }

  private func take(_ key: Key) -> Bool {
    switch key {
    case .up, .down:
      stop = .search
      picker.stepMark(key == .up ? -1 : 1)
      if let row = picker.rows.first(where: { $0.choice == picker.marked }) {
        actions.say(row.words)
      }
    case .left, .right: return step(key == .left ? -1 : 1)
    case .tab, .backTab:
      let stops = stops
      let here = stops.firstIndex(of: stop) ?? 0
      stop = stops[(here + (key == .tab ? 1 : stops.count - 1)) % stops.count]
    case .enter:
      if stop != .search {
        activate()
      } else if let marked = picker.marked {
        pick(marked, closes: true)
      }
    case .space:
      guard stop != .search else { return false }
      activate()
    case .optionEnter:
      if let marked = picker.marked { star(marked) }
    case .escape:
      if picker.tooLong != nil {
        answer(isYes: false)
      } else if picker.query.isEmpty {
        actions.close()
      } else {
        search("")
      }
    case .command(let number):
      if let row = picker.rows.first(where: { $0.number == number }) {
        pick(row.choice, closes: true)
      }
    }
    return true
  }

  private func step(_ step: Int) -> Bool {
    switch stop {
    case .level:
      guard case .strip(let levels, let selected, _, true) = picker.levels else { return true }
      let here = selected.flatMap(levels.firstIndex(of:)) ?? (step > 0 ? -1 : levels.count)
      if levels.indices.contains(here + step) { pickLevel(levels[here + step], closes: false) }
      return true
    case .context:
      guard case .strip(_, _, let selected, true) = picker.contexts else { return true }
      let next: NodContext = step > 0 ? .long : .short
      if next != selected { pickContext(next, closes: false) }
      return true
    case .answer:
      stop = .answer(isYes: step < 0)
      return true
    case .tab:
      picker.stepTab(step)
      stop = .tab(picker.tab)
      sayTab()
      return true
    default:
      guard picker.query.isEmpty else { return false }
      picker.stepTab(step)
      stop = .search
      sayTab()
      return true
    }
  }

  private func activate() {
    switch stop {
    case .search: return
    case .link(let index): if links.indices.contains(index) { follow(links[index]) }
    case .button(let index):
      let buttons = picker.message?.buttons ?? connectButtons
      if buttons.indices.contains(index) { perform(buttons[index].action) }
    case .level:
      if case .strip(_, let selected?, _, true) = picker.levels {
        pickLevel(selected, closes: true)
      }
    case .context:
      if case .strip(_, _, let selected?, true) = picker.contexts {
        pickContext(selected, closes: true)
      }
    case .answer(let isYes): answer(isYes: isYes)
    case .newLoops: useForNewLoops()
    case .tab(let tab): open(tab)
    }
  }

  /// One for each provider, in the list of all of them.
  var connectButtons: [NodPickerMessage.Button] {
    guard picker.tab == .connect, !picker.isSearching else { return [] }
    return picker.facts.offers.map { offer in
      switch offer.status {
      case .signedIn, .loading, .failed, .unusable:
        return .init(title: "Change", action: .changeAccount(offer.engine))
      case .notSignedIn:
        return .init(title: "Sign in", action: .signIn(offer.engine))
      case .notInstalled:
        return .init(
          title: "How to install it",
          action: offer.engine.installPage.map { .open($0) } ?? .signIn(offer.engine))
      case .tooOld:
        return .init(
          title: "How to update it",
          action: offer.engine.installPage.map { .open($0) } ?? .signIn(offer.engine))
      case .tooNew: return .init(title: "Look for an update", action: .lookForUpdate)
      }
    }
  }
}

extension NodEngine {
  /// Where the provider shows what is left of the plan.
  var usagePage: URL? {
    self == .codex ? NodPlan.usagePage : nil
  }
}
