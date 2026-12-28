import SwiftUI

/// What a reply's blocks can ask of the pane around them.
@MainActor
struct NodContentActions {
  var links = NodLinkHandler()
  var openWide: (NodTable) -> Void = { _ in }
  var addToMessage: (String) -> Void = { _ in }
  var showPicture: (NodPicture, [NodPicture]) -> Void = { _, _ in }
  var attach: (URL) -> Void = { _ in }

  func openLink(_ address: String) { links.open(address) }
}

private struct NodContentActionsKey: @preconcurrency EnvironmentKey {
  @MainActor static let defaultValue = NodContentActions()
}

private struct NodMarkdownStyleKey: EnvironmentKey {
  static let defaultValue = NodMarkdownStyle()
}

extension EnvironmentValues {
  @MainActor var nodContentActions: NodContentActions {
    get { self[NodContentActionsKey.self] }
    set { self[NodContentActionsKey.self] = newValue }
  }

  var nodMarkdownStyle: NodMarkdownStyle {
    get { self[NodMarkdownStyleKey.self] }
    set { self[NodMarkdownStyleKey.self] = newValue }
  }
}

/// A small word-and-icon button, quiet until the pointer is on it.
struct NodToolButton: View {
  let title: String
  let symbol: String
  let action: () -> Void

  @State private var isHovering = false

  var body: some View {
    Button(action: action) {
      HStack(spacing: 6) {
        Image(systemName: symbol).font(.nod(size: 11))
        Text(title)
      }
      .font(NodTokens.Typography.hint.scaledFont)
      .foregroundStyle(isHovering ? NodStyle.ink : NodStyle.secondary)
      .padding(.horizontal, 6)
      .frame(minHeight: 24)
      .background(
        RoundedRectangle(cornerRadius: 6)
          .fill(isHovering ? NodTokens.Palette.surfaceMenu : .clear)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { isHovering = $0 }
  }
}

struct NodIconLabel: View {
  let symbol: String
  var isLit = false

  var body: some View {
    Image(systemName: symbol)
      .font(.nod(size: 12))
      .foregroundStyle(isLit ? NodStyle.ink : NodStyle.secondary)
      .frame(width: 28, height: 24)
      .background(
        RoundedRectangle(cornerRadius: 6).fill(isLit ? NodTokens.Palette.surfaceSelected : .clear)
      )
      .contentShape(Rectangle())
  }
}

/// An icon alone. Its name shows when the pointer rests on it.
struct NodIconButton: View {
  let name: String
  let symbol: String
  var help: String?
  let action: () -> Void

  @State private var isHovering = false

  var body: some View {
    Button(action: action) { NodIconLabel(symbol: symbol, isLit: isHovering) }
      .buttonStyle(.plain)
      .onHover { isHovering = $0 }
      .help(help ?? name)
      .accessibilityLabel(name)
  }
}

/// The copy icon, which turns into a check mark for a moment.
struct NodCopyIcon: View {
  let copy: () -> Void

  @State private var isCopied = false

  var body: some View {
    NodIconButton(
      name: isCopied ? "Copied" : "Copy", symbol: isCopied ? "checkmark" : "square.on.square"
    ) {
      copy()
      isCopied = true
      Task {
        try? await Task.sleep(for: .seconds(1.5))
        isCopied = false
      }
    }
  }
}

/// Copy, which says so for a moment once it has.
struct NodCopyButton: View {
  var title = "Copy"
  let text: () -> String

  @State private var isCopied = false

  var body: some View {
    NodToolButton(
      title: isCopied ? "Copied" : title, symbol: isCopied ? "checkmark" : "doc.on.doc"
    ) {
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(text(), forType: .string)
      isCopied = true
      Task {
        try? await Task.sleep(for: .seconds(1.5))
        isCopied = false
      }
    }
    .accessibilityLabel(title)
  }
}

struct NodCodeBlockView: View {
  let code: NodCodeBlock
  @Binding var isWrapped: Bool

  @State private var width: CGFloat = 0

  @Environment(\.nodContentActions) private var actions

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 4) {
        Text(code.title)
          .font(NodTokens.Typography.hint.scaledFont)
          .foregroundStyle(NodStyle.muted)
          .lineLimit(1)
        Spacer(minLength: 8)
        if code.isOpen {
          Text("Writing")
            .font(NodTokens.Typography.hint.scaledFont)
            .foregroundStyle(NodStyle.muted)
            .padding(.horizontal, 6)
            .frame(minHeight: 24)
        } else {
          if isTooWide || isWrapped {
            NodIconButton(
              name: isWrapped ? "Do not wrap" : "Wrap lines", symbol: "arrow.turn.down.left"
            ) { isWrapped.toggle() }
          }
          NodCopyIcon { NodClipboard.copy(code.source) }
        }
      }
      .padding(.leading, 16)
      .padding(.trailing, 10)
      .padding(.top, 8)
      .padding(.bottom, 4)

      NodCodeText(text: code.text, isWrapped: isWrapped, links: actions.links)
        .padding(.top, 2)
        .padding(.bottom, 14)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(NodTokens.Palette.surfaceRaised)
    .clipShape(RoundedRectangle(cornerRadius: NodTokens.Radius.panel))
    .onGeometryChange(for: CGFloat.self) {
      $0.size.width
    } action: {
      width = $0
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel("\(code.title) code")
  }

  private var isTooWide: Bool {
    width > 0 && NodCodeText.naturalWidth(of: code.text) > width - 2 * NodCodeText.margin
  }
}

/// Code at its own width: it scrolls sideways by itself unless its lines are wrapped.
struct NodCodeText: NSViewRepresentable {
  static let margin: CGFloat = 16

