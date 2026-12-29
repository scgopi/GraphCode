import ComposableArchitecture
import SwiftUI

struct SideDiffView: View {
  @Bindable var store: StoreOf<SideDiffFeature>
  @FocusState private var isCommenting: Bool

  /// A generated file can hold tens of thousands of lines nobody reads here.
  static let lineLimit = 1500

  var body: some View {
    VStack(spacing: 0) {
      header
      Rectangle().fill(NodStyle.hairline).frame(height: 1)
      content
        .overlay(alignment: .bottom) { SideGitCard(store: store).padding(12) }
      if store.error == nil, store.hasLoaded { SideDiffFoot(store: store) }
    }
    .task { store.send(.refresh) }
  }

  private var header: some View {
    HStack(spacing: 6) {
      SideSegments(
        titles: SideDiffClient.Base.allCases.map(\.rawValue),
        selected: SideDiffClient.Base.allCases.firstIndex(of: store.base) ?? 0
      ) { store.send(.baseChosen(SideDiffClient.Base.allCases[$0])) }
      if !store.files.isEmpty {
        Text(store.files.count == 1 ? "1 file" : "\(store.files.count) files")
          .font(.system(size: 12.5)).foregroundStyle(NodStyle.secondary)
          .padding(.leading, 6)
      }
      Spacer(minLength: 4)
      if store.isLoading { ProgressView().controlSize(.mini) }
      SidePanelButton(symbol: "chevron.left", name: "Previous change") {
        store.send(.stepped(-1))
      }
      .disabled(store.files.isEmpty)
      SidePanelButton(symbol: "chevron.right", name: "Next change") { store.send(.stepped(1)) }
        .disabled(store.files.isEmpty)
      Menu {
        Button("Read the Changes Again") { store.send(.refresh) }
        Button("Copy the List of Files") {
          NodClipboard.copy(store.files.map(\.path).joined(separator: "\n"))
        }
      } label: {
        Image(systemName: "ellipsis").font(.system(size: 12))
          .foregroundStyle(NodStyle.secondary)
          .frame(width: 26, height: 26).contentShape(Rectangle())
      }
      .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
      .accessibilityLabel("More")
    }
    .lineLimit(1)
    .padding(.horizontal, 10)
    .frame(height: 42)
  }

