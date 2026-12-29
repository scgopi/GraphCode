import AppKit
import ComposableArchitecture
import SwiftUI

struct SideFilesView: View {
  @Bindable var store: StoreOf<SideFilesFeature>
  let actions: NodContentActions
  var onQuote: (NodQuote) -> Void = { _ in }
  var livePage: (UUID, String) -> SideBrowserView? = { _, _ in nil }

  @FocusState private var isSearching: Bool
  @State private var isLooking = false

  var body: some View {
    if let page = store.page, let id = page.livePage, let live = livePage(id, page.path) {
      live.id(id)
    } else if let page = store.page {
      SideFilePageView(
        page: page, facts: store.facts, actions: actions, onQuote: onQuote,
        onSource: { store.send(.sourceShown($0)) },
        onPage: { store.send(.pageOpened) }, onBack: { store.send(.backTapped) })
    } else {
      list
    }
  }

  private var list: some View {
    let rows = store.rows
    return VStack(spacing: 0) {
      search(rows)
      Rectangle().fill(NodStyle.hairline).frame(height: 1)
      ScrollViewReader { scroll in
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
              if index == 0 || rows[index - 1].id.section != row.id.section {
                title(row.id.section, isFirst: index == 0)
              }
              line(row).id(row.id)
            }
            if rows.isEmpty { nothing }
          }
          .padding(EdgeInsets(top: 8, leading: 10, bottom: 16, trailing: 10))
        }
        .onChange(of: store.selected) { _, selected in
          isLooking = false
          if let selected { scroll.scrollTo(selected) }
        }
      }
      Rectangle().fill(NodStyle.hairline).frame(height: 1)
      Text("Return opens, ⌘Y looks, ⌘Return opens your editor")
        .font(.system(size: 12)).foregroundStyle(NodStyle.muted).lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 18)
        .frame(height: 34)
    }
    .onAppear { isSearching = true }
    .onChange(of: store.focusRequests) { isSearching = true }
  }

  private var nothing: some View {
    Text(store.query.isEmpty ? "No files here." : "No file is called “\(store.query)”.")
      .font(.system(size: 13)).foregroundStyle(NodStyle.secondary)
      .padding(9)
  }

  private func title(_ section: SideFileRow.Section, isFirst: Bool) -> some View {
    let words =
      switch section {
      case .chat: "From this chat"
      case .all: "All files in \(store.facts.project)"
      case .found: "Files that match"
      }
    return Text(words)
      .font(.system(size: 12)).foregroundStyle(NodStyle.muted)
      .padding(EdgeInsets(top: isFirst ? 8 : 16, leading: 9, bottom: 4, trailing: 9))
      .accessibilityAddTraits(.isHeader)
  }

  // MARK: Search

  private func search(_ rows: [SideFileRow]) -> some View {
    HStack(spacing: 8) {
      Image(systemName: "magnifyingglass").font(.system(size: 12))
        .foregroundStyle(NodStyle.secondary)
      TextField(
        "Find a file by name",
        text: Binding(get: { store.query }, set: { store.send(.queryChanged($0)) })
      )
      .textFieldStyle(.plain)
      .font(.system(size: 13))
      .foregroundStyle(NodStyle.ink)
      .focused($isSearching)
      .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow, .return, .escape]) {
        pressed($0, rows)
      }
      if !store.query.isEmpty {
        Button {
          store.send(.queryChanged(""))
        } label: {
          Image(systemName: "xmark.circle.fill").font(.system(size: 12))
            .foregroundStyle(NodStyle.muted)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Clear search")
      }
    }
    .padding(.horizontal, 10)
    .frame(height: 28)
    .background(
      RoundedRectangle(cornerRadius: NodTokens.Radius.button)
        .fill(NodTokens.Palette.surfaceRaised)
    )
    .overlay(
      RoundedRectangle(cornerRadius: NodTokens.Radius.button)
        .stroke(NodStyle.typing, lineWidth: isSearching ? 1 : 0)
    )
    .padding(.horizontal, 10)
    .frame(height: 42)
    .background {
      Button("Look") { isLooking.toggle() }
        .keyboardShortcut("y").opacity(0).accessibilityHidden(true)
      Button("Open in Editor") { selected(rows).map(openOutside) }
        .keyboardShortcut(.return).opacity(0).accessibilityHidden(true)
    }
  }

  private func selected(_ rows: [SideFileRow]) -> SideFileRow? {
    rows.first { $0.id == store.selected }
  }

  private func pressed(_ press: KeyPress, _ rows: [SideFileRow]) -> KeyPress.Result {
    let row = selected(rows)
    switch press.key {
    case .upArrow: store.send(.moved(-1))
    case .downArrow: store.send(.moved(1))
    case .return:
      guard let row else { return .ignored }
      press.modifiers.contains(.command) ? openOutside(row) : open(row)
    case .escape:
      guard !store.query.isEmpty else { return .ignored }
      store.send(.queryChanged(""))
    default:
      // With words in the field these keys move among its letters.
      guard store.query.isEmpty, let row, row.isFolder,
        row.isOpen == (press.key == .leftArrow)
      else { return .ignored }
      store.send(.folderToggled(row.path))
    }
    return .handled
  }

  // MARK: Rows

  private func url(_ row: SideFileRow) -> URL {
    URL(
      fileURLWithPath: (store.facts.directory ?? "") + "/" + row.path, isDirectory: row.isFolder)
  }

  private func open(_ row: SideFileRow) {
    store.send(.selected(row.id))
    if row.isFolder {
      store.send(.folderToggled(row.path))
    } else {
      store.send(.opened(path: url(row).path, lines: nil, section: nil))
    }
  }

  private func openOutside(_ row: SideFileRow) {
    row.isFolder ? NodEditor.reveal(url(row)) : NodEditor.open(url(row), line: nil)
  }

  private func line(_ row: SideFileRow) -> some View {
    let isSelected = row.id == store.selected
    return Button {
      NSApp.currentEvent?.modifierFlags.contains(.command) == true ? openOutside(row) : open(row)
    } label: {
      SideFileLine(row: row, isSelected: isSelected)
    }
    .buttonStyle(.plain)
    .popover(
      isPresented: Binding(get: { isLooking && isSelected }, set: { isLooking = $0 }),
      arrowEdge: .leading
    ) { actions.links.look(at: url(row).absoluteString) ?? AnyView(picture(row)) }
    .contextMenu {
      if !row.isFolder { Button("Open") { open(row) } }
      Button(row.isFolder ? "Reveal in Finder" : "Open in Your Editor") { openOutside(row) }
      Divider()
      Button("Copy Path") { NodClipboard.copy(row.path) }
      if !row.isFolder {
        Button("Reveal in Finder") { NodEditor.reveal(url(row)) }
        Button("Add to Message") { actions.addToMessage("`\(row.path)`") }
      }
    }
    .help(row.path)
  }

  private func picture(_ row: SideFileRow) -> some View {
    Group {
      if NodFileReference(path: row.path).isImage {
        NodPictureFigure(picture: NodPicture(path: url(row).path), store: .shared) {}
          .frame(maxWidth: 420, maxHeight: 360)
      } else {
        Text(row.name).font(.system(size: 13)).foregroundStyle(NodStyle.ink)
      }
    }
    .padding(14)
    .background(NodTokens.Palette.surfaceMenu)
  }
}

