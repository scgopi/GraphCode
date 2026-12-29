import AppKit
import SwiftUI

struct NodPictureChoice: Hashable {
  var pictures: [NodPicture]
  var index: Int

  init(_ pictures: [NodPicture], at index: Int) {
    self.pictures = pictures
    self.index = index
  }

  func hash(into hasher: inout Hasher) { hasher.combine(index) }
}

/// One picture over the whole pane, with a way to point at a part of it.
struct NodPictureViewer: View {
  let pictures: [NodPicture]
  @State var index: Int
  /// A marked area, cut out, and what the person asks about it.
  let onAsk: (NSImage, String) -> Void
  let onClose: () -> Void

  @State private var isMarking = false
  @State private var area: CGRect?
  @State private var question = ""
  @State private var frame = CGSize.zero
  @FocusState private var isAsking: Bool

  private var picture: NodPicture { pictures[index] }
  private var url: URL? {
    if case .file(let path) = picture.source { return URL(fileURLWithPath: path) }
    return nil
  }

  private var size: CGSize? {
    if case .web(let url) = picture.source { return NodPictureStore.shared.web[url]?.size }
    return picture.points
  }

  var body: some View {
    VStack(spacing: 0) {
      bar
      Rectangle().fill(NodStyle.hairline).frame(height: 1)
      GeometryReader { pane in
        if let size {
          let shown = Self.fit(size, in: pane.size)
          NodPictureImage(picture: picture, isFilling: false, longestSide: 4_096)
            .frame(width: shown.width, height: shown.height)
            .clipShape(RoundedRectangle(cornerRadius: NodTokens.Radius.button))
            .overlay(alignment: .topLeading) { mark(in: shown) }
            .contentShape(Rectangle())
            .gesture(isMarking ? drag(in: shown) : nil)
            .pointerStyle(isMarking ? .rectSelection : nil)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: shown, initial: true) { frame = shown }
        } else {
          NodPicturePlaceholder(picture: picture, store: .shared)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
      }
    }
    .background(NodStyle.paneBackground)
    .background { keys }
    .onExitCommand(perform: escape)
  }

  static func fit(_ size: CGSize, in pane: CGSize) -> CGSize {
    let room = CGSize(width: max(pane.width - 48, 1), height: max(pane.height - 48, 1))
    let scale = min(room.width / size.width, room.height / size.height, 1)
    return CGSize(width: size.width * scale, height: size.height * scale)
  }

  private var bar: some View {
    HStack(spacing: 8) {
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
      Text(picture.alt.isEmpty ? picture.name : picture.alt)
        .font(.nod(size: 13, weight: .semibold))
        .foregroundStyle(NodStyle.ink)
        .lineLimit(1)
        .padding(.leading, 8)
      Spacer(minLength: 8)
      if pictures.count > 1 {
        Text("\(index + 1) of \(pictures.count)")
          .font(NodTokens.Typography.hint.scaledFont).foregroundStyle(NodStyle.secondary)
        step(-1, "chevron.left", "Previous image")
        step(1, "chevron.right", "Next image")
      }
      if let url {
        NodToolButton(title: isMarking ? "Stop marking" : "Mark an area", symbol: "scribble") {
          isMarking.toggle()
          if !isMarking { area = nil }
        }
        NodToolButton(title: "Copy", symbol: "doc.on.doc") { NodEditor.copyPicture(url) }
        NodToolButton(title: "Save", symbol: "square.and.arrow.down") { NodEditor.save(url) }
      }
      if let size, size.width > 0 {
        Text("\(Int((frame.width / size.width * 100).rounded()))%")
          .font(NodTokens.Typography.hint.scaledFont).foregroundStyle(NodStyle.secondary)
      }
      Text("Esc closes").font(NodTokens.Typography.hint.scaledFont).foregroundStyle(NodStyle.muted)
        .padding(.leading, 4)
    }
    .lineLimit(1)
    .padding(.horizontal, 24)
    .frame(height: 48)
  }

