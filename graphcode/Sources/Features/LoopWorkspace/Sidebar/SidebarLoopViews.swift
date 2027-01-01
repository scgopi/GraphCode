import AppKit
import GraphcodeKit
import SwiftUI

struct SidebarLoopsView: View {
  let loops: SidebarLoops
  let isFolded: Bool
  let onFold: () -> Void
  let onOpen: (UUID) -> Void
  let onShowInGraph: (UUID) -> Void

  @Binding var showsAll: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      SidebarHeading(
        title: loops.title, count: loops.count,
        fold: loops.isConnected ? nil : (isFolded, onFold))
      VStack(alignment: .leading, spacing: 0) {
        // Folded, it still says who waits for the person.
        ForEach(hides ? loops.rows.filter(\.needsYou) : loops.shown(all: showsAll)) { loop in
          SidebarLoopRow(
            loop: loop, onOpen: { onOpen(loop.id) }, onShowInGraph: { onShowInGraph(loop.id) })
        }
        if !hides, loops.rows.count > SidebarLoops.most {
          Button(
            showsAll ? "Show fewer" : "Show \(loops.rows.count - SidebarLoops.shownAtFirst) more"
          ) { showsAll.toggle() }
          .buttonStyle(.plain)
          .font(.system(size: 12.5))
          .foregroundStyle(NodStyle.secondary)
          .frame(height: 28)
          .padding(.leading, SidebarStyle.rowInset + 17)
        }
      }
      .padding(.horizontal, SidebarStyle.inset)
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel(loops.title)
  }

  private var hides: Bool { isFolded && !loops.isConnected }
}

struct SidebarLoopRow: View {
  let loop: SidebarLoop
  var query = SidebarQuery("")
  var isChosen = false
  let onOpen: () -> Void
  let onShowInGraph: () -> Void

  @State private var isHovering = false

  var body: some View {
    Button(action: onOpen) {
      // What is different goes before the name is cut.
      ViewThatFits(in: .horizontal) {
        row(loop.words.full, cuts: false)
        row(loop.words.short, cuts: false)
        row(loop.words.short, cuts: true)
      }
      .frame(maxWidth: .infinity, minHeight: 28, maxHeight: 28)
      .background(RoundedRectangle(cornerRadius: 7).fill(ground))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { isHovering = $0 }
    .help(loop.title)
    .contextMenu {
      Button("Show in Graph", action: onShowInGraph)
      Button("Copy Name") { SidebarClipboard.copy(loop.title) }
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(loop.spoken)
    .accessibilityAddTraits(.isButton)
    .accessibilityAction(.default, onOpen)
    .accessibilityAction(named: "Show in graph", onShowInGraph)
  }

  private func row(_ word: String?, cuts: Bool) -> some View {
    HStack(spacing: 10) {
      SidebarDot(tone: loop.tone)
      Text(query.marked(loop.title, isChosen: isChosen))
        .font(.system(size: 13))
        .foregroundStyle(NodStyle.body)
        .truncationMode(.tail)
        .fixedSize(horizontal: !cuts, vertical: false)
      Spacer(minLength: 0)
      if let word {
        Text(verbatim: word)
          .font(.system(size: 12, weight: loop.needsYou ? .semibold : .regular))
          .foregroundStyle(loop.needsYou ? NodStyle.attentionInk : NodStyle.secondary)
          .fixedSize()
      }
    }
    .lineLimit(1)
    .padding(.horizontal, SidebarStyle.rowInset)
  }

  private var ground: Color {
    if isChosen { return NodTokens.Palette.surfaceControl }
    if loop.needsYou { return NodTokens.Sidebar.attentionRow }
    return isHovering ? NodTokens.Palette.surfaceRaised : .clear
  }
}

enum SidebarClipboard {
  static func copy(_ text: String, to board: NSPasteboard = .general) {
    board.clearContents()
    board.setString(text, forType: .string)
  }
}

struct SidebarPassesView: View {
  let passes: SidebarPasses

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      SidebarHeading(title: "Passes", count: "\(passes.count)")
      HStack(alignment: .bottom, spacing: 12) {
        HStack(alignment: .bottom, spacing: 3) {
          ForEach(Array(passes.bars.enumerated()), id: \.offset) { index, height in
            RoundedRectangle(cornerRadius: 2)
              .fill(index == passes.bars.count - 1 ? NodStyle.ink : NodTokens.Sidebar.bar)
              .frame(width: 13, height: 14 + 16 * height)
          }
        }
        .frame(height: 30, alignment: .bottom)
        .accessibilityElement()
        .accessibilityLabel(passes.spoken)
        (Text(verbatim: passes.last).foregroundStyle(NodStyle.body)
          + Text(verbatim: " \(passes.change)").foregroundStyle(NodStyle.secondary))
          .font(.system(size: 13))
          .lineLimit(1)
      }
      .padding(EdgeInsets(top: 0, leading: 21, bottom: 4, trailing: 21))
    }
  }
}

