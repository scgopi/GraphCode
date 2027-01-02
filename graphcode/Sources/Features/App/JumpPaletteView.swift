import ComposableArchitecture
import GraphcodeKit
import SwiftUI

/// ⌘K: loops, chats and mail of every open project, over whatever the window shows.
///
/// See `JumpPalette` for the ranking, which is where the actual judgement is.
struct JumpPaletteView: View {
  @Bindable var store: StoreOf<AppFeature>
  var now = Date()

  var body: some View {
    let rows = store.jumpRows
    VStack(spacing: 0) {
      field(rows)
      line
      if rows.isEmpty { nothing } else { list(rows) }
      line
      foot
    }
    .frame(width: 640)
    .background(NodTokens.Sidebar.over)
    .presentationBackground(NodTokens.Sidebar.over)
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Quick search")
    .onChange(of: store.jumpSelection) { _, index in
      guard rows.indices.contains(index) else { return }
      AccessibilityNotification.Announcement(spoken(rows[index])).post()
    }
  }

  private var line: some View {
    Rectangle().fill(NodTokens.Sidebar.overLine).frame(height: 1)
  }

  private func field(_ rows: [JumpPalette.Row]) -> some View {
    HStack(spacing: 11) {
      Image(systemName: "magnifyingglass")
        .font(.system(size: 14))
        .accessibilityHidden(true)
      SidebarField(
        text: $store.jumpQuery.sending(\.jumpQueryChanged),
        placeholder: "Search loops, chats and mail", label: "Search loops, chats and mail",
        size: 16,
        focusRequest: 1
      ) { key in
        switch key {
        case .enter: open(rows)
        case .escape: store.send(.jumpPaletteDismissed)
        case .up: store.send(.jumpSelectionMoved(-1))
        case .down: store.send(.jumpSelectionMoved(1))
        case .tab, .backtab, .commandEnter: return false
        }
        return true
      }
      .frame(height: 22)
      Text("Esc").font(.system(size: 12)).accessibilityHidden(true)
    }
    .foregroundStyle(NodTokens.Sidebar.overSecondary)
    .padding(.horizontal, 16)
    .frame(height: 48)
  }

  private var nothing: some View {
    Text(verbatim: "Nothing found for \"\(SidebarQuery(store.jumpQuery).text)\"")
      .font(.system(size: 13))
      .foregroundStyle(NodTokens.Sidebar.overText)
      .lineLimit(2)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(20)
  }

