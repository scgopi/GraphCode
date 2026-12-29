import GraphcodeKit
import SwiftUI

/// What a turn changed, for the list under its answer.
struct NodTurnChanges: Equatable {
  var files: [NodFileChange]
  /// Files the runtime counted that no edit was shown for.
  var others: Int
  var added: Int
  var removed: Int

  var count: Int { files.count + others }
}

/// The look of a file chip outside running text.
struct NodFileChip: View {
  let name: String
  var symbol = "doc"
  var detail: String?

  var body: some View {
    HStack(spacing: 4) {
      Image(systemName: symbol).font(.nod(size: 11)).foregroundStyle(NodStyle.secondary)
      Text(NSAttributedString.shortened(name, limit: 40))
        .font(.nod(size: 12.5, design: .monospaced))
        .foregroundStyle(NodStyle.ink)
      if let detail {
        Text(detail).font(.nod(size: 12)).foregroundStyle(NodStyle.secondary)
          .padding(.leading, 3)
      }
    }
    .lineLimit(1)
    .padding(EdgeInsets(top: 2, leading: 5, bottom: 2, trailing: 7))
    .background(
      RoundedRectangle(cornerRadius: NodTokens.Radius.chip).fill(NodTokens.Palette.surfaceMenu))
  }
}

struct NodChangeCount: View {
  let added: Int
  let removed: Int
  var isOnSelected = false

  var body: some View {
    HStack(spacing: 5) {
      Text("+\(added)").foregroundStyle(NodTokens.Palette.textAdded)
      Text("−\(removed)").foregroundStyle(
        isOnSelected ? NodTokens.Palette.textRemovedOnSelected : NodTokens.Palette.textRemoved)
    }
    .font(.nod(size: 13).monospacedDigit())
    .accessibilityElement()
    .accessibilityLabel("\(added) lines added, \(removed) removed")
  }
}

struct NodChangedFilesView: View {
  static let headerHeight: CGFloat = 33
  static let rowHeight: CGFloat = 35

  let changes: NodTurnChanges

  @Environment(\.nodContentActions) private var actions

  var body: some View {
    let facts = actions.links.facts
    VStack(spacing: 0) {
      HStack(spacing: 0) {
        Text("\(changes.count) file\(changes.count == 1 ? "" : "s") changed")
          .font(.nod(size: 13, weight: .semibold)).foregroundStyle(NodStyle.ink)
        Spacer(minLength: 8)
        if changes.files.isEmpty {
          NodChangeCount(added: changes.added, removed: changes.removed).padding(.trailing, 8)
        }
        if facts.host == nil {
          NodToolButton(title: "Review all", symbol: "plus.forwardslash.minus") {
            actions.links.show(.diff(nil))
          }
        }
      }
      .frame(minHeight: 32)
      line
      ForEach(changes.files) { file in
        HStack(spacing: 12) {
          Button {
            open(file)
          } label: {
            NodFileChip(
              name: facts.shown(file.path),
              symbol: NodFileReference(path: file.path).isMarkdown ? "doc.text" : "doc")
          }
          .buttonStyle(.plain)
          .help(file.path)
          if file.isNew {
            Text("New file").font(.nod(size: 13)).foregroundStyle(NodStyle.muted)
          }
          Spacer(minLength: 8)
          NodChangeCount(added: file.added, removed: file.removed)
        }
        .frame(minHeight: Self.rowHeight - 1)
        .contentShape(Rectangle())
        .contextMenu { menu(file) }
        line
      }
      if changes.others > 0, !changes.files.isEmpty {
        Text("and \(changes.others) more")
          .font(.nod(size: 13)).foregroundStyle(NodStyle.muted)
          .frame(maxWidth: .infinity, alignment: .leading)
          .frame(minHeight: Self.rowHeight)
      }
    }
  }

  private var line: some View { Rectangle().fill(NodStyle.hairline).frame(height: 1) }

  private func open(_ file: NodFileChange) {
    if actions.links.facts.host == nil,
      NSApp.currentEvent?.modifierFlags.contains(.command) == true
    {
      NodEditor.open(url(file), line: nil)
    } else {
      actions.links.show(.diff(file.path))
    }
  }

  private func url(_ file: NodFileChange) -> URL {
    let root = actions.links.facts.directory ?? "/"
    return URL(fileURLWithPath: file.path.hasPrefix("/") ? file.path : root + "/" + file.path)
  }

  @ViewBuilder
  private func menu(_ file: NodFileChange) -> some View {
    let isHere = actions.links.facts.host == nil
    if isHere {
      Button("Show Changes") { actions.links.show(.diff(file.path)) }
      Button("Open File") {
        actions.links.show(.file(path: url(file).path, lines: nil, section: nil))
      }
      Button("Open in Your Editor") { NodEditor.open(url(file), line: nil) }
      Divider()
    }
    Button("Copy Path") { NodClipboard.copy(file.path) }
    if isHere { Button("Reveal in Finder") { NodEditor.reveal(url(file)) } }
    Divider()
    Button("Add to Message") { actions.addToMessage("`\(file.path)`") }
  }
}

