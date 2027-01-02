import GraphcodeKit
import SwiftUI

/// What the mail of the sidebar needs to know, and what it can ask for.
struct SidebarMailContext {
  let loop: UUID
  let graph: LoopGraph
  let now: Date
  let isNew: (SidebarMessage) -> Bool
  let onTap: (Int) -> Void
  let onOpenLoop: (UUID) -> Void
}

struct SidebarMailView: View {
  let messages: [SidebarMessage]
  let context: SidebarMailContext
  let state: SidebarState
  let now: Date
  let isNarrow: Bool
  let send: (SidebarAction) -> Void

  @AppStorage(LoopWorkspaceRail.mailroomReceiptsShownDefaultsKey)
  private var showsReceipts = false

  private var newCount: Int { messages.count(where: context.isNew) }

  private var shown: [SidebarMessage] {
    messages.filter {
      $0.passes(state.filter, loop: context.loop) && (showsReceipts || !$0.isReceipt)
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      heading
      SidebarMailFilterBar(filter: state.filter) { send(.filterChosen($0)) }
      let shown = shown
      if shown.isEmpty {
        Text(emptyWords)
          .font(.system(size: 13))
          .foregroundStyle(NodStyle.secondary)
          .padding(EdgeInsets(top: 10, leading: 21, bottom: 0, trailing: 21))
        Spacer(minLength: 0)
      } else {
        SidebarMailList(
          rows: SidebarMailRow.rows(shown, now: now), context: context,
          openMessage: state.openMessage, jumps: state.jumps)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Mail")
  }

  private var emptyWords: String {
    switch state.filter {
    case .all: "No messages yet."
    case .thisLoop: "No mail to this loop or from it."
    case .notes: "No notes for all loops yet."
    }
  }

  private var heading: some View {
    SidebarHeading(title: "Mail", count: newCount > 0 ? "\(newCount) new" : nil, bottom: 2) {
      if newCount > 0, !isNarrow {
        Button("Mark all read") { send(.allMarkedRead) }.buttonStyle(SidebarButtonStyle())
      }
      Menu {
        if newCount > 0, isNarrow { Button("Mark All Read") { send(.allMarkedRead) } }
        Toggle("Delivery Receipts", isOn: $showsReceipts)
      } label: {
        SidebarGlyph(symbol: "ellipsis")
      }
      .menuStyle(.button)
      .buttonStyle(.plain)
      .menuIndicator(.hidden)
      .fixedSize()
      .help("More: delivery receipts")
      .accessibilityLabel("More for mail")
    }
  }
}

struct SidebarMailFilterBar: View {
  let filter: SidebarMailFilter
  let onChoose: (SidebarMailFilter) -> Void

  var body: some View {
    HStack(spacing: 2) {
      ForEach(SidebarMailFilter.allCases, id: \.self) { choice in
        let isOn = choice == filter
        Button {
          onChoose(choice)
        } label: {
          Text(choice.title)
            .font(.system(size: 12.5, weight: isOn ? .semibold : .regular))
            .foregroundStyle(isOn ? NodStyle.ink : NodStyle.secondary)
            .padding(.horizontal, 9)
            .frame(height: 24)
            .background(
              RoundedRectangle(cornerRadius: 7)
                .fill(isOn ? NodTokens.Palette.surfaceControl : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
      }
    }
    .lineLimit(1)
    .padding(EdgeInsets(top: 2, leading: 17, bottom: 4, trailing: 12))
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Which mail")
  }
}

/// Newest on top. Mail that arrives shows at once while the list is at its top with nothing open;
/// otherwise what the person reads stays where it is.
struct SidebarMailList: View {
  let rows: [SidebarMailRow]
  let context: SidebarMailContext
  let openMessage: Int?
  let jumps: Int

  @State private var isAtTop = true
  @State private var reading = SidebarReading()

  var body: some View {
    ScrollViewReader { scroll in
      list.onAppear { reading.bringBack = { scroll.scrollTo($0, anchor: .top) } }
        .onChange(of: newest) { _, _ in
          if isAtTop, openMessage == nil, let first = rows.first {
            scroll.scrollTo(first.id, anchor: .top)
          }
        }
        .onChange(of: jumps, initial: true) { _, jumps in
          guard jumps > 0, let openMessage else { return }
          reading.startAnew()
          scroll.scrollTo(SidebarMailRow.id(of: openMessage), anchor: .top)
        }
    }
  }

  private var list: some View {
    let newest = newest
    reading.followsNew = isAtTop && openMessage == nil
    reading.openMessage = openMessage.map(SidebarMailRow.id(of:))
    return ScrollView {
      LazyVStack(alignment: .leading, spacing: 0) {
        ForEach(rows) { row in
          switch row {
          case .day(let name, _):
            Text(verbatim: name)
              .font(.system(size: 12))
              .foregroundStyle(NodStyle.secondary)
              .padding(EdgeInsets(top: 6, leading: 26, bottom: 4, trailing: 9))
              .accessibilityAddTraits(.isHeader)
          case .message(let message):
            SidebarMessageRow(
              message: message, context: context, isNew: context.isNew(message),
              isOpen: message.id == openMessage
            )
            .onGeometryChange(for: SidebarReading.Place.self) {
              SidebarReading.Place(top: $0.frame(in: .scrollView).minY, newest: newest)
            } action: {
              reading.row(row.id, isAt: $0)
            }
            .onDisappear { reading.rowLeft(row.id) }
          }
        }
      }
      .padding(.horizontal, SidebarStyle.inset)
      .padding(.bottom, 8)
      .background(SidebarReadingAnchor(reading: reading))
    }
    .onScrollPhaseChange { _, phase in reading.isScrolling = phase != .idle }
    .onScrollGeometryChange(for: Bool.self) {
      $0.contentOffset.y + $0.contentInsets.top <= 4
    } action: { _, atTop in
      isAtTop = atTop
    }
  }

  private var newest: Int? {
    for case .message(let message) in rows { return message.id }
    return nil
  }
}

struct SidebarMessageRow: View {
  let message: SidebarMessage
  let context: SidebarMailContext
  let isNew: Bool
  let isOpen: Bool
  var query = SidebarQuery("")
  var isChosen = false

  @State private var isHovering = false
  @State private var wasCopied = false

  private var counterpart: LoopNode? { message.counterpart(of: context.loop, in: context.graph) }

  var body: some View {
    VStack(alignment: .leading, spacing: 1) {
      head
      words
      if isOpen { actions.padding(.top, 8) }
    }
    .padding(EdgeInsets(top: 8, leading: 26, bottom: 9, trailing: 9))
    .frame(maxWidth: .infinity, alignment: .leading)
    .overlay(alignment: .topLeading) {
      if isNew {
        Circle().fill(NodStyle.ink).frame(width: 7, height: 7).offset(x: 9, y: 14)
      }
    }
    .background(RoundedRectangle(cornerRadius: 8).fill(ground))
    .contentShape(Rectangle())
    .onTapGesture { context.onTap(message.id) }
    .onHover { isHovering = $0 }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(spoken)
    .accessibilityAddTraits(.isButton)
    .accessibilityHint(isOpen ? "Folds the message" : "Opens the message")
    .accessibilityAction { context.onTap(message.id) }
    .accessibilityAction(named: "Copy") { copy() }
    .modifier(SidebarOpenLoopAction(loop: counterpart, onOpen: context.onOpenLoop))
  }

  private var head: some View {
    HStack(alignment: .firstTextBaseline, spacing: 10) {
      query.marked(title, isChosen: isChosen)
        .font(.system(size: 13))
        .truncationMode(.tail)
        .frame(maxWidth: .infinity, alignment: .leading)
      Text(verbatim: when)
        .font(.system(size: 12))
        .monospacedDigit()
        .foregroundStyle(NodStyle.secondary)
        .fixedSize()
    }
    .lineLimit(1)
    .frame(height: 20)
  }

  /// What was found has no days between it, so an earlier message says its own.
  private var when: String {
    query.isEmpty
      ? SidebarMailRow.time(of: message.at)
      : SidebarMailRow.when(message.at, now: context.now)
  }

  private var title: AttributedString {
    SidebarMessageWords.title(message, seenFrom: query.isEmpty ? context.loop : nil)
  }

  /// A few letters found deep in a long message are shown, not only said to be there.
  private var shownText: AttributedString {
    AttributedString(SidebarMessageWords.flat(query.excerpt(of: message.text)))
  }

  @ViewBuilder
  private var words: some View {
    if isOpen {
      SidebarMessageText(text: message.text, query: query, isChosen: isChosen) {
        context.onTap(message.id)
      }
      // The row gets some of the clicks on the text too, and would fold what was just opened.
      .onTapGesture {}
    } else {
      query.marked(shownText, isChosen: isChosen)
        .sidebarLines(SidebarStyle.twoLines)
        .foregroundStyle(isNew ? NodStyle.body : NodTokens.Sidebar.textRead)
        .lineLimit(message.isReceipt ? 1 : 2)
        .truncationMode(.tail)
    }
  }

  private var actions: some View {
    HStack(spacing: 4) {
      if let counterpart {
        Button("Open \(counterpart.title)") { context.onOpenLoop(counterpart.id) }
          .buttonStyle(SidebarButtonStyle(look: .quiet))
          .help("Open \(counterpart.title)")
      }
      Button(action: copy) {
        Label(
          wasCopied ? "Copied" : "Copy", systemImage: wasCopied ? "checkmark" : "square.on.square")
      }
      .buttonStyle(SidebarButtonStyle())
      .fixedSize()
    }
  }

  private func copy() {
    SidebarClipboard.copy(message.text)
    wasCopied = true
    Task {
      try? await Task.sleep(for: .seconds(2))
      wasCopied = false
    }
  }

  private var spoken: String {
    let start = isNew ? "New. " : ""
    let who = String(SidebarMessageWords.title(message, seenFrom: context.loop).characters)
    return "\(start)\(who), \(when). \(message.text)"
  }

  private var ground: Color {
    if isChosen { return NodTokens.Palette.surfaceControl }
    return isOpen || isHovering ? NodTokens.Palette.surfaceRaised : .clear
  }
}

private struct SidebarOpenLoopAction: ViewModifier {
  let loop: LoopNode?
  let onOpen: (UUID) -> Void

  func body(content: Content) -> some View {
    if let loop {
      content.accessibilityAction(named: "Open \(loop.title)") { onOpen(loop.id) }
    } else {
      content
    }
  }
}

enum SidebarMessageWords {
  /// "Release to this loop". Built from plain strings: a name is never read as Markdown.
  static func title(_ message: SidebarMessage, seenFrom loop: UUID?) -> AttributedString {
    var title = AttributedString(message.sender)
    title.font = .system(size: 13, weight: message.isReceipt ? .regular : .semibold)
    title.foregroundColor = message.isReceipt ? NodStyle.secondary : NodStyle.ink
    guard let receiver = message.receiverName(seenFrom: loop) else { return title }
    var to = AttributedString(" to ")
    to.foregroundColor = NodStyle.secondary
    var name = AttributedString(receiver)
    name.foregroundColor = receiver == "this loop" ? NodStyle.body : NodStyle.secondary
    return title + to + name
  }

  /// Two lines are for words, not for the empty line under a greeting.
  static func flat(_ text: String) -> String {
    text.prefix(600).split(whereSeparator: \.isWhitespace).joined(separator: " ")
  }
}
