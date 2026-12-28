import AppKit
import SwiftUI

/// The pictures of one paragraph: one at its size, a strip, or a before and an after.
struct NodPicturesView: View {
  let pictures: [NodPicture]
  var store = NodPictureStore.shared

  @Environment(\.nodContentActions) private var actions
  @State private var width: CGFloat = 860
  @State private var chosen: Int?
  @State private var showsAll = false
  @FocusState private var isFocused: Bool

  private static let stripHeight: CGFloat = 130

  var body: some View {
    Group {
      if pictures.count == 1, let picture = pictures.first {
        NodPictureFigure(picture: picture, store: store) { open(picture) }
      } else if let pair {
        comparison(pair)
      } else {
        strip
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .onGeometryChange(for: CGFloat.self) {
      $0.size.width
    } action: {
      width = $0
    }
  }

  private func open(_ picture: NodPicture) { actions.showPicture(picture, pictures) }

  // MARK: Before and after

  private var pair: (before: NodPicture, after: NodPicture)? {
    NodPicture.pair(in: pictures)
  }

  private func comparison(_ pair: (before: NodPicture, after: NodPicture)) -> some View {
    let isStacked = width < 600
    let layout =
      isStacked
      ? AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
      : AnyLayout(HStackLayout(alignment: .top, spacing: 16))
    return layout {
      ForEach([pair.before, pair.after]) { picture in
        VStack(alignment: .leading, spacing: 8) {
          tile(picture, height: isStacked ? width * 0.62 : (width - 16) / 2 * 0.625)
          Text(Self.label(picture.alt))
            .font(.system(size: 13)).foregroundStyle(NodStyle.secondary)
        }
      }
    }
  }

  static func label(_ alt: String) -> AttributedString {
    var text = AttributedString(alt)
    let word = alt.prefix { $0.isLetter }
    if let range = text.range(of: word) {
      text[range].font = .system(size: 13, weight: .semibold)
      text[range].foregroundColor = NodStyle.ink
    }
    return text
  }

  // MARK: Several

  private var strip: some View {
    let isFolded = pictures.count > 4 && !showsAll
    let shown = isFolded ? Array(pictures.prefix(3)) : pictures
    let columns = Array(
      repeating: GridItem(.flexible(minimum: 60), spacing: 10), count: width < 600 ? 2 : 4)
    return LazyVGrid(columns: columns, spacing: 10) {
      ForEach(Array(shown.enumerated()), id: \.offset) { index, picture in
        tile(picture, height: Self.stripHeight)
          .overlay {
            if isFocused, chosen == index {
              RoundedRectangle(cornerRadius: 10).inset(by: -4)
                .stroke(NodStyle.action, lineWidth: 2)
            }
          }
      }
      if isFolded {
        Button {
          showsAll = true
        } label: {
          Text("\(pictures.count - 3) more")
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(NodStyle.ink)
            .frame(maxWidth: .infinity)
            .frame(height: Self.stripHeight)
            .background(
              RoundedRectangle(cornerRadius: NodTokens.Radius.button)
                .fill(NodTokens.Palette.surfaceMenu))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Show \(pictures.count - 3) more images")
      }
    }
    .focusable()
    .focusEffectDisabled()
    .focused($isFocused)
    .onChange(of: isFocused) { if isFocused, chosen == nil { chosen = 0 } }
    .onKeyPress(keys: [.leftArrow, .rightArrow, .space]) { press in
      if press.key == .space {
        if let chosen, shown.indices.contains(chosen) { open(shown[chosen]) }
      } else {
        let step = press.key == .leftArrow ? -1 : 1
        chosen = min(max((chosen ?? 0) + step, 0), shown.count - 1)
      }
      return .handled
    }
  }

  private func tile(_ picture: NodPicture, height: CGFloat) -> some View {
    NodPictureImage(picture: picture, store: store, isFilling: true)
      .frame(maxWidth: .infinity)
      .frame(height: height, alignment: .top)
      .clipShape(RoundedRectangle(cornerRadius: NodTokens.Radius.button))
      .overlay(
        RoundedRectangle(cornerRadius: NodTokens.Radius.button)
          .stroke(NodStyle.hairline, lineWidth: 1)
      )
      .contentShape(Rectangle())
      .onTapGesture { open(picture) }
      .contextMenu { NodPictureMenu(picture: picture) }
      .accessibilityLabel(picture.alt.isEmpty ? picture.name : picture.alt)
      .accessibilityAddTraits(.isButton)
  }
}

/// One picture: never larger than it is, nor taller than 480 points.
struct NodPictureFigure: View {
  let picture: NodPicture
  let store: NodPictureStore
  let onOpen: () -> Void

  @State private var isHovering = false

  @Environment(\.nodContentActions) private var actions

  private var image: NSImage? {
    if case .web(let url) = picture.source { return store.web[url] }
    return nil
  }

  private var points: CGSize? {
    picture.points ?? image.map { $0.size }
  }

  var body: some View {
    if let points {
      VStack(alignment: .leading, spacing: 8) {
        figure(points)
        if !picture.alt.isEmpty {
          Text(picture.alt)
            .font(.system(size: 13))
            .lineSpacing(4)
            .foregroundStyle(NodStyle.secondary)
        }
      }
    } else {
      NodPicturePlaceholder(picture: picture, store: store)
    }
  }

  @ViewBuilder
  private func figure(_ points: CGSize) -> some View {
    let limit = NodPicture.tallest
    if picture.isTall {
      NodPictureImage(picture: picture, store: store, isFilling: true)
        .frame(maxWidth: min(points.width, 420))
        .frame(height: limit, alignment: .top)
        .overlay(alignment: .bottom) {
          Button("Show the whole image", action: onOpen)
            .buttonStyle(NodLinkButtonStyle())
            .frame(maxWidth: .infinity)
            .frame(height: 40)
            .background(NodTokens.Palette.surfaceMenu)
        }
        .modifier(frame)
    } else {
      NodPictureImage(picture: picture, store: store, isFilling: false)
        .aspectRatio(points.width / points.height, contentMode: .fit)
        .frame(maxWidth: points.width * min(1, limit / points.height))
        .modifier(frame)
        .overlay(alignment: .topTrailing) {
          if points.width > 340 { tools.opacity(isHovering ? 1 : 0) }
        }
    }
  }

  private var frame: some ViewModifier {
    NodPictureFrame(picture: picture, isHovering: $isHovering, onOpen: onOpen)
  }

  private var tools: some View {
    HStack(spacing: 2) {
      NodToolButton(
        title: "Open", symbol: "arrow.up.left.and.arrow.down.right", action: onOpen)
      if case .file(let path) = picture.source {
        let url = URL(fileURLWithPath: path)
        NodToolButton(title: "Copy", symbol: "doc.on.doc") { NodEditor.copyPicture(url) }
        NodToolButton(title: "Save", symbol: "square.and.arrow.down") { NodEditor.save(url) }
        NodToolButton(title: "Ask about this", symbol: "arrow.right") { actions.attach(url) }
      }
    }
    .padding(3)
    .background(
      RoundedRectangle(cornerRadius: NodTokens.Radius.button)
        .fill(NodTokens.Palette.surfaceMenu)
    )
    .overlay(
      RoundedRectangle(cornerRadius: NodTokens.Radius.button)
        .stroke(NodTokens.Palette.lineStrong, lineWidth: 1)
    )
    .padding(12)
  }
}

private struct NodPictureFrame: ViewModifier {
  let picture: NodPicture
  @Binding var isHovering: Bool
  let onOpen: () -> Void

  func body(content: Content) -> some View {
    content
      .clipShape(RoundedRectangle(cornerRadius: NodTokens.Radius.button))
      .contentShape(Rectangle())
      .onTapGesture(perform: onOpen)
      .onHover { isHovering = $0 }
      .contextMenu { NodPictureMenu(picture: picture) }
      .accessibilityLabel(picture.alt.isEmpty ? picture.name : picture.alt)
      .accessibilityAddTraits(.isImage)
      .accessibilityAction(named: "Open", onOpen)
  }
}

struct NodPictureMenu: View {
  let picture: NodPicture

  @Environment(\.nodContentActions) private var actions

  var body: some View {
    if case .file(let path) = picture.source {
      let url = URL(fileURLWithPath: path)
      Button("Copy Image") { NodEditor.copyPicture(url) }
      Button("Save As…") { NodEditor.save(url) }
      Button("Open in Preview") { NodEditor.preview(url) }
      Button("Reveal in Finder") { NodEditor.reveal(url) }
      Divider()
      Button("Ask About This") { actions.attach(url) }
    } else if case .web(let url) = picture.source {
      Button("Copy Image Address") { NodClipboard.copy(url.absoluteString) }
    }
  }
}

/// The pixels, once they are read. Until then its room is kept.
struct NodPictureImage: View {
  let picture: NodPicture
  var store = NodPictureStore.shared
  var isFilling: Bool
  var longestSide: CGFloat = 1_760

  @State private var image: NSImage?

  private var shown: NSImage? {
    if case .web(let url) = picture.source { return store.web[url] }
    return image
  }

  var body: some View {
    Group {
      if let shown {
        if isFilling {
          Color.clear.overlay(alignment: .top) {
            Image(nsImage: shown).resizable().aspectRatio(contentMode: .fill)
          }
          .clipped()
        } else {
          Image(nsImage: shown).resizable()
        }
      } else if case .file = picture.source {
        ZStack {
          NodTokens.Palette.surfaceRaised
          Text("Loading \(picture.name)")
            .font(.system(size: 13)).foregroundStyle(NodStyle.secondary).lineLimit(1)
            .padding(8)
        }
      } else {
        NodPicturePlaceholder(picture: picture, store: store, isSmall: true)
      }
    }
    .task(id: picture) {
      if case .file(let path) = picture.source {
        image = await store.file(path, longestSide: longestSide)
      }
    }
  }
}

/// A picture that is not there, or that nobody has asked for yet.
struct NodPicturePlaceholder: View {
  let picture: NodPicture
  let store: NodPictureStore
  var isSmall = false

  @Environment(\.nodContentActions) private var actions

  var body: some View {
    VStack(spacing: 8) {
      switch picture.source {
      case .web(let url): web(url)
      case .outside(let path):
        Image(systemName: "lock")
        Text("\(picture.name) is outside the project")
        Button("Open") {
          actions.openLink(URL(fileURLWithPath: path).absoluteString)
        }
      case .missing(let path), .file(let path):
        Image(systemName: "exclamationmark.triangle")
        Text("Cannot find \(Text(path).font(.system(size: 13, design: .monospaced)))")
        Button("Look for it") { actions.links.show(.search(picture.name)) }
      }
    }
    .buttonStyle(NodLinkButtonStyle())
    .font(.system(size: 13))
    .multilineTextAlignment(.center)
    .foregroundStyle(NodStyle.secondary)
    .padding(12)
    .frame(maxWidth: isSmall ? .infinity : 276)
    .frame(height: isSmall ? nil : 170)
    .frame(maxHeight: isSmall ? .infinity : nil)
    .background(
      RoundedRectangle(cornerRadius: NodTokens.Radius.button)
        .fill(NodTokens.Palette.surfaceRaised)
    )
    .help(picture.alt)
  }

  @ViewBuilder
  private func web(_ url: URL) -> some View {
    let host = url.host() ?? "the web"
    if store.loading.contains(url) {
      ProgressView().controlSize(.small)
      Text("Loading \(picture.name)")
    } else {
      Image(systemName: "globe")
      Text(store.failed.contains(url) ? "Could not load it from \(host)" : "Image from \(host)")
      HStack(spacing: 14) {
        Button(store.failed.contains(url) ? "Try again" : "Load once") {
          Task { await store.load(url) }
        }
        if !isSmall {
          Button("Always from this site") {
            store.allow(url)
            Task { await store.load(url) }
          }
        }
      }
      .task { if store.isAllowed(url) { await store.load(url) } }
    }
  }
}
