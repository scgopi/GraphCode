import SwiftUI

/// The surface every menu of the chat is drawn on.
struct NodMenuPanel<Content: View>: View {
  var width: CGFloat
  @ViewBuilder var content: Content

  var body: some View {
    VStack(alignment: .leading, spacing: 0) { content }
      .padding(6)
      .frame(width: width, alignment: .leading)
      .background(
        RoundedRectangle(cornerRadius: NodTokens.Radius.panel)
          .fill(NodTokens.Palette.surfaceMenu)
          .shadow(color: .black.opacity(0.8), radius: 16, y: 12)
      )
      .overlay(
        RoundedRectangle(cornerRadius: NodTokens.Radius.panel)
          .stroke(NodTokens.Palette.lineStrong, lineWidth: 1))
  }
}

/// Rows with an icon and rows with a tick begin their text at the same place.
enum NodMenuMetrics {
  static let iconWidth: CGFloat = 16
  static let textInset: CGFloat = 9 + iconWidth + 10
  @MainActor static var choiceFont: Font { .nod(size: 13.5) }
}

struct NodMenuHeader: View {
  let title: String

  var body: some View {
    Text(title)
      .font(.nod(size: 12))
      .foregroundStyle(NodStyle.muted)
      .padding(.horizontal, 9)
      .padding(.top, 8)
      .padding(.bottom, 4)
  }
}

struct NodMenuLine: View {
  var body: some View {
    Rectangle().fill(NodTokens.Palette.lineStrong).frame(height: 1)
      .padding(.vertical, 6)
      .padding(.horizontal, 9)
  }
}

struct NodMenuRow: View {
  var symbol: String?
  let title: Text
  var titleWidth: CGFloat?
  var detail = ""
  var hint = ""
  /// The row the keyboard is on. Without one, the row under the pointer is lit.
  var isSelected: Bool?
  let action: () -> Void

  @State private var isHovering = false

  private var isLit: Bool { isSelected ?? isHovering }

  var body: some View {
    Button(action: action) {
      HStack(spacing: 10) {
        if let symbol {
          Image(systemName: symbol).font(.nod(size: 12)).frame(width: NodMenuMetrics.iconWidth)
            .foregroundStyle(isLit ? NodStyle.ink : NodStyle.secondary)
        }
        title
          .foregroundStyle(NodStyle.ink)
          .lineLimit(1)
          .frame(width: titleWidth, alignment: .leading)
          .layoutPriority(1)
        Text(detail)
          .font(.nod(size: 12))
          .foregroundStyle(isLit ? NodStyle.body : NodStyle.muted)
          .lineLimit(1)
          .truncationMode(.middle)
        Spacer(minLength: 0)
        if !hint.isEmpty {
          Text(hint)
            .font(.nod(size: 12))
            .foregroundStyle(isLit ? NodStyle.body : NodStyle.muted)
            .fixedSize()
        }
      }
      .font(.nod(size: 13))
      .padding(.horizontal, 9)
      .frame(minHeight: 30)
      .background(
        RoundedRectangle(cornerRadius: 6)
          .fill(isLit ? NodTokens.Palette.surfaceSelected : .clear)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { isHovering = $0 }
    .accessibilityAddTraits(isLit ? .isSelected : [])
  }
}

/// What `/` and `@` offer, over the message box.
struct NodComposerMenuView: View {
  let menu: NodComposerMenu
  let projectName: String
  var width: CGFloat = 560
  let onChoose: (NodComposerMenu.Item) -> Void

  var body: some View {
    if menu.hasNoMatch, !menu.query.isEmpty {
      NodMenuPanel(width: width) {
        HStack(spacing: 4) {
          Text("Nothing in \(projectName) matches “\(menu.query)”.")
            .foregroundStyle(NodStyle.secondary)
            .lineLimit(1)
          Button("Choose a file") { onChoose(.chooseFile) }
            .buttonStyle(NodLinkButtonStyle())
        }
        .font(.nod(size: 13))
        .padding(.horizontal, 10)
        .frame(minHeight: 40)
      }
    } else {
      NodMenuPanel(width: width) {
        ForEach(menu.sections) { section in
          if section.title.isEmpty {
            if menu.sections.count > 1 { NodMenuLine() }
          } else {
            NodMenuHeader(title: section.title)
          }
          ForEach(section.items) { row($0) }
        }
      }
    }
  }

  @ViewBuilder
  private func row(_ item: NodComposerMenu.Item) -> some View {
    let isSelected = item == menu.selected
    switch item {
    case .command(let command):
      NodMenuRow(
        title: Text("/\(command.name)").font(.nod(size: 12.5, design: .monospaced)),
        titleWidth: 84, detail: command.detail, hint: isSelected ? "Return" : "",
        isSelected: isSelected
      ) { onChoose(item) }
    case .mention(let mention):
      NodMenuRow(
        symbol: mention.isFile ? "doc" : "bubble.left",
        title: Self.marked(mention.title, menu.query), detail: mention.detailLine,
        hint: hint(mention, isSelected), isSelected: isSelected
      ) { onChoose(item) }
    case .chooseFile:
      NodMenuRow(symbol: "folder", title: Text("Choose a file"), isSelected: isSelected) {
        onChoose(item)
      }
    }
  }

  private func hint(_ mention: NodMention, _ isSelected: Bool) -> String {
    if case .loop(_, let isRunning, _) = mention.kind, isRunning { return "Tab messages it" }
    return isSelected ? "Return adds" : ""
  }

  /// The letters that were typed, in bold.
  static func marked(_ title: String, _ query: String) -> Text {
    guard !query.isEmpty, let range = title.range(of: query, options: .caseInsensitive) else {
      return Text(title)
    }
    return Text(title[..<range.lowerBound])
      + Text(title[range]).fontWeight(.bold)
      + Text(title[range.upperBound...])
  }
}

extension NodMention {
  var isFile: Bool { if case .file = kind { return true } else { return false } }

  var detailLine: String {
    switch kind {
    case .loop(_, _, let detail): return detail
    case .file(let path): return (path as NSString).deletingLastPathComponent
    }
  }
}
