import ComposableArchitecture
import GraphcodeKit
import SwiftUI

/// One line over a Nod chat: its name, where it stands, its goal and the loops around it.
/// Opened, it shows each part of the goal with what was seen.
struct NodGoalLine: View {
  let chat: StoreOf<NodChatFeature>
  let context: NodGraphContext
  let onOpenLoop: (UUID) -> Void
  let onRestart: () -> Void
  let onShowInGraph: () -> Void
  /// The bar over the loop says the line already. Without one this is where it stands.
  var showsLine = true

  @State private var width: CGFloat = 900

  private var isCompact: Bool { width < NodTokens.Width.compactPaneBelow }

  var body: some View {
    VStack(spacing: 0) {
      if showsLine {
        line
        Rectangle().fill(NodStyle.hairline).frame(height: 1)
      }
      if chat.isGoalExpanded { details }
    }
    .frame(maxWidth: .infinity)
    .background(NodStyle.paneBackground)
    .onGeometryChange(for: CGFloat.self) {
      $0.size.width
    } action: {
      width = $0
    }
  }

  // MARK: Folded

  private var line: some View {
    let phase = NodChatPhase(chat.state)
    return HStack(spacing: 16) {
      Text(context.title.isEmpty ? chat.loopTitle : context.title)
        .font(.nod(size: 13, weight: .semibold))
        .foregroundStyle(NodStyle.ink)
        .layoutPriority(1)
      if !isCompact || chat.goal == nil {
        TimelineView(.periodic(from: .now, by: 10)) { timeline in
          Text(phase.words(now: timeline.date))
        }
        .fixedSize()
      }
      if let goal = goalWords {
        if isMet {
          HStack(spacing: 6) {
            Image(systemName: "checkmark").font(.nod(size: 10, weight: .semibold))
            Text("Goal met")
          }
          .foregroundStyle(NodStyle.ink)
          .fixedSize()
        } else {
          Text(goal).fixedSize()
        }
      }
      if !isCompact, let links = Self.links(context) {
        Text(links).foregroundStyle(NodStyle.muted)
      }
      Spacer(minLength: 0)
      if phase.needsPerson || chat.transcript.openCard != nil { NodNeedsYou() }
      Button {
        chat.send(.goalHeaderToggled)
      } label: {
        HStack(spacing: 6) {
          if !isCompact { Text(chat.isGoalExpanded ? "Close" : "Details") }
          Image(systemName: chat.isGoalExpanded ? "chevron.up" : "chevron.down")
            .font(.nod(size: 9, weight: .medium))
        }
        .padding(.horizontal, 6)
        .frame(minHeight: 24)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel(chat.isGoalExpanded ? "Close details" : "Details")
    }
    .font(.nod(size: 12))
    .foregroundStyle(NodStyle.secondary)
    .lineLimit(1)
    .padding(.leading, isCompact ? 16 : 24)
    .padding(.trailing, 14)
    .frame(height: NodTokens.Width.goalLineHeight)
  }

  private var isMet: Bool { chat.transcript.lastGoalCheck?.met == true }

  private var goalWords: String? {
    guard chat.goal != nil else { return nil }
    guard let check = chat.transcript.lastGoalCheck, !check.clauses.isEmpty else {
      return isCompact ? "Goal set" : "Goal: not checked yet"
    }
    let met = check.clauses.count(where: \.met)
    return isCompact
      ? "Goal \(met) of \(check.clauses.count)"
      : "Goal: \(met) of \(check.clauses.count) checks met"
  }

  static func links(_ context: NodGraphContext) -> String? {
    func names(_ loops: [NodGraphContext.Neighbour]) -> String {
      ListFormatter.localizedString(byJoining: loops.map(\.title))
    }
    var parts: [String] = []
    if !context.from.isEmpty { parts.append("from \(names(context.from))") }
    if !context.to.isEmpty { parts.append("hands to \(names(context.to))") }
    if !context.beside.isEmpty { parts.append("beside \(names(context.beside))") }
    guard !parts.isEmpty else { return nil }
    let line = parts.joined(separator: ", ")
    return line.prefix(1).uppercased() + line.dropFirst()
  }

  // MARK: Opened

  private var details: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(alignment: .firstTextBaseline, spacing: 10) {
        Text(chat.goal ?? "This loop has no goal.")
          .font(.nod(size: 14, weight: .semibold))
          .foregroundStyle(NodStyle.ink)
          .textSelection(.enabled)
          .lineLimit(6)
          .fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 0)
        if let checked { Text(checked).font(.nod(size: 12)).foregroundStyle(NodStyle.muted) }
      }
      if let clauses = chat.transcript.lastGoalCheck?.clauses, !clauses.isEmpty {
        NodGoalClauses(clauses: clauses).padding(.top, 6)
      }
      NodFlowRow(spacing: 4) {
        NodToolButton(title: chat.goal == nil ? "Set a goal" : "Edit goal", symbol: "pencil") {
          chat.send(.editGoalTapped)
        }
        if chat.goal != nil, chat.state.offers("checkGoal"), !chat.transcript.isRunning {
          NodToolButton(title: "Check again", symbol: "arrow.triangle.2.circlepath") {
            chat.send(.card(.checkGoalTapped))
          }
        }
        if chat.goal != nil, !isMet {
          NodToolButton(title: "Mark done anyway", symbol: "checkmark") {
            chat.send(.markGoalDoneTapped)
          }
        }
        NodToolButton(title: "Restart loop", symbol: "arrow.clockwise", action: onRestart)
        NodToolButton(
          title: "Show in graph", symbol: "point.3.connected.trianglepath.dotted",
          action: onShowInGraph)
        ForEach(context.from + context.to + context.beside) { loop in
          NodToolButton(title: loop.title, symbol: "bubble.left") { onOpenLoop(loop.id) }
        }
      }
      .padding(.leading, -6)
      .padding(.top, 8)
    }
    .frame(maxWidth: NodTokens.Width.block, alignment: .leading)
    .padding(.horizontal, isCompact ? 16 : 24)
    .padding(.top, 16)
    .padding(.bottom, 14)
    .frame(maxWidth: .infinity)
    .background(NodTokens.Palette.surfaceSidebar)
    .overlay(alignment: .bottom) { Rectangle().fill(NodStyle.hairline).frame(height: 1) }
  }

  private var checked: String? {
    guard let check = chat.transcript.lastGoalCheck, let at = chat.transcript.lastGoalCheckAt
    else { return nil }
    return "Checked \(NodMoment.time(at)), after turn \(check.turn)"
  }
}

