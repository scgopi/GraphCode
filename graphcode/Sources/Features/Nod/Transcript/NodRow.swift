import AppKit
import GraphcodeKit

/// The last words of a turn, and when they were done.
struct NodAnswer: Equatable {
  var message: NodTranscript.Message
  var endedAt: Date?
  var seconds: TimeInterval
  var isNewest: Bool
  var canFork = false
  var tables: [NodPlacedTable] = []

  var when: String {
    guard let endedAt else { return "" }
    let took = NodChatPresentation.elapsed(seconds: Int(seconds))
    return NodMoment.short(endedAt) + (seconds >= 1 ? ", took \(took)" : "")
  }
}

/// A table of an answer, by the row that shows it.
struct NodPlacedTable: Equatable, Identifiable {
  var id: String
  var table: NodTable
}

/// A loop that began as a copy of this chat.
struct NodForkMark: Equatable, Identifiable, Sendable {
  var id: UUID
  var title: String
  var at: Date
}

/// The turns a shortened chat no longer shows.
struct NodShortened: Equatable {
  var first: Int
  var last: Int
  var from: Date
  var to: Date

  init?(_ turns: [NodTranscript.Turn]) {
    let turns = turns.filter(\.isCompacted)
    guard let first = turns.first, let last = turns.last else { return nil }
    self.first = first.number
    self.last = last.number
    from = first.startedAt
    to = last.endedAt ?? last.startedAt
  }

  var words: String {
    (first == last ? "Turn \(first)" : "Turns \(first) to \(last)")
      + " shortened, \(NodMoment.time(from)) to \(NodMoment.time(to))"
  }
}

/// One row of the message list: a block of an answer, a card, or a person's message.
struct NodRow: Equatable, Identifiable {
  enum Content: Equatable {
    case prose(NSAttributedString)
    case code(NodCodeBlock)
    case table(NodTable)
    case images([NodPicture])
    case rule
    case prompt(
      NodEvent.UserMessage, origin: NodTurnOrigin, text: NodMarkdown, at: Date, NodVersion?)
    case divider(String, isStrong: Bool)
    case note(String)
    case activity(NodActivity, isOpen: Bool)
    case step(NodStep, isOpen: Bool, NodFramePlace)
    case item(NodTranscript.Item)
    case review([NodTranscript.HunkCard])
    case checklist(NodEvent.Checklist, isFinished: Bool, isOpen: Bool)
    case answerActions(NodAnswer)
    case changedFiles(NodTurnChanges)
    case document(NodDocument)
    case stopped(String, canContinue: Bool, canUndo: Bool)
    case status(String, since: Date)
    case sources([NodSource], isOpen: Bool)
    case forked(NodForkMark)
    case compacted(NodShortened)
    case queued(NodEvent.UserMessage, afterTurn: Int?)
    /// Said while Nod worked, by the person or a loop.
    case sent(NodEvent.UserMessage, NodMarkdown)
    case afterTurn(Int)
    case sideMark(NodSideMark)
    case gitNote(NodGitNote)
  }

  var id: String
  var turn: Int
  var gap: CGFloat
  var indent: CGFloat = 0
  var isDimmed = false
  var content: Content

  /// Where the arrow keys stop.
  var isStop: Bool {
    switch content {
    case .prompt, .activity, .answerActions: return true
    default: return false
    }
  }

  var part: NodMessagePart {
    if case .prompt = content { return NodMessagePart(turn: turn, isPrompt: true) }
    return NodMessagePart(turn: turn, isPrompt: false)
  }

  var isProse: Bool { if case .prose = content { return true } else { return false } }
}

