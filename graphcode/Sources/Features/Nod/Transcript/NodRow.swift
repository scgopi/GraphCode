import AppKit
import GraphcodeKit

/// One row of the message list: a block of an answer, a card, or a person's message.
struct NodRow: Equatable, Identifiable {
  enum Content: Equatable {
    case prose(NSAttributedString)
    case code(NodCodeBlock)
    case table(NodTable)
    case images([NodMarkdown.Image])
    case rule
    case prompt(NodEvent.UserMessage, origin: NodTurnOrigin, text: NodMarkdown)
    case note(String)
    case work(NodWorkSummary)
    case item(NodTranscript.Item)
    case answerActions(NodTranscript.Message)
    case turnSummary(NodEvent.TurnEnded)
    case status(String, since: Date)
    case compacted(Int)
    case queued(NodEvent.UserMessage, afterTurn: Int?)
    case afterTurn(Int)
    case empty(isStarting: Bool)
    case sideMark(NodSideMark)
  }

  var id: String
  var turn: Int
  var gap: CGFloat
  var indent: CGFloat = 0
  var isDimmed = false
  var content: Content

  var isProse: Bool { if case .prose = content { return true } else { return false } }
}

/// What the message list is drawn from. Equal inputs draw equal rows.
struct NodRowInput: Equatable {
  var transcript: NodTranscript
  var showsCompacted: Bool
  var hasAfterTurn: Bool
  var style: NodMarkdownStyle
  var sideMarks: [NodSideMark] = []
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
    var rows: [NodRow]
  }

  private var built: [Int: Built] = [:]
  private var style: NodMarkdownStyle?
  private var hasAfterTurn = false
  private var sideMarks: [NodSideMark] = []
  private var header: [NodRow] = []
  private var parsed: [String: (text: String, isLive: Bool, markdown: NodMarkdown)] = [:]

  /// Everything before `keep` is the same as last time.
  struct Update {
    var keep: Int
    var rows: [NodRow]
  }

  private var starts: [Int] = []
  private var shownTurns: [Int] = []
  private var count = 0

  func update(_ input: NodRowInput, lastTurns: Int? = nil) -> Update {
    if style != input.style || hasAfterTurn != input.hasAfterTurn {
      built = [:]
      parsed = [:]
      starts = []
      shownTurns = []
      style = input.style
      hasAfterTurn = input.hasAfterTurn
    }
    if sideMarks != input.sideMarks {
      sideMarks = input.sideMarks
      starts = []
      shownTurns = []
    }
    let transcript = input.transcript
    let compacted = transcript.turns.count(where: \.isCompacted)
    var turns =
      input.showsCompacted ? transcript.turns : transcript.turns.filter { !$0.isCompacted }
    let isPartial = lastTurns.map { $0 < turns.count } ?? false
    if let lastTurns { turns = turns.suffix(lastTurns) }

    var header: [NodRow] = []
    if let notice = input.notice, !transcript.turns.isEmpty {
      header.append(NodRow(id: "notice", turn: 0, gap: NodTokens.Space.l, content: .note(notice)))
    }
    if compacted > 0, !isPartial {
      header.append(
        NodRow(id: "compacted", turn: 0, gap: NodTokens.Space.m, content: .compacted(compacted)))
    }

    var keep: Int?
    var rows = header
    var newStarts: [Int] = []
    var newShown: [Int] = []
    for (index, turn) in turns.enumerated() {
      let isNewest = index == turns.count - 1
      let activity = isNewest && turn.isRunning ? transcript.activity ?? "" : nil
      let hit = built[turn.number].flatMap {
        $0.isNewest == isNewest && $0.activity == activity && $0.turn == turn ? $0.rows : nil
      }
      if hit == nil || index >= shownTurns.count || shownTurns[index] != turn.number
        || starts[index] != rows.count
      {
        if keep == nil { keep = rows.count }
      }
      newStarts.append(rows.count)
      newShown.append(turn.number)
      let made = hit ?? self.rows(for: turn, isNewest: isNewest, activity: activity, input.style)
      built[turn.number] = Built(turn: turn, isNewest: isNewest, activity: activity, rows: made)
      rows += made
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
    }
    let tail = keep ?? rows.count
    for (index, message) in transcript.queued.enumerated() {
      rows.append(
        NodRow(
          id: "queued.\(message.id)", turn: .max,
          gap: index == 0 ? NodTokens.Space.l : NodTokens.Space.s,
          content: .queued(message, afterTurn: transcript.currentTurn?.number)))
    }
    if transcript.turns.isEmpty, transcript.queued.isEmpty, input.notice == nil {
      rows.append(
        NodRow(
          id: "empty", turn: 0, gap: 40, content: .empty(isStarting: transcript.session == nil)))
    }
    starts = newStarts
    shownTurns = newShown
    let kept = header == self.header ? min(tail, count) : 0
    self.header = header
    count = rows.count
    return Update(keep: kept, rows: Array(rows[kept...]))
  }

  // MARK: One turn

  private func rows(
    for turn: NodTranscript.Turn, isNewest: Bool, activity: String?, _ style: NodMarkdownStyle
  ) -> [NodRow] {
    var rows: [NodRow] = []
    var last: NodMarkdown.Element?
    let prefix = "\(turn.number)."

    func add(_ id: String, gap: CGFloat, indent: CGFloat = 0, _ content: NodRow.Content) {
      rows.append(
        NodRow(
          id: prefix + id, turn: turn.number, gap: gap, indent: indent, isDimmed: turn.isCompacted,
          content: content))
    }

    if let prompt = turn.prompt {
      let shown = NodPromptText.shown(prompt.text)
      let text = markdown(
        "p." + prompt.id, shown, style, isLive: false, keepsLineBreaks: true, ink: NodInk.strong)
      add("prompt", gap: 24, .prompt(prompt, origin: turn.origin, text: text))
    } else if turn.origin == .timer || turn.origin == .goalCheck {
      add(
        "origin", gap: 24,
        .note(turn.origin == .timer ? "Timed run, turn \(turn.number)" : "After a goal check"))
    }

    let blocks = NodChatPresentation.blocks(for: turn)
    for block in blocks {
      switch block {
      case .work(let summary):
        add("work", gap: last == nil ? 10 : NodTokens.Space.m, .work(summary))
        last = nil
      case .item(.text(let message)):
        guard !message.text.allSatisfy(\.isWhitespace) else { continue }
        let isLive = !message.isFinal && turn.isRunning
        let text = markdown(message.id, message.text, style, isLive: isLive)
        for (index, part) in text.blocks.enumerated() {
          let gap =
            last.map { NodMarkdown.gap(from: $0, to: part.first) }
            ?? (part.first == .table ? NodTokens.Space.l : NodTokens.Space.m)
          add("\(message.id).\(index)", gap: gap, indent: part.indent, content(part.content))
          last = part.last
        }
      case .item(let item):
        add(item.id, gap: last == nil ? 10 : NodTokens.Space.m, .item(item))
        last = nil
      }
    }

    if let activity, !turn.items.contains(where: NodChatPaneView.isRunningTool) {
      add("status", gap: NodTokens.Space.m, .status(activity, since: turn.startedAt))
    }
    if !turn.isRunning, let answer = Self.answer(of: turn) {
      add("actions", gap: 6, .answerActions(answer))
    }
    if let ended = turn.ended, ended.filesChanged > 0 {
      add("summary", gap: 6, .turnSummary(ended))
    } else if turn.wasInterrupted {
      add("stopped", gap: 10, .note("Stopped"))
    }
    return rows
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
    keepsLineBreaks: Bool = false, ink: NSColor = NodInk.body
  ) -> NodMarkdown {
    if let hit = parsed[id], hit.isLive == isLive, hit.text == text { return hit.markdown }
    let markdown = NodMarkdown(
      text, style: style, isLive: isLive, keepsLineBreaks: keepsLineBreaks, ink: ink)
    parsed[id] = (text, isLive, markdown)
    return markdown
  }
}