/// Each part of a goal: met or not, and what the check saw.
struct NodGoalClauses: View {
  let clauses: [NodGoalClause]

  /// Words between backticks as code. Nothing else in the evidence is read as Markdown.
  static func marked(_ text: String) -> AttributedString {
    let parts = text.components(separatedBy: "`")
    guard parts.count > 2, parts.count % 2 == 1 else { return AttributedString(text) }
    return parts.enumerated().reduce(into: AttributedString()) { whole, part in
      var piece = AttributedString(part.element)
      if part.offset % 2 == 1 {
        piece.font = .nod(size: 12.5, design: .monospaced)
        piece.foregroundColor = NodStyle.ink
        piece.backgroundColor = NodTokens.Palette.surfaceMenu
      }
      whole += piece
    }
  }

  var body: some View {
    VStack(spacing: 0) {
      ForEach(Array(clauses.enumerated()), id: \.offset) { _, clause in
        HStack(alignment: .firstTextBaseline, spacing: 12) {
          Image(systemName: clause.met ? "checkmark" : "circle")
            .font(.nod(size: 11, weight: .semibold))
            .foregroundStyle(clause.met ? NodStyle.ink : NodStyle.secondary)
            .frame(width: 16)
          VStack(alignment: .leading, spacing: 2) {
            Text(clause.text).font(.nod(size: 14)).foregroundStyle(NodStyle.ink)
            if let evidence = clause.evidence {
              Text(Self.marked(evidence)).font(.nod(size: 13)).foregroundStyle(
                NodStyle.secondary)
            }
          }
          .fixedSize(horizontal: false, vertical: true)
          Spacer(minLength: 8)
          Text(clause.met ? "Met" : "Not yet")
            .font(.nod(size: 13))
            .foregroundStyle(clause.met ? NodStyle.body : NodStyle.secondary)
        }
        .padding(.vertical, 9)
        .overlay(alignment: .bottom) { Rectangle().fill(NodStyle.hairline).frame(height: 1) }
        .accessibilityElement(children: .combine)
      }
    }
  }
}

struct NodNeedsYou: View {
  var text = "Needs you"

  var body: some View {
    HStack(spacing: 7) {
      Circle().fill(NodStyle.attention).frame(width: 6, height: 6)
      Text(text).font(.nod(size: 12, weight: .semibold))
    }
    .foregroundStyle(NodStyle.attentionInk)
    .fixedSize()
  }
}

enum NodMoment {
  static func time(_ date: Date) -> String {
    date.formatted(date: .omitted, time: .shortened)
  }

  /// `10:44` today, and `Dec 26, 10:44` before that.
  static func short(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
    guard !calendar.isDate(date, inSameDayAs: now) else { return time(date) }
    let sameYear = calendar.isDate(date, equalTo: now, toGranularity: .year)
    let day = date.formatted(
      sameYear
        ? .dateTime.day().month(.abbreviated) : .dateTime.day().month(.abbreviated).year())
    return "\(day), \(time(date))"
  }

  static func day(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
    if calendar.isDate(date, inSameDayAs: now) { return "today" }
    if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
      calendar.isDate(date, inSameDayAs: yesterday)
    {
      return "yesterday"
    }
    let sameYear = calendar.isDate(date, equalTo: now, toGranularity: .year)
    return date.formatted(
      sameYear
        ? .dateTime.day().month(.wide) : .dateTime.day().month(.wide).year())
  }
}