/// What the message list is drawn from. Equal inputs draw equal rows.
struct NodRowInput: Equatable {
  var transcript: NodTranscript
  var showsCompacted: Bool
  /// Steps opened or folded by hand, by row.
  var folds: [String: Bool] = [:]
  var opensEverything = false
  var hasAfterTurn: Bool
  var style: NodMarkdownStyle
  /// The folder the files in an answer are looked up in.
  var files = NodFileFacts()
  var sideMarks: [NodSideMark] = []
  var gitNotes: [NodGitNote] = []
  var forks: [NodForkMark] = []
  /// Which version of a message that was sent again is shown, by the number of the first.
  var shownVersions: [Int: Int] = [:]
  /// When the person went to another app. Turns that began after it are marked as new.
  var leftAt: Date?
  /// The start of the current day, for the dividers between days.
  var today = Calendar.current.startOfDay(for: Date())
  /// A line above the first message.
  var notice: String?
}

/// Turns a transcript into rows. Rows of a turn that has not changed are kept from the last
/// time, so an arriving answer costs the same in a long chat as in a new one. Used from one
/// queue at a time.
final class NodRowBuilder {
  private struct Built {
    var turn: NodTranscript.Turn
    var isNewest: Bool
    var activity: String?
    var version: NodVersion?
    var canFork: Bool
    var rows: [NodRow]
    var foldable: Set<String>
  }

  private var folds: [String: Bool] = [:]
  private var opensEverything = false
  private var leftAt: Date?
  private var today = Date.distantPast
  private var built: [Int: Built] = [:]
  private var style: NodMarkdownStyle?
  private var files = NodFileFacts()
  private var hasAfterTurn = false
  private var sideMarks: [NodSideMark] = []
  private var gitNotes: [NodGitNote] = []
  private var forks: [NodForkMark] = []
  private var header: [NodRow] = []
  private struct Parsed {
    var text: String
    var isLive: Bool
    var facts: NodFileFacts
    var markdown: NodMarkdown
  }

  private var parsed: [String: Parsed] = [:]

  /// Everything before `keep` is the same as last time.
  struct Update {
    var keep: Int
    var rows: [NodRow]
  }

  private var starts: [Int] = []
  private var shownTurns: [Int] = []
  private var count = 0

  /// Every row there is, for a search.
  func allRows(_ input: NodRowInput) -> [NodRow] {
    count = 0
    return update(input).rows
  }

  func update(_ input: NodRowInput, lastTurns: Int? = nil) -> Update {
    adopt(input)
    let transcript = input.transcript.showing(input.shownVersions)
    let isEarlier = transcript.turns.last?.number != input.transcript.turns.last?.number
    let versions = input.transcript.versionsByTurn()
    var turns =
      input.showsCompacted ? transcript.turns : transcript.turns.filter { !$0.isCompacted }
    let isPartial = lastTurns.map { $0 < turns.count } ?? false
    if let lastTurns { turns = turns.suffix(lastTurns) }

    let header = self.header(transcript, notice: input.notice, isPartial: isPartial)
    var keep: Int?
    var rows = header
    var newStarts: [Int] = []
    var newShown: [Int] = []
    for (index, turn) in turns.enumerated() {
      let isNewest = index == turns.count - 1 && !isEarlier
      let version = versions[turn.number]
      let next = index + 1 < turns.count ? turns[index + 1] : nil
      let canFork =
        !isEarlier && (next == nil || (next?.ended?.mark != nil && next?.isCompacted == false))
      let activity = isNewest && turn.isRunning ? transcript.activity ?? "" : nil
      let hit = built[turn.number].flatMap {
        $0.isNewest == isNewest && $0.activity == activity && $0.version == version
          && $0.canFork == canFork && $0.turn == turn ? $0.rows : nil
      }
      if hit == nil || index >= shownTurns.count || shownTurns[index] != turn.number
        || starts[index] != rows.count
      {
        if keep == nil { keep = rows.count }
      }
      newStarts.append(rows.count)
      newShown.append(turn.number)
      let place = Place(isNewest: isNewest, version: version, canFork: canFork)
      let made = hit ?? self.rows(for: turn, place, activity: activity, input.style)
      if hit == nil {
        built[turn.number] = Built(
          turn: turn, isNewest: isNewest, activity: activity, version: version,
          canFork: canFork, rows: made,
          foldable: Self.foldable(made))
      }
      rows += dividers(before: turn, after: index > 0 ? turns[index - 1] : nil)
      rows += made
      rows += marks(under: turn, before: next)
    }
    let tail = keep ?? rows.count
    if isEarlier, let last = turns.last {
      rows.append(
        NodRow(
          id: "earlier", turn: last.number, gap: NodTokens.Space.l,
          content: .note("An earlier version. Nod knows only the newest one.")))
    }
    if !isEarlier { rows += queued(transcript, input.style) }
    starts = newStarts
    shownTurns = newShown
    let kept = header == self.header ? min(tail, count) : 0
    self.header = header
    count = rows.count
    return Update(keep: kept, rows: Array(rows[kept...]))
  }

