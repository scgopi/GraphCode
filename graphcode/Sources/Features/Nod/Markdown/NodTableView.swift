import SwiftUI

/// What a person changed about one table. Kept outside the row, which comes and goes as the
/// chat scrolls.
struct NodTableState: Equatable {
  var showsAll = false
  var opened: Set<Int> = []
  var sortColumn: Int?
  var isAscending = true
}

struct NodTableView: View {
  let table: NodTable
  @Binding var state: NodTableState
  var fixed: [CGFloat]?

  @State private var isHovering = false
  @State private var hiddenColumns = 0

  @Environment(\.nodContentActions) private var actions

  private var sorted: NodTable {
    guard let column = state.sortColumn else { return table }
    return table.sorted(by: column, ascending: state.isAscending)
  }

  private var isFolded: Bool { !state.showsAll && table.rows.count > NodTable.foldAbove }

  private var shown: NodTable {
    var shown = sorted
    if isFolded { shown.rows = Array(shown.rows.prefix(NodTable.foldedRows)) }
    return shown
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      NodTableGridView(
        table: shown, fixed: state.sortColumn == nil ? fixed : nil, opened: state.opened,
        onOpenRow: { state.opened.insert($0) }, onHiddenColumns: { hiddenColumns = $0 },
        links: actions.links
      )
      .overlay(alignment: .topTrailing) {
        tools
          .offset(y: -18)
          .opacity(isHovering && !table.isOpen ? 1 : 0)
      }
      if table.rows.count > NodTable.foldAbove, !table.isOpen {
        Button(state.showsAll ? "Show fewer rows" : "Show all \(table.rows.count) rows") {
          state.showsAll.toggle()
        }
        .buttonStyle(NodLinkButtonStyle())
        .padding(.top, 6)
      }
      if hiddenColumns > 0 {
        HStack(spacing: 12) {
          Text("\(hiddenColumns) more column\(hiddenColumns == 1 ? "" : "s") to the right")
            .font(NodTokens.Typography.hint.scaledFont)
            .foregroundStyle(NodStyle.muted)
          Spacer()
          NodToolButton(title: "Open wide", symbol: "arrow.left.and.right") {
            actions.openWide(sorted)
          }
        }
        .padding(.top, 6)
      }
    }
    .onHover { isHovering = $0 }
    .contextMenu { copyMenu }
  }

  private var tools: some View {
    HStack(spacing: 4) {
      Menu {
        ForEach(Array(table.columns.enumerated()), id: \.offset) { index, column in
          Button(
            column.title.nodPlainText.isEmpty ? "Column \(index + 1)" : column.title.nodPlainText
          ) {
            if state.sortColumn == index {
              state.isAscending.toggle()
            } else {
              state.sortColumn = index
              state.isAscending = true
            }
          }
        }
        if state.sortColumn != nil {
          Divider()
          Button("As written") { state.sortColumn = nil }
        }
      } label: {
        NodToolLabel(title: "Sort", symbol: "arrow.up.arrow.down")
      }
      .nodPlainMenu()
      Menu {
        copyMenu
      } label: {
        NodToolLabel(title: "Copy", symbol: "doc.on.doc")
      }
      .nodPlainMenu()
      NodToolButton(title: "Open wide", symbol: "arrow.left.and.right") { actions.openWide(sorted) }
    }
  }

  @ViewBuilder
  private var copyMenu: some View {
    Button("Copy as Markdown") { copy(sorted.markdown()) }
    Button("Copy as CSV") { copy(sorted.csv()) }
    Button("Copy as tab-separated") { copy(sorted.tabSeparated()) }
    Divider()
    Button("Ask about this table") { actions.addToMessage(sorted.markdown() + "\n\n") }
  }

  private func copy(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
  }
}

struct NodToolLabel: View {
  let title: String
  let symbol: String

  var body: some View {
    HStack(spacing: 6) {
      Image(systemName: symbol).font(.nod(size: 11))
      Text(title)
    }
    .font(NodTokens.Typography.hint.scaledFont)
    .foregroundStyle(NodStyle.secondary)
    .padding(.horizontal, 6)
    .frame(minHeight: 24)
    .contentShape(Rectangle())
  }
}

extension View {
  func nodPlainMenu() -> some View {
    menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
  }
}

/// One table over the whole pane, with its own search. Escape goes back to the chat.
struct NodWideTableView: View {
  let table: NodTable
  let title: String
  let onClose: () -> Void

  @State private var query = ""
  @State private var sortColumn: Int?
  @State private var isAscending = true

  private var shown: NodTable {
    let found = table.matching(query)
    return sortColumn.map { found.sorted(by: $0, ascending: isAscending) } ?? found
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 16) {
        Button(action: onClose) {
          HStack(spacing: 8) {
            Image(systemName: "chevron.left").font(.nod(size: 11, weight: .medium))
            Text("Back to chat")
          }
          .font(.nod(size: 13))
          .foregroundStyle(NodStyle.body)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        Text(title)
          .font(.nod(size: 13, weight: .semibold))
          .foregroundStyle(NodStyle.ink)
          .lineLimit(1)
        Spacer(minLength: 8)
        HStack(spacing: 8) {
          Image(systemName: "magnifyingglass").font(.nod(size: 11))
          TextField("Find in table", text: $query).textFieldStyle(.plain)
        }
        .font(.nod(size: 13))
        .foregroundStyle(NodStyle.secondary)
        .padding(.horizontal, 10)
        .frame(width: 194, height: 28)
        .background(
          RoundedRectangle(cornerRadius: NodTokens.Radius.button)
            .fill(NodTokens.Palette.surfaceRaised))
        NodCopyButton { shown.markdown() }
        Text("Esc closes").font(NodTokens.Typography.hint.scaledFont).foregroundStyle(
          NodStyle.muted)
      }
      .padding(.horizontal, 24)
      .frame(height: 48)
      Rectangle().fill(NodStyle.hairline).frame(height: 1)
      ScrollView {
        VStack(alignment: .leading, spacing: 0) {
          sortRow
          NodTableGridView(table: shown)
          if shown.rows.isEmpty {
            Text("No rows contain “\(query)”.")
              .font(.nod(size: 13)).foregroundStyle(NodStyle.muted).padding(.top, 14)
          }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 8)
      }
    }
    .background(NodStyle.paneBackground)
    .onExitCommand(perform: onClose)
  }

  private var sortRow: some View {
    HStack(spacing: 6) {
      Menu {
        ForEach(Array(table.columns.enumerated()), id: \.offset) { index, column in
          Button(column.title.nodPlainText) {
            isAscending = sortColumn == index ? !isAscending : true
            sortColumn = index
          }
        }
        if sortColumn != nil {
          Divider()
          Button("As written") { sortColumn = nil }
        }
      } label: {
        NodToolLabel(title: sortTitle, symbol: "arrow.up.arrow.down")
      }
      .nodPlainMenu()
      Spacer()
      Text("\(shown.rows.count) rows")
        .font(NodTokens.Typography.hint.scaledFont).foregroundStyle(NodStyle.muted)
    }
    .padding(.leading, -6)
  }

  private var sortTitle: String {
    guard let sortColumn else { return "Sort" }
    let name = table.columns[sortColumn].title.nodPlainText
    let order =
      table.isNumeric(sortColumn)
      ? (isAscending ? "low to high" : "high to low") : (isAscending ? "A to Z" : "Z to A")
    return "\(name), \(order)"
  }
}