  private func list(_ rows: [JumpPalette.Row]) -> some View {
    ScrollViewReader { scroll in
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 0) {
          ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
            if index == 0 || rows[index - 1].group != row.group { heading(row.group.rawValue) }
            self.row(row, isChosen: index == store.jumpSelection)
              .contentShape(Rectangle())
              .onTapGesture { open(row) }
              .accessibilityElement(children: .ignore)
              .accessibilityLabel(spoken(row))
              .accessibilityAddTraits(
                index == store.jumpSelection ? [.isButton, .isSelected] : .isButton
              )
              .accessibilityAction { open(row) }
          }
        }
        .padding(EdgeInsets(top: 2, leading: 8, bottom: 8, trailing: 8))
      }
      .frame(height: min(height(rows), 420))
      .onChange(of: store.jumpSelection) { _, index in
        if rows.indices.contains(index) { scroll.scrollTo(rows[index].id) }
      }
    }
  }

  /// A sheet takes the height it is given first, so it has to be right before anything is drawn.
  private func height(_ rows: [JumpPalette.Row]) -> CGFloat {
    rows.reduce(10) { $0 + height($1) } + 28 * CGFloat(Set(rows.map(\.group)).count)
  }

  private func height(_ row: JumpPalette.Row) -> CGFloat {
    switch row {
    case .loop(let result): result.line == nil ? 34 : 50
    case .chat(let chat): chat.line == nil ? 34 : 50
    case .mail: 34
    case .allLoops, .allChats, .allMail: 30
    }
  }

  private func heading(_ title: String) -> some View {
    Text(title)
      .font(.system(size: 12))
      .foregroundStyle(NodTokens.Sidebar.overSecondary)
      .frame(height: 15)
      .padding(EdgeInsets(top: 9, leading: 12, bottom: 4, trailing: 12))
      .accessibilityAddTraits(.isHeader)
  }

  @ViewBuilder
  private func row(_ row: JumpPalette.Row, isChosen: Bool) -> some View {
    switch row {
    case .loop(let result):
      loop(result, isChosen: isChosen)
    case .allLoops(let count):
      showAll("Show all \(count) loops", isChosen: isChosen)
    case .chat(let chat):
      self.chat(chat, isChosen: isChosen)
    case .allChats(let count):
      showAll("Show all \(count) chats", isChosen: isChosen)
    case .mail(let mail):
      self.mail(mail, isChosen: isChosen)
    case .allMail(let count):
      showAll("Show all \(count) messages", isChosen: isChosen)
    }
  }

  private func showAll(_ words: String, isChosen: Bool) -> some View {
    Text(words)
      .font(.system(size: 12.5))
      .foregroundStyle(NodTokens.Sidebar.overText)
      .padding(.leading, 37)
      .frame(maxWidth: .infinity, minHeight: 30, maxHeight: 30, alignment: .leading)
      .background(chosen(isChosen))
  }

  private func loop(_ result: JumpPalette.Result, isChosen: Bool) -> some View {
    found(
      result.title, result.titleMarks, result.line, end: result.projectName, isChosen: isChosen
    ) {
      LoopTypeSquare(type: result.loopType)
    }
  }

  private func chat(_ chat: JumpPalette.Chat, isChosen: Bool) -> some View {
    found(
      chat.title, chat.titleMarks, chat.line,
      end: SidebarMailRow.when(chat.lastUsed, now: now, calendar: .current), isChosen: isChosen
    ) {
      Image(systemName: "bubble.left.and.bubble.right").font(.system(size: 11)).foregroundStyle(
        NodStyle.secondary)
    }
  }

  private func found(
    _ title: String, _ titleMarks: [Range<String.Index>], _ line: LoopSearch.Line?, end: String,
    isChosen: Bool, @ViewBuilder sign: () -> some View
  ) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      HStack(spacing: 10) {
        sign().frame(width: 15)
        SidebarQuery.marked(title, at: titleMarks, isChosen: isChosen)
          .foregroundStyle(NodStyle.body)
        Spacer(minLength: 0)
        Text(verbatim: end)
          .font(.system(size: 12))
          .foregroundStyle(NodTokens.Sidebar.overSecondary)
          .layoutPriority(1)
      }
      .font(.system(size: 13))
      if let line {
        HStack(spacing: 0) {
          Text(verbatim: "\(line.place.title): ").layoutPriority(1)
          SidebarQuery.marked(line.text, at: line.marks, isChosen: isChosen)
            .truncationMode(.tail)
        }
        .font(.system(size: 12))
        .foregroundStyle(NodTokens.Sidebar.overSecondary)
        .padding(.leading, 25)
      }
    }
    .lineLimit(1)
    .padding(.horizontal, 12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .frame(height: line == nil ? 34 : 50)
    .background(chosen(isChosen))
  }

  private func mail(_ mail: JumpPalette.Mail, isChosen: Bool) -> some View {
    let query = SidebarQuery(store.jumpQuery)
    let title = SidebarMessageWords.title(mail.message, seenFrom: nil)
    let text = SidebarMessageWords.flat(query.excerpt(of: mail.message.text, before: 20, seen: 30))
    return HStack(spacing: 10) {
      Image(systemName: "envelope")
        .font(.system(size: 11))
        .foregroundStyle(NodStyle.secondary)
        .frame(width: 15)
      query.marked(title + AttributedString(": \(text)"), isChosen: isChosen)
        .foregroundStyle(NodTokens.Sidebar.overText)
        .truncationMode(.tail)
      Spacer(minLength: 0)
      Text(verbatim: mail.when(now: now))
        .font(.system(size: 12))
        .monospacedDigit()
        .foregroundStyle(NodTokens.Sidebar.overSecondary)
        .layoutPriority(1)
    }
    .font(.system(size: 13))
    .lineLimit(1)
    .padding(.horizontal, 12)
    .frame(height: 34)
    .background(chosen(isChosen))
  }

  private func chosen(_ isChosen: Bool) -> some View {
    RoundedRectangle(cornerRadius: 8).fill(isChosen ? NodTokens.Sidebar.mark : .clear)
  }

  private var foot: some View {
    HStack(spacing: 18) {
      Text("↑ ↓ to move")
      Text("Return to open")
      Spacer(minLength: 0)
      Text("⌘K opens this anywhere")
    }
    .font(.system(size: 12))
    .foregroundStyle(NodTokens.Sidebar.overSecondary)
    .padding(.horizontal, 20)
    .padding(.vertical, 10)
    .accessibilityHidden(true)
  }

  private func spoken(_ row: JumpPalette.Row) -> String {
    switch row {
    case .loop(let result):
      [
        result.title, result.loopType.displayName,
        result.state.displayWord(for: result.loopType), result.projectName,
      ].joined(separator: ", ")
        + (result.line.map { ". \($0.place.title): \($0.text)" } ?? "")
    case .allLoops(let count): "Show all \(count) loops"
    case .chat(let chat):
      "\(chat.title), chat" + (chat.line.map { ". \($0.place.title): \($0.text)" } ?? "")
    case .allChats(let count): "Show all \(count) chats"
    case .mail(let mail):
      String(SidebarMessageWords.title(mail.message, seenFrom: nil).characters)
        + ", \(mail.when(now: now)). \(mail.message.text)"
    case .allMail(let count): "Show all \(count) messages"
    }
  }

  private func open(_ rows: [JumpPalette.Row]) {
    guard rows.indices.contains(store.jumpSelection) else { return }
    open(rows[store.jumpSelection])
  }

  private func open(_ row: JumpPalette.Row) {
    switch row {
    case .loop(let result): store.send(.jumpItemSelected(result))
    case .mail(let mail): store.send(.jumpMailSelected(mail))
    case .allLoops: store.send(.jumpAllLoopsShown)
    case .chat(let chat): store.send(.jumpChatSelected(chat.id))
    case .allChats: store.send(.jumpAllChatsShown)
    case .allMail: store.send(.jumpAllMailShown)
    }
  }
}