  private func adopt(_ input: NodRowInput) {
    opensEverything = input.opensEverything
    if style != input.style || hasAfterTurn != input.hasAfterTurn || files != input.files {
      built = [:]
      parsed = [:]
      starts = []
      shownTurns = []
      style = input.style
      files = input.files
      hasAfterTurn = input.hasAfterTurn
    }
    if folds != input.folds {
      let changed = Set(folds.keys).union(input.folds.keys)
        .filter { folds[$0] != input.folds[$0] }
      built = built.filter { $0.value.foldable.isDisjoint(with: changed) }
      folds = input.folds
    }
    if sideMarks != input.sideMarks || gitNotes != input.gitNotes || forks != input.forks
      || leftAt != input.leftAt || today != input.today
    {
      sideMarks = input.sideMarks
      gitNotes = input.gitNotes
      forks = input.forks
      leftAt = input.leftAt
      today = input.today
      starts = []
      shownTurns = []
    }
  }

  private func header(_ transcript: NodTranscript, notice: String?, isPartial: Bool) -> [NodRow] {
    var header: [NodRow] = []
    if let notice = notice, !transcript.turns.isEmpty {
      header.append(NodRow(id: "notice", turn: 0, gap: NodTokens.Space.l, content: .note(notice)))
    }
    let instructions = NodInstructionWords.lines(transcript.session?.instructions ?? [])
    if !instructions.isEmpty, !transcript.turns.isEmpty {
      header.append(
        NodRow(
          id: "instructions", turn: 0, gap: NodTokens.Space.l,
          content: .note(instructions.joined(separator: "\n"))))
    }
    if let shortened = NodShortened(transcript.turns), !isPartial {
      header.append(
        NodRow(id: "compacted", turn: 0, gap: NodTokens.Space.l, content: .compacted(shortened)))
    }
    return header
  }

  private func marks(under turn: NodTranscript.Turn, before next: NodTranscript.Turn?) -> [NodRow] {
    var rows: [NodRow] = []
    for note in gitNotes where note.turn == turn.number {
      rows.append(
        NodRow(
          id: "git.\(note.id)", turn: turn.number, gap: 10, isDimmed: turn.isCompacted,
          content: .gitNote(note)))
    }
    for fork in forks
    where fork.at >= turn.startedAt && fork.at < (next?.startedAt ?? .distantFuture) {
      rows.append(
        NodRow(
          id: "fork.\(fork.id)", turn: turn.number, gap: 10, isDimmed: turn.isCompacted,
          content: .forked(fork)))
    }
    for mark in sideMarks where mark.turn == turn.number {
      rows.append(
        NodRow(
          id: "side.\(mark.id)", turn: turn.number, gap: 10, isDimmed: turn.isCompacted,
          content: .sideMark(mark)))
    }
    if hasAfterTurn {
      rows.append(
        NodRow(
          id: "\(turn.number).after", turn: turn.number, gap: 0, content: .afterTurn(turn.number))
      )
    }
    return rows
  }

  private func sent(_ message: NodEvent.UserMessage, _ style: NodMarkdownStyle) -> NodRow.Content {
    .sent(
      message,
      markdown(
        "p." + message.id, message.text, style, isLive: false, keepsLineBreaks: true,
        ink: NodInk.strong))
  }