  let text: NSAttributedString
  var isWrapped = false
  var links = NodLinkHandler()

  static func naturalWidth(of text: NSAttributedString) -> CGFloat {
    NodTextLayout(text, width: 100_000).size.width
  }

  func makeNSView(context: Context) -> NodSidewaysScrollView {
    let scroll = NodSidewaysScrollView()
    let view = NodTextView.make()
    view.textContainerInset = NSSize(width: Self.margin, height: 0)
    scroll.documentView = view
    return scroll
  }

  func updateNSView(_ scroll: NodSidewaysScrollView, context: Context) {
    guard let view = scroll.documentView as? NodTextView else { return }
    view.set(text)
    view.marks = context.environment.nodMarks
    view.links = links
    scroll.isWrapped = isWrapped
    scroll.fit()
  }

  func sizeThatFits(_ proposal: ProposedViewSize, nsView: NodSidewaysScrollView, context: Context)
    -> CGSize?
  {
    let width = proposal.width.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 400
    let inner = isWrapped ? width - 2 * Self.margin : 100_000
    return CGSize(width: width, height: NodTextLayout(text, width: inner).size.height)
  }
}

/// Scrolls only sideways, and hands every up or down movement to the page it is in.
final class NodSidewaysScrollView: NSScrollView {
  var isWrapped = false

  override init(frame: NSRect) {
    super.init(frame: frame)
    drawsBackground = false
    hasHorizontalScroller = true
    hasVerticalScroller = false
    autohidesScrollers = true
    scrollerStyle = .overlay
    horizontalScrollElasticity = .none
    verticalScrollElasticity = .none
  }

  required init?(coder: NSCoder) { nil }

  func fit() {
    guard let view = documentView as? NodTextView, let container = view.textContainer else {
      return
    }
    let inset = 2 * view.textContainerInset.width
    container.widthTracksTextView = false
    container.size = NSSize(
      width: isWrapped ? max(bounds.width - inset, 1) : 100_000,
      height: CGFloat.greatestFiniteMagnitude)
    guard let manager = view.layoutManager else { return }
    manager.ensureLayout(for: container)
    let used = manager.usedRect(for: container)
    let size = NSSize(
      width: isWrapped ? bounds.width : max(ceil(used.width) + inset, bounds.width),
      height: max(ceil(used.maxY), bounds.height))
    if view.frame.size != size { view.setFrameSize(size) }
  }

  override func layout() {
    super.layout()
    if documentView is NodTextView { fit() }
  }

  override func scrollWheel(with event: NSEvent) {
    if abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY),
      (documentView?.frame.width ?? 0) > bounds.width
    {
      super.scrollWheel(with: event)
    } else {
      nextResponder?.scrollWheel(with: event)
    }
  }
}