/// What the loop does, or what it asks. What it did before is one click away.
struct SidebarDoingNow: View {
  let summary: LoopSummaryPresentation
  let now: Date
  let isFolded: Bool
  @Binding var showsEarlier: Bool
  let onFold: () -> Void
  let onAnswer: () -> Void

  private var asks: Bool { summary.mode == .asking }

  private var title: String {
    switch summary.mode {
    case .resolved: "What it did"
    case .asking: "It asks you"
    case .starting: "Doing now"
    case .working: summary.isLive ? "Doing now" : "Did last"
    }
  }

  private var hasEarlier: Bool { !summary.receding.isEmpty || !summary.passes.isEmpty }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      SidebarHeading(title: title, count: summary.elapsed, fold: (isFolded, onFold))
      VStack(alignment: .leading, spacing: 0) {
        Text(verbatim: summary.text)
          .font(SidebarStyle.text.font)
          .lineSpacing(SidebarStyle.text.lineSpacing)
          .foregroundStyle(asks ? NodStyle.attentionInk : NodStyle.body)
          .lineLimit(isFolded ? 1 : nil)
          .fixedSize(horizontal: false, vertical: true)
          .textSelection(.enabled)
        if asks {
          Button("Answer it", action: onAnswer)
            .buttonStyle(SidebarButtonStyle(look: .quiet))
            .padding(.top, 6)
        }
        if !isFolded, hasEarlier {
          Button(showsEarlier ? "Hide earlier" : "Show earlier") { showsEarlier.toggle() }
            .buttonStyle(.plain)
            .font(.system(size: 12.5))
            .foregroundStyle(NodStyle.secondary)
            .frame(height: 26)
          if showsEarlier { earlier }
        }
      }
      .padding(EdgeInsets(top: 0, leading: 21, bottom: 4, trailing: 21))
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel(title)
  }

  /// Newest first, as the mail under it.
  private var earlier: some View {
    VStack(alignment: .leading, spacing: 8) {
      ForEach(summary.receding.reversed()) { beat in
        line(beat.text, LoopCardPresentation.duration(now.timeIntervalSince(beat.at)) + " ago")
      }
      ForEach(summary.passes.reversed()) { pass in line(pass.text, "Pass \(pass.pass)") }
      if summary.earlierPasses > 0 {
        Text(
          summary.earlierPasses == 1 ? "1 earlier pass" : "\(summary.earlierPasses) earlier passes"
        )
        .font(.system(size: 12))
        .foregroundStyle(NodStyle.secondary)
      }
    }
  }

  private func line(_ text: String, _ when: String) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      Text(verbatim: when).font(.system(size: 12)).foregroundStyle(NodStyle.secondary)
      Text(verbatim: text)
        .font(SidebarStyle.twoLines.font)
        .lineSpacing(SidebarStyle.twoLines.lineSpacing)
        .foregroundStyle(NodTokens.Sidebar.textRead)
        .fixedSize(horizontal: false, vertical: true)
    }
  }
}