  private func queued(_ transcript: NodTranscript, _ style: NodMarkdownStyle) -> [NodRow] {
    let next = transcript.queued.filter { $0.id == transcript.beginsNext }
    var rows = (next + transcript.forPerson).map { message in
      NodRow(
        id: "forPerson.\(message.id)", turn: .max, gap: NodTokens.Space.l,
        content: transcript.isHeldBack(message)
          ? .queued(message, afterTurn: nil) : sent(message, style))
    }
    // While a turn runs, what waits is shown on top of the message box.
    guard !transcript.isRunning, transcript.heldMessage == nil else { return rows }
    for (index, message) in transcript.queued.filter({ $0.id != transcript.beginsNext })
      .enumerated()
    {
      rows.append(
        NodRow(
          id: "queued.\(message.id)", turn: .max,
          gap: index == 0 ? NodTokens.Space.l : NodTokens.Space.s,
          content: .queued(message, afterTurn: transcript.currentTurn?.number)))
    }
    return rows
  }

  private func dividers(before turn: NodTranscript.Turn, after previous: NodTranscript.Turn?)
    -> [NodRow]
  {
    guard let previous else { return [] }
    var rows: [NodRow] = []
    func add(_ id: String, _ text: String, isStrong: Bool) {
      rows.append(
        NodRow(
          id: "\(turn.number).\(id)", turn: turn.number, gap: NodTokens.Space.xl,
          content: .divider(text, isStrong: isStrong)))
    }
    if previous.startedAt > .distantPast,
      !Calendar.current.isDate(previous.startedAt, inSameDayAs: turn.startedAt)
    {
      let day = NodMoment.day(turn.startedAt, now: today)
      add("day", day.prefix(1).uppercased() + day.dropFirst(), isStrong: false)
    }
    if let leftAt, turn.startedAt > leftAt, previous.startedAt <= leftAt {
      add("new", "New since you left, \(NodMoment.time(leftAt))", isStrong: true)
    }
    return rows
  }

}

// MARK: One turn

extension NodRowBuilder {
  private func isOpened(_ id: String) -> Bool { opensEverything || folds[id] ?? false }

  private struct Place {
    var isNewest: Bool
    var version: NodVersion?
    var canFork: Bool
  }

  private struct TurnRows {
    let turn: NodTranscript.Turn
    var rows: [NodRow] = []
    /// The line of the steps says what Nod does now.
    var saysNow = false
    var isAfterText = false

    var prefix: String { "\(turn.number)." }

    mutating func add(_ id: String, gap: CGFloat, indent: CGFloat = 0, _ content: NodRow.Content) {
      rows.append(
        NodRow(
          id: prefix + id, turn: turn.number, gap: gap, indent: indent, isDimmed: turn.isCompacted,
          content: content))
    }
  }

  private func rows(
    for turn: NodTranscript.Turn, _ place: Place, activity: String?, _ style: NodMarkdownStyle
  ) -> [NodRow] {
    var made = TurnRows(turn: turn)
    var facts = files
    facts.changes = files.changes(in: turn)
    let sources = turn.isRunning ? [] : NodSource.all(in: turn)
    facts.sources = Dictionary(
      sources.map { ($0.url.absoluteString, $0.number) }, uniquingKeysWith: { first, _ in first })
    addPrompt(place, style, to: &made)
    addBlocks(facts, style, to: &made)
    addEnd(place, activity: activity, sources: sources, changes: facts.changes, to: &made)
    return made.rows
  }

  private func addPrompt(_ place: Place, _ style: NodMarkdownStyle, to made: inout TurnRows) {
    let turn = made.turn
    if let prompt = turn.prompt {
      let shown =
        files.host == nil
        ? NodPromptText.shown(prompt.text) : NodPromptText.shown(prompt.text, read: { _ in nil })
      let text = markdown(
        "p." + prompt.id, shown, style, isLive: false, keepsLineBreaks: true, ink: NodInk.strong)
      made.add(
        "prompt", gap: NodTokens.Space.xxxl,
        .prompt(prompt, origin: turn.origin, text: text, at: turn.startedAt, place.version))
    } else if turn.origin == .timer || turn.origin == .goalCheck {
      made.add(
        "origin", gap: 24,
        .note(turn.origin == .timer ? "Timed run, turn \(turn.number)" : "After a goal check"))
    }
  }

