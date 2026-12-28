import ComposableArchitecture
import SwiftUI

struct SideDiffView: View {
  @Bindable var store: StoreOf<SideDiffFeature>

  /// A generated file can hold tens of thousands of lines nobody reads here.
  static let lineLimit = 1500

  var body: some View {
    VStack(spacing: 0) {
      header
      Rectangle().fill(NodStyle.hairline).frame(height: 1)
      content
      if !store.comments.isEmpty { footer }
    }
    .task { store.send(.refresh) }
  }

  private var header: some View {
    HStack(spacing: 8) {
      Menu {
        ForEach(SideDiffClient.Base.allCases, id: \.self) { base in
          Button(base.rawValue) { store.send(.baseChosen(base)) }
        }
      } label: {
        NodChip { Text("\(store.base.rawValue) ▾") }
      }
      .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
      if !store.files.isEmpty {
        Text(store.files.count == 1 ? "1 file" : "\(store.files.count) files")
          .foregroundStyle(NodStyle.muted)
        counts(
          added: store.files.reduce(0) { $0 + $1.added },
          removed: store.files.reduce(0) { $0 + $1.removed })
      }
      Spacer(minLength: 4)
      if store.isLoading { ProgressView().controlSize(.mini) }
      Button {
        store.send(.refresh)
      } label: {
        Image(systemName: "arrow.clockwise").foregroundStyle(NodStyle.muted)
      }
      .buttonStyle(.plain)
      .help("Read the changes again")
      .accessibilityLabel("Refresh changes")
    }
    .font(.system(size: 11))
    .padding(.horizontal, 12)
    .frame(height: 34)
  }

  @ViewBuilder
  private var content: some View {
    if let error = store.error {
      notice(error)
    } else if store.files.isEmpty {
      notice(store.hasLoaded ? "No changes." : "Reading changes…")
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
          if let wanted = store.wanted { scroll.scrollTo(wanted, anchor: .top) }
        }
      }
    }
  }

  private func notice(_ text: String) -> some View {
    Text(text)
      .font(.system(size: 12.5))
      .foregroundStyle(NodStyle.muted)
      .multilineTextAlignment(.center)
      .padding(24)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private func counts(added: Int, removed: Int) -> some View {
    HStack(spacing: 5) {
      Text("+\(added)").foregroundStyle(NodStyle.added)
      Text("−\(removed)").foregroundStyle(NodStyle.removed)
    }
    .font(.system(size: 11, design: .monospaced))
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("\(added) added, \(removed) removed")
  }

  private func fileHeader(_ file: SideDiffFile) -> some View {
    Button {
      store.send(.fileToggled(file.path))
    } label: {
      HStack(spacing: 8) {
        Image(systemName: store.collapsed.contains(file.path) ? "chevron.right" : "chevron.down")
          .font(.system(size: 8, weight: .bold))
          .foregroundStyle(NodStyle.muted)
          .frame(width: 10)
        Text(file.path)
          .font(.system(size: 11.5, weight: .medium, design: .monospaced))
          .foregroundStyle(NodStyle.ink)
          .lineLimit(1)
          .truncationMode(.head)
        if let label = Self.label(file.status) {
          Text(label).font(.system(size: 10.5)).foregroundStyle(NodStyle.muted).lineLimit(1)
        }
        Spacer(minLength: 6)
        counts(added: file.added, removed: file.removed)
      }
      .padding(.horizontal, 12)
      .frame(height: 30)
      .background(NodStyle.cardBackground)
      .overlay(alignment: .bottom) { Rectangle().fill(NodStyle.hairline).frame(height: 1) }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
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
      Text("Too large or not text, so it isn't shown.")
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
      HStack(alignment: .top, spacing: 8) {
        Text(comment.text).font(.system(size: 12)).foregroundStyle(NodStyle.body)
        Spacer(minLength: 4)
        Button("Edit") { store.send(.commentStarted(path: file.path, line: line)) }
        Button("Remove") { store.send(.commentRemoved(comment.id)) }
      }
      .buttonStyle(NodLinkButtonStyle())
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
      .font(.system(size: 12))
      .lineLimit(2...8)
      .onSubmit { store.send(.commentSaved) }
      HStack(spacing: 8) {
        Button("Cancel") { store.send(.commentCancelled) }
          .buttonStyle(NodButtonStyle(weight: .plain))
        Button("Add comment") { store.send(.commentSaved) }
          .buttonStyle(NodButtonStyle(weight: .primary))
      }
    }
    .modifier(SideDiffNote())
  }

  private var footer: some View {
    HStack {
      Text(store.comments.count == 1 ? "1 comment" : "\(store.comments.count) comments")
        .font(.system(size: 11.5)).foregroundStyle(NodStyle.secondary)
      Spacer()
      Button("Send to Nod") { store.send(.sendTapped) }
        .buttonStyle(NodButtonStyle(weight: .primary))
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
    .background(NodStyle.cardBackground)
    .overlay(alignment: .top) { Rectangle().fill(NodStyle.hairline).frame(height: 1) }
  }
}

struct SideDiffRow: Identifiable {
  enum Content {
    case hunk(String)
    case line(SideDiffFile.Line)
  }

  var id: String
  var content: Content

  static func rows(of file: SideDiffFile, limit: Int) -> [SideDiffRow] {
    file.hunks.flatMap { hunk -> [SideDiffRow] in
      guard hunk.id < limit else { return [] }
      return [SideDiffRow(id: "\(file.path)@\(hunk.id)", content: .hunk(hunk.header))]
        + hunk.lines.prefix { $0.id < limit }.map {
          SideDiffRow(id: "\(file.path):\($0.id)", content: .line($0))
        }
    }
  }
}

private struct SideDiffNote: ViewModifier {
  func body(content: Content) -> some View {
    content
      .padding(10)
      .background(RoundedRectangle(cornerRadius: 8).fill(NodStyle.composerBackground))
      .overlay(RoundedRectangle(cornerRadius: 8).stroke(NodStyle.hairline, lineWidth: 1))
      .padding(.horizontal, 12)
      .padding(.vertical, 6)
  }
}

private struct SideDiffLineRow: View {
  let line: SideDiffFile.Line
  let onComment: () -> Void

  @State private var isHovering = false

  var body: some View {
    HStack(alignment: .top, spacing: 0) {
      Button(action: onComment) {
        ZStack(alignment: .trailing) {
          Text((line.new ?? line.old).map(String.init) ?? "")
            .foregroundStyle(NodStyle.muted)
            .opacity(isHovering ? 0 : 1)
          Image(systemName: "plus.bubble").foregroundStyle(NodStyle.actionInk)
            .opacity(isHovering ? 1 : 0)
        }
        .frame(width: 40, alignment: .trailing)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help("Comment on this line")
      .accessibilityLabel("Comment on line \(line.new ?? line.old ?? 0)")
      Text(marker).foregroundStyle(NodStyle.muted).frame(width: 18)
      Text(line.text.isEmpty ? " " : line.text)
        .foregroundStyle(ink)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    .font(NodStyle.mono)
    .padding(.vertical, 1)
    .padding(.trailing, 8)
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
    case .added: return NodStyle.added
    case .removed: return NodStyle.removed
    }
  }

  private var ground: Color {
    switch line.kind {
    case .context: return .clear
    case .added: return NodStyle.met.opacity(0.10)
    case .removed: return NodStyle.failed.opacity(0.10)
    }
  }
}