/// A document Nod wrote, with what is in it.
struct NodDocumentCard: View {
  let document: NodDocument

  @Environment(\.nodContentActions) private var actions
  @Environment(\.nodMarkdownStyle) private var style

  private var name: String { (document.path as NSString).lastPathComponent }

  var body: some View {
    let layout =
      style.isNarrow
      ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
      : AnyLayout(HStackLayout(alignment: .center, spacing: 14))
    layout {
      if !style.isNarrow {
        Image(systemName: "doc.text").font(.nod(size: 16)).foregroundStyle(NodStyle.secondary)
      }
      VStack(alignment: .leading, spacing: 1) {
        Text(document.title)
          .font(.nod(size: 15, weight: .semibold)).foregroundStyle(NodStyle.ink)
          .lineLimit(2)
        Text(detail).font(.nod(size: 13)).foregroundStyle(NodStyle.secondary).lineLimit(1)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      Button("Read") {
        actions.links.show(.file(path: document.path, lines: nil, section: nil))
      }
      .buttonStyle(NodButtonStyle(weight: .secondary))
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 14)
    .background(
      RoundedRectangle(cornerRadius: NodTokens.Radius.card)
        .fill(NodTokens.Palette.surfaceRaised))
  }

  private var detail: String {
    if document.headings.isEmpty { return name }
    if style.isNarrow {
      let count = document.headings.count
      return "\(name), \(count) heading\(count == 1 ? "" : "s")"
    }
    return "\(name). " + document.headings.joined(separator: ", ")
  }
}

/// What went with a message: pictures as pictures, files and folders as chips.
struct NodSentAttachments: View {
  let attachments: [NodAttachment]

  @Environment(\.nodContentActions) private var actions

  private var pictures: [NodPicture] {
    actions.links.facts.host == nil
      ? attachments.filter { $0.kind == .image }.map { NodPicture(path: $0.reference) } : []
  }

  var body: some View {
    let isHere = actions.links.facts.host == nil
    let others = attachments.filter { $0.kind != .image || !isHere }
    let pictures = pictures
    if !pictures.isEmpty {
      NodFlowRow(spacing: 10) {
        ForEach(Array(pictures.enumerated()), id: \.offset) { index, picture in
          Button {
            actions.showPicture(picture, pictures)
          } label: {
            NodPictureImage(picture: picture, isFilling: true, longestSide: 640)
              .frame(width: Self.width(picture), height: 96)
              .clipShape(RoundedRectangle(cornerRadius: NodTokens.Radius.button))
              .overlay(
                RoundedRectangle(cornerRadius: NodTokens.Radius.button)
                  .stroke(NodStyle.hairline, lineWidth: 1))
          }
          .buttonStyle(.plain)
          .contextMenu { NodPictureMenu(picture: picture) }
          .accessibilityLabel("Image \(index + 1), \(picture.name)")
        }
      }
      .padding(.top, 4)
    }
    if !others.isEmpty {
      NodFlowRow(spacing: 6) {
        ForEach(Array(others.enumerated()), id: \.offset) { _, attachment in
          if attachment.kind == .loopTranscript || !isHere {
            NodFileChip(name: attachment.name, symbol: attachment.symbol)
          } else {
            file(attachment.reference)
          }
        }
      }
      .padding(.top, 2)
    }
  }

  static func width(_ picture: NodPicture) -> CGFloat {
    guard let size = picture.size, size.height > 0 else { return 154 }
    return min(max(96 * size.width / size.height, 48), 154)
  }

  private func file(_ path: String) -> some View {
    let facts = actions.links.facts
    let held = facts.held(path)
    let url = URL(fileURLWithPath: path, isDirectory: held != nil)
    let isDocument = NodFileReference(path: path).isMarkdown
    return Button {
      actions.openLink(url.absoluteString)
    } label: {
      NodFileChip(
        name: held == nil
          ? facts.inProject(path).map(facts.shown) ?? url.lastPathComponent
          : facts.inProject(path) ?? url.lastPathComponent,
        symbol: held != nil ? "folder" : isDocument ? "doc.text" : "doc",
        detail: held.map { "\($0) file\($0 == 1 ? "" : "s")" })
    }
    .buttonStyle(.plain)
    .help(path)
  }
}

extension NodFileFacts {
  /// How many files a folder holds, or `nil` for a file.
  func held(_ path: String) -> Int? {
    guard let inside = inProject(path), let index, index.folders.contains(inside) else {
      return nil
    }
    return index.paths.count { $0.hasPrefix(inside + "/") }
  }
}