  private func addBlocks(
    _ facts: NodFileFacts, _ style: NodMarkdownStyle, to made: inout TurnRows
  ) {
    let turn = made.turn
    var last: NodMarkdown.Element?
    let blocks = NodChatPresentation.blocks(for: turn)
    for block in blocks {
      switch block {
      case .activity(let activity):
        made.rows += self.rows(for: activity, in: turn, gap: last == nil ? 10 : NodTokens.Space.m)
        made.saysNow = activity.now != nil
        last = nil
      case .item(.text(let message)):
        guard !message.text.allSatisfy(\.isWhitespace) else { continue }
        let isLive = !message.isFinal && turn.isRunning
        let text = markdown(message.id, message.text, style, isLive: isLive, facts: facts)
        for (index, part) in text.blocks.enumerated() {
          let gap =
            last.map { NodMarkdown.gap(from: $0, to: part.first) }
            ?? (part.first == .table ? NodTokens.Space.l : NodTokens.Space.m)
          made.add("\(message.id).\(index)", gap: gap, indent: part.indent, content(part.content))
          last = part.last
        }
      case .review(let hunks):
        made.add(block.id, gap: NodTokens.Space.m, .review(hunks))
        last = nil
      case .item(.checklist(let list)):
        guard !list.items.isEmpty else { continue }
        let id = "list:\(list.listID)"
        made.add(
          id, gap: NodTokens.Space.m,
          .checklist(list, isFinished: !turn.isRunning, isOpen: isOpened(made.prefix + id)))
        last = nil
      case .item(.steer(let message)):
        made.add(block.id, gap: NodTokens.Space.m, sent(message, style))
        last = nil
      case .item(let item):
        made.add(item.id, gap: last == nil ? 10 : NodTokens.Space.m, .item(item))
        last = nil
      }
    }
    made.isAfterText = last != nil
  }

  private func addEnd(
    _ place: Place, activity: String?, sources: [NodSource], changes: [NodFileChange],
    to made: inout TurnRows
  ) {
    let turn = made.turn
    let isNewest = place.isNewest
    if let activity, !made.saysNow, !turn.isWaiting {
      let thought = turn.runningThought
      made.add(
        "status", gap: made.isAfterText ? NodTokens.Space.m : 10,
        .status(
          thought == nil ? activity : "Thinking", since: thought?.startedAt ?? turn.startedAt))
    }
    let isStopped = turn.wasStopped || turn.wasInterrupted
    if !sources.isEmpty {
      made.add(
        "sources", gap: NodTokens.Space.m,
        .sources(sources, isOpen: isOpened(made.prefix + "sources")))
    }
    if !turn.isRunning, !isStopped, let answer = Self.answer(of: turn) {
      made.add(
        "actions", gap: NodTokens.Space.s,
        .answerActions(
          NodAnswer(
            message: answer, endedAt: turn.endedAt,
            seconds: turn.endedAt.map { $0.timeIntervalSince(turn.startedAt) } ?? 0,
            isNewest: isNewest, canFork: place.canFork,
            tables: made.rows.compactMap {
              guard case .table(let table) = $0.content else { return nil }
              return NodPlacedTable(id: $0.id, table: table)
            })))
    }
    if !turn.isRunning { addDocuments(changes, to: &made) }
    if isStopped {
      let isKept = turn.items.contains {
        if case .hunk(let card) = $0 { return card.decision == .accept } else { return false }
      }
      made.add(
        "stopped", gap: NodTokens.Space.m,
        .stopped(
          Self.stopped(turn), canContinue: isNewest,
          canUndo: isNewest && !turn.wasCut && isKept))
    } else if let ended = turn.ended, ended.filesChanged > 0 || !changes.isEmpty {
      made.add(
        "summary", gap: NodTokens.Space.m,
        .changedFiles(
          NodTurnChanges(
            files: changes, others: max(ended.filesChanged - changes.count, 0),
            added: ended.added, removed: ended.removed)))
    }
  }