  private func step(_ offset: Int, _ symbol: String, _ name: String) -> some View {
    Button {
      move(offset)
    } label: {
      Image(systemName: symbol).font(.nod(size: 11)).frame(width: 28, height: 26)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .foregroundStyle(NodStyle.secondary)
    .disabled(!pictures.indices.contains(index + offset))
    .accessibilityLabel(name)
  }

  private func move(_ offset: Int) {
    guard pictures.indices.contains(index + offset) else { return }
    index += offset
    area = nil
  }

  private var keys: some View {
    Group {
      Button("Previous") { move(-1) }.keyboardShortcut(.leftArrow, modifiers: [])
      Button("Next") { move(1) }.keyboardShortcut(.rightArrow, modifiers: [])
      Button("Close", action: escape).keyboardShortcut(.escape, modifiers: [])
    }
    .disabled(isAsking)
    .opacity(0)
    .accessibilityHidden(true)
  }

  private func escape() {
    if area != nil || isMarking {
      area = nil
      isMarking = false
    } else {
      onClose()
    }
  }

  // MARK: Marking

  private func drag(in shown: CGSize) -> some Gesture {
    DragGesture(minimumDistance: 4)
      .onChanged { area = Self.area(from: $0.startLocation, to: $0.location, in: shown) }
      .onEnded { _ in isAsking = area != nil }
  }

  static func area(from start: CGPoint, to end: CGPoint, in shown: CGSize) -> CGRect {
    CGRect(
      x: min(start.x, end.x), y: min(start.y, end.y), width: abs(end.x - start.x),
      height: abs(end.y - start.y)
    ).intersection(CGRect(origin: .zero, size: shown))
  }

  @ViewBuilder
  private func mark(in shown: CGSize) -> some View {
    if let area, area.width > 4, area.height > 4 {
      RoundedRectangle(cornerRadius: 6)
        .stroke(NodStyle.action, lineWidth: 2)
        .frame(width: area.width, height: area.height)
        .offset(x: area.minX, y: area.minY)
      if !isDragging {
        askBox
          .offset(
            x: min(area.minX, max(shown.width - 380, 0)),
            y: area.maxY + 66 > shown.height ? max(area.minY - 62, 0) : area.maxY + 12)
      }
    }
  }

  private var isDragging: Bool { NSEvent.pressedMouseButtons != 0 && !isAsking }

  private var askBox: some View {
    HStack(spacing: 8) {
      TextField("Ask about this area", text: $question)
        .textFieldStyle(.plain)
        .font(.nod(size: 13))
        .foregroundStyle(NodStyle.ink)
        .focused($isAsking)
        .onSubmit(ask)
      Button("Add to message", action: ask).buttonStyle(NodButtonStyle(weight: .primary))
    }
    .padding(.horizontal, 15)
    .padding(.vertical, 10)
    .frame(width: 380)
    .background(
      RoundedRectangle(cornerRadius: NodTokens.Radius.card).fill(NodTokens.Palette.surfaceMenu)
    )
    .overlay(
      RoundedRectangle(cornerRadius: NodTokens.Radius.card)
        .stroke(NodTokens.Palette.lineStrong, lineWidth: 1)
    )
    .shadow(color: .black.opacity(0.6), radius: 16, y: 12)
  }

  private func ask() {
    guard let area, let url, frame.width > 0,
      let cut = Self.cut(area, of: frame, from: url)
    else { return }
    onAsk(cut, question.trimmingCharacters(in: .whitespacesAndNewlines))
    onClose()
  }

  /// The marked part in the picture's own pixels.
  static func cut(_ area: CGRect, of shown: CGSize, from url: URL) -> NSImage? {
    guard let whole = NodPicture.read(url.path, longestSide: 8_192), shown.width > 0 else {
      return nil
    }
    let scale = CGFloat(whole.width) / shown.width
    let pixels = CGRect(
      x: area.minX * scale, y: area.minY * scale, width: area.width * scale,
      height: area.height * scale
    ).integral
    return whole.cropping(to: pixels).map {
      NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height))
    }
  }
}
