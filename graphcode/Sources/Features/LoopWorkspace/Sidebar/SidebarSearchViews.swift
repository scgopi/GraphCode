import GraphcodeKit
import SwiftUI

struct SidebarSearchField: View {
  let search: SidebarSearchState
  let isNarrow: Bool
  let send: (SidebarSearchAction) -> Void

  @State private var isTyping = false

  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: "magnifyingglass")
        .font(.system(size: 12))
        .foregroundStyle(NodStyle.secondary)
        .accessibilityHidden(true)
      SidebarField(
        text: Binding(get: { search.text }, set: { send(.changed($0)) }),
        placeholder: isNarrow ? "Search" : "Search loops and mail",
        label: "Search loops and mail", focusRequest: search.wantsKeyboard ? 1 : 0,
        onEditing: { editing in
          isTyping = editing
          if editing { send(.taken) }
        }, onKey: key
      )
      .frame(height: 18)
      if !search.text.isEmpty {
        Button {
          send(.cleared)
        } label: {
          Image(systemName: "xmark")
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(NodStyle.secondary)
            .frame(width: 24, height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Clear the search")
        .accessibilityLabel("Clear the search")
      } else if !isTyping {
        Text("⌥⌘F")
          .font(.system(size: 12))
          .foregroundStyle(NodStyle.secondary)
          .padding(.trailing, 5)
          .accessibilityHidden(true)
      }
    }
    .padding(EdgeInsets(top: 0, leading: 9, bottom: 0, trailing: 4))
    .frame(height: 30)
    .background(RoundedRectangle(cornerRadius: 8).fill(NodTokens.Sidebar.field))
    .overlay(
      RoundedRectangle(cornerRadius: 8)
        .strokeBorder(isTyping ? NodStyle.boxTyping : NodTokens.Sidebar.fieldLine, lineWidth: 1)
    )
    .padding(EdgeInsets(top: 10, leading: 12, bottom: 8, trailing: 12))
  }

  private func key(_ key: SidebarField.Key) -> Bool {
    switch key {
    case .enter: send(.chosenOpened)
    case .escape: send(.left)
    case .up: send(.moved(-1))
    case .down: send(.moved(1))
    case .tab, .backtab, .commandEnter: return false
    }
    return true
  }
}

/// In place of the lists while something is typed.
struct SidebarFoundView: View {
  let found: SidebarFound
  let query: SidebarQuery
  let context: SidebarMailContext
  let state: SidebarState
  let projectName: String
  let hasMail: Bool
  let send: (SidebarAction) -> Void

  var body: some View {
    Group {
      if found.isNothing { nothing } else { results }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .task(id: query) {
      try? await Task.sleep(for: .milliseconds(700))
      guard !Task.isCancelled else { return }
      AccessibilityNotification.Announcement(found.spoken).post()
    }
    .onChange(of: state.search.choice) { old, choice in
      guard old != nil, let choice, let words = found.spoken(choice) else { return }
      AccessibilityNotification.Announcement(words).post()
    }
  }

  private var nothing: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(verbatim: "Nothing found for \"\(query.text)\"")
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(NodStyle.ink)
      Text(verbatim: found.searched(in: projectName))
        .font(.system(size: 13))
        .foregroundStyle(NodStyle.secondary)
      Button("Search all projects") { send(.search(.everywhereAsked)) }
        .buttonStyle(SidebarButtonStyle(look: .quiet))
        .padding(.top, 8)
        .padding(.leading, -1)
    }
    .lineLimit(3)
    .padding(EdgeInsets(top: 26, leading: 21, bottom: 26, trailing: 21))
  }

  private var results: some View {
    VStack(alignment: .leading, spacing: 0) {
      ScrollViewReader { scroll in
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 0) {
            if !found.loops.isEmpty { loops }
            if !found.loops.isEmpty, found.allMessages > 0 { SidebarDivider() }
            if hasMail, found.allMessages > 0 { mail }
          }
          .padding(.bottom, 8)
        }
        .onChange(of: state.search.choice) { _, choice in
          if let choice { scroll.scrollTo(choice) }
        }
      }
      Rectangle().fill(NodTokens.Sidebar.divider).frame(height: 1)
      Text("↑ ↓ to move, Return to open, Esc to clear")
        .font(.system(size: 12))
        .foregroundStyle(NodStyle.secondary)
        .lineLimit(1)
        .padding(.horizontal, 21)
        .padding(.vertical, 11)
        .accessibilityHidden(true)
    }
  }

  @ViewBuilder
  private var loops: some View {
    SidebarHeading(title: "Loops", count: "\(found.loops.count)")
    ForEach(found.loops) { loop in
      SidebarLoopRow(
        loop: loop, query: query, isChosen: state.search.choice == .loop(loop.id),
        onOpen: { context.onOpenLoop(loop.id) },
        onShowInGraph: { send(.loopShownInGraph(loop.id)) }
      )
      .padding(.horizontal, SidebarStyle.inset)
      .id(SidebarHit.loop(loop.id))
    }
  }

  @ViewBuilder
  private var mail: some View {
    SidebarHeading(title: "Mail", count: "\(found.messages.count)", bottom: 2)
    SidebarMailFilterBar(filter: state.filter) { send(.filterChosen($0)) }
    if found.messages.isEmpty {
      Text(
        "Nothing under \(state.filter.title). All mail has \(found.allMessages)."
      )
      .font(.system(size: 13))
      .foregroundStyle(NodStyle.secondary)
      .padding(EdgeInsets(top: 10, leading: 21, bottom: 0, trailing: 21))
    }
    ForEach(found.messages) { message in
      SidebarMessageRow(
        message: message, context: context, isNew: context.isNew(message),
        isOpen: message.id == state.openMessage, query: query,
        isChosen: state.search.choice == .message(message.id)
      )
      .padding(.horizontal, SidebarStyle.inset)
      .id(SidebarHit.message(message.id))
    }
  }
}