  private func addDocuments(_ changes: [NodFileChange], to made: inout TurnRows) {
    let turn = made.turn
    for change in changes where change.isNew && NodFileReference(path: change.path).isMarkdown {
      guard let directory = files.directory, !change.path.hasPrefix("/"),
        let document = NodDocument(path: directory + "/" + change.path)
      else { continue }
      made.rows.insert(
        NodRow(
          id: made.prefix + "doc." + change.path, turn: turn.number, gap: NodTokens.Space.l,
          isDimmed: turn.isCompacted, content: .document(document)),
        at: made.rows.last.map {
          if case .answerActions = $0.content {
            return made.rows.count - 1
          } else {
            return made.rows.count
          }
        } ?? 0)
    }
  }

  /// The line, and every step under it once the person opened it.
  private func rows(for activity: NodActivity, in turn: NodTranscript.Turn, gap: CGFloat)
    -> [NodRow]
  {
    let prefix = "\(turn.number)."
    let isOpen = isOpened(prefix + activity.id)
    var rows = [
      NodRow(
        id: prefix + activity.id, turn: turn.number, gap: gap, isDimmed: turn.isCompacted,
        content: .activity(activity, isOpen: isOpen))
    ]
    guard isOpen, activity.canOpen else { return rows }
    for (index, step) in activity.steps.enumerated() {
      let id = prefix + step.id
      rows.append(
        NodRow(
          id: id, turn: turn.number, gap: index == 0 ? NodTokens.Space.s : 0,
          isDimmed: turn.isCompacted,
          content: .step(
            step, isOpen: isOpened(id),
            NodFramePlace(isFirst: index == 0, isLast: index == activity.steps.count - 1))))
    }
    return rows
  }

  private static func stopped(_ turn: NodTranscript.Turn) -> String {
    var words = turn.wasCut ? "Stopped by a restart" : "You stopped Nod"
    if turn.wasStopped, let endedAt = turn.endedAt { words += ", \(NodMoment.time(endedAt))" }
    let decisions = turn.items.compactMap { item in
      if case .hunk(let card) = item { return card.decision } else { return nil }
    }
    if !turn.wasCut, !decisions.isEmpty, decisions.allSatisfy({ $0 == .reject }) {
      return words + ". Its edits were undone."
    }
    guard let files = turn.ended?.filesChanged, files > 0 else { return words + "." }
    return words + ". Edits to \(files) file\(files == 1 ? "" : "s") were kept."
  }

  private static func foldable(_ rows: [NodRow]) -> Set<String> {
    Set(
      rows.compactMap { row in
        switch row.content {
        case .activity, .step, .checklist, .sources: return row.id
        default: return nil
        }
      })
  }

  private static func answer(of turn: NodTranscript.Turn) -> NodTranscript.Message? {
    turn.items.reversed().lazy.compactMap { item in
      if case .text(let message) = item, message.isFinal, !message.text.isEmpty {
        return message
      }
      return nil
    }.first
  }

  private func content(_ content: NodMarkdown.Content) -> NodRow.Content {
    switch content {
    case .prose(let text): return .prose(text)
    case .code(let code): return .code(code)
    case .table(let table): return .table(table)
    case .images(let images): return .images(images)
    case .rule: return .rule
    }
  }

  private func markdown(
    _ id: String, _ text: String, _ style: NodMarkdownStyle, isLive: Bool,
    keepsLineBreaks: Bool = false, ink: NSColor = NodInk.body, facts: NodFileFacts? = nil
  ) -> NodMarkdown {
    let files = facts ?? files
    // The rest of the facts empties the whole cache when it changes.
    if let hit = parsed[id], hit.isLive == isLive, hit.text == text,
      hit.facts.changes == files.changes, hit.facts.sources == files.sources
    {
      return hit.markdown
    }
    let markdown = NodMarkdown(
      text, style: style, isLive: isLive, keepsLineBreaks: keepsLineBreaks, ink: ink, files: files)
    parsed[id] = Parsed(text: text, isLive: isLive, facts: files, markdown: markdown)
    return markdown
  }
}