private struct SideFileLine: View {
  let row: SideFileRow
  let isSelected: Bool

  @State private var isHovering = false

  private var symbol: String {
    if row.isFolder { return "folder" }
    let file = NodFileReference(path: row.path)
    return file.isImage ? "photo" : file.isMarkdown ? "doc.text" : "doc"
  }

  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: "chevron.right")
        .font(.system(size: 9, weight: .medium))
        .rotationEffect(.degrees(row.isOpen ? 90 : 0))
        .foregroundStyle(isSelected ? NodStyle.body : NodStyle.muted)
        .opacity(row.isFolder ? 1 : 0)
        .frame(width: 12)
      Image(systemName: symbol).font(.system(size: 12))
        .foregroundStyle(isSelected ? NodStyle.ink : NodStyle.secondary)
        .frame(width: 16)
      Text(row.name).foregroundStyle(NodStyle.ink).lineLimit(1).layoutPriority(1)
      Text(row.note ?? "")
        .font(.system(size: 12))
        .foregroundStyle(isSelected ? NodStyle.body : NodStyle.muted)
        .lineLimit(1).truncationMode(.head)
      Spacer(minLength: 0)
      if let change = row.change {
        NodChangeCount(added: change.added, removed: change.removed, isOnSelected: isSelected)
          .fixedSize()
      }
    }
    .font(.system(size: 13))
    .padding(.leading, 10 + CGFloat(row.depth) * 18)
    .padding(.trailing, 10)
    .frame(height: 30)
    .background(
      RoundedRectangle(cornerRadius: NodTokens.Radius.button)
        .fill(
          isSelected
            ? NodTokens.Palette.surfaceSelected
            : isHovering ? NodTokens.Palette.surfaceRaised : .clear)
    )
    .contentShape(Rectangle())
    .onHover { isHovering = $0 }
    .accessibilityElement(children: .combine)
    .accessibilityAddTraits(isSelected ? .isSelected : [])
  }
}