  @ViewBuilder
  private var content: some View {
    if let error = store.error {
      notice("Cannot show the changes", error)
    } else if store.files.isEmpty {
      if store.hasLoaded {
        notice("No changes yet", "Edits by you or Nod show up here as they happen.")
      } else {
        Color.clear
      }
    } else {
      ScrollViewReader { scroll in
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 0, pinnedViews: .sectionHeaders) {
            ForEach(store.files) { file in
              Section {
                if !store.collapsed.contains(file.path) { fileBody(file) }
              } header: {
                fileHeader(file)
              }
              .id(file.path)
            }
          }
          .padding(.bottom, 16)
        }
        .onChange(of: store.wantedCount, initial: true) {
          if let wanted = store.wanted { scroll.scrollTo(wanted, anchor: UnitPoint(x: 0, y: 0.1)) }
        }
      }
    }
  }

  private func notice(_ title: String, _ text: String) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(title).font(.system(size: 15, weight: .semibold)).foregroundStyle(NodStyle.ink)
      Text(text).font(.system(size: 14)).foregroundStyle(NodStyle.secondary)
    }
    .padding(24)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
  }

  private func fileHeader(_ file: SideDiffFile) -> some View {
    let isOpen = !store.collapsed.contains(file.path)
    return HStack(spacing: 8) {
      Button {
        store.send(.fileToggled(file.path))
      } label: {
        HStack(spacing: 8) {
          Image(systemName: "chevron.right")
            .font(.system(size: 9, weight: .medium))
            .rotationEffect(.degrees(isOpen ? 90 : 0))
            .foregroundStyle(NodStyle.muted)
            .frame(width: 10)
          Text(shown(file.path))
            .font(.system(size: 12.5, design: .monospaced))
            .foregroundStyle(NodStyle.ink)
            .truncationMode(.head)
          if let label = Self.label(file.status) {
            Text(label).font(.system(size: 12)).foregroundStyle(NodStyle.muted)
          }
          if !file.isBinary { NodChangeCount(added: file.added, removed: file.removed).fixedSize() }
          Spacer(minLength: 4)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help(file.path)
      .accessibilityLabel("\(file.path), \(file.added) added, \(file.removed) removed")
      .accessibilityHint(isOpen ? "Hides its changes" : "Shows its changes")
      Toggle(
        "Viewed",
        isOn: Binding(
          get: { store.viewed[file.path] != nil },
          set: { _ in store.send(.viewedToggled(file.path)) })
      )
      .toggleStyle(.checkbox)
      .controlSize(.small)
      .font(.system(size: 12))
      .foregroundStyle(NodStyle.secondary)
      .fixedSize()
    }
    .lineLimit(1)
    .padding(.horizontal, 14)
    .frame(height: 36)
    .background(NodTokens.Palette.surfaceSidebar)
    .overlay(alignment: .bottom) { Rectangle().fill(NodStyle.hairline).frame(height: 1) }
  }

  /// Its name, with the folder when two of these files share it.
  private func shown(_ path: String) -> String {
    let name = (path as NSString).lastPathComponent
    let isShared = store.files.count { ($0.path as NSString).lastPathComponent == name } > 1
    return isShared ? path : name
  }

  static func label(_ status: SideDiffFile.Status) -> String? {
    switch status {
    case .added: return "new"
    case .deleted: return "deleted"
    case .modified: return nil
    case .renamed(let from): return "from \(from)"
    }
  }

  @ViewBuilder
  private func fileBody(_ file: SideDiffFile) -> some View {
    if file.isBinary {
      Text(
        file.needsProgram
          ? "This project runs this file through a program of its own, so it isn't shown."
          : "Too large or not text, so it isn't shown."
      )
      .font(.system(size: 11.5)).foregroundStyle(NodStyle.muted).padding(12)
    } else {
      // One lazy stack holds every row of every file, so a row's name says which file it is of.
      ForEach(SideDiffRow.rows(of: file, limit: Self.lineLimit)) { row in
        switch row.content {
        case .hunk(let header):
          Text(header)
            .font(NodStyle.mono)
            .foregroundStyle(NodStyle.muted)
            .lineLimit(1)
            .padding(.horizontal, 12)
            .padding(.vertical, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.white.opacity(0.03))
        case .line(let line):
          lineView(line, in: file)
        }
      }
      if let last = file.hunks.last?.lines.last?.id, last >= Self.lineLimit {
        Text("\(last + 1 - Self.lineLimit) more lines not shown.")
          .font(.system(size: 11.5)).foregroundStyle(NodStyle.muted).padding(12)
      }
    }
  }

  @ViewBuilder
  private func lineView(_ line: SideDiffFile.Line, in file: SideDiffFile) -> some View {
    let key = SideDiffFeature.key(file.path, line)
    SideDiffLineRow(line: line) {
      store.send(.commentStarted(path: file.path, line: line))
    }
    if store.editing?.id == key {
      editor
    } else if let comment = store.comments.first(where: { $0.id == key }) {
      VStack(alignment: .leading, spacing: 2) {
        Text(comment.text).font(.system(size: 14)).lineSpacing(4).foregroundStyle(NodStyle.ink)
        HStack(spacing: 12) {
          Text("Line \(line.new ?? line.old ?? 0)")
            .font(.system(size: 12)).foregroundStyle(NodStyle.muted)
          Spacer(minLength: 4)
          Button("Edit") { store.send(.commentStarted(path: file.path, line: line)) }
          Button("Remove") { store.send(.commentRemoved(comment.id)) }
        }
        .buttonStyle(NodLinkButtonStyle())
      }
      .modifier(SideDiffNote())
    }
  }

  private var editor: some View {
    VStack(alignment: .trailing, spacing: 8) {
      TextField(
        "Comment for Nod",
        text: Binding(
          get: { store.editing?.text ?? "" }, set: { store.send(.commentChanged($0)) }),
        axis: .vertical
      )
      .textFieldStyle(.plain)
      .font(.system(size: 14))
      .foregroundStyle(NodStyle.ink)
      .focused($isCommenting)
      .onAppear { isCommenting = true }
      .lineLimit(1...8)
      .onSubmit { store.send(.commentSaved) }
      HStack(spacing: 8) {
        Button("Cancel") { store.send(.commentCancelled) }
          .buttonStyle(NodButtonStyle(weight: .plain))
        Button("Add comment") { store.send(.commentSaved) }
          .buttonStyle(NodButtonStyle(weight: .primary))
      }
    }
    .modifier(SideDiffNote(isEditing: true))
  }
}

struct SideDiffRow: Identifiable {
  enum Content {
    case hunk(String)
    case line(SideDiffFile.Line)
  }

  var id: String
  var content: Content

  static func id(of hunk: SideDiffFile.Hunk, in file: SideDiffFile) -> String {
    "\(file.path)@\(hunk.id)"
  }

  static func rows(of file: SideDiffFile, limit: Int) -> [SideDiffRow] {
    file.hunks.flatMap { hunk -> [SideDiffRow] in
      guard hunk.id < limit else { return [] }
      return [SideDiffRow(id: id(of: hunk, in: file), content: .hunk(hunk.header))]
        + hunk.lines.prefix { $0.id < limit }.map {
          SideDiffRow(id: "\(file.path):\($0.id)", content: .line($0))
        }
    }
  }
}

private struct SideDiffNote: ViewModifier {
  var isEditing = false

  func body(content: Content) -> some View {
    content
      .padding(.horizontal, 12)
      .padding(.vertical, 9)
      .background(RoundedRectangle(cornerRadius: 8).fill(NodTokens.Palette.surfaceMenu))
      .overlay(
        RoundedRectangle(cornerRadius: 8).stroke(NodStyle.action, lineWidth: isEditing ? 2 : 0)
      )
      .padding(EdgeInsets(top: 4, leading: 64, bottom: 8, trailing: 14))
  }
}

private struct SideDiffLineRow: View {
  let line: SideDiffFile.Line
  let onComment: () -> Void

  @State private var isHovering = false

  var body: some View {
    HStack(alignment: .top, spacing: 0) {
      Button(action: onComment) {
        ZStack(alignment: .leading) {
          Text((line.new ?? line.old).map(String.init) ?? "")
            .foregroundStyle(line.kind == .context ? NodStyle.muted : ink)
            .opacity(isHovering ? 0 : 1)
          Image(systemName: "plus.bubble").foregroundStyle(NodStyle.actionInk)
            .opacity(isHovering ? 1 : 0)
        }
        .frame(width: 32, alignment: .leading)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help("Comment on this line")
      .accessibilityLabel("Comment on line \(line.new ?? line.old ?? 0)")
      Text(marker).foregroundStyle(ink).frame(width: 18, alignment: .leading)
      Text(line.text.isEmpty ? " " : line.text)
        .foregroundStyle(ink)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    .font(.system(size: 12.5, design: .monospaced))
    .frame(minHeight: 20)
    .padding(.horizontal, 14)
    .background(ground)
    .onHover { isHovering = $0 }
  }

  private var marker: String {
    switch line.kind {
    case .context: return " "
    case .added: return "+"
    case .removed: return "−"
    }
  }

  private var ink: Color {
    switch line.kind {
    case .context: return NodStyle.secondary
    case .added: return NodTokens.Palette.textAdded
    case .removed: return NodTokens.Palette.textRemoved
    }
  }

  private var ground: Color {
    switch line.kind {
    case .context: return .clear
    case .added: return NodTokens.Palette.surfaceAdded
    case .removed: return NodTokens.Palette.surfaceRemoved
    }
  }
}
