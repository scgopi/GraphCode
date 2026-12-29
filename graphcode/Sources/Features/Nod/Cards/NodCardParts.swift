import SwiftUI

/// The frame of everything that waits for an answer. A lighter edge says that single
/// keys answer it now.
struct NodAskCard<Content: View>: View {
  let label: String
  var isActive = false
  var padding = EdgeInsets(top: 16, leading: 18, bottom: 14, trailing: 18)
  @ViewBuilder let content: Content

  var body: some View {
    VStack(alignment: .leading, spacing: 0) { content }
      .padding(padding)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(
        RoundedRectangle(cornerRadius: NodTokens.Radius.card).fill(NodTokens.Palette.surfaceRaised)
      )
      .clipShape(RoundedRectangle(cornerRadius: NodTokens.Radius.card))
      .overlay(
        RoundedRectangle(cornerRadius: NodTokens.Radius.card)
          .stroke(
            isActive ? NodStyle.typing : NodTokens.Palette.lineStrong, lineWidth: 1)
      )
      .padding(2)
      .accessibilityElement(children: .contain)
      .accessibilityLabel(label)
  }
}

struct NodCardTitle: View {
  let text: String

  var body: some View {
    Text(text)
      .font(NodTokens.Typography.cardQuestion.scaledFont)
      .lineSpacing(NodTokens.Typography.cardQuestion.scaledLineSpacing)
      .foregroundStyle(NodStyle.ink)
      .fixedSize(horizontal: false, vertical: true)
      .textSelection(.enabled)
      .accessibilityAddTraits(.isHeader)
      .padding(.top, 8)
  }
}

struct NodCardWords: View {
  let text: String

  init(_ text: String) { self.text = text }

  var body: some View {
    Text(text)
      .font(.nod(size: 13))
      .lineSpacing(4)
      .foregroundStyle(NodStyle.secondary)
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: NodTokens.Width.paragraph, alignment: .leading)
  }
}

/// A button of a card, with the key that presses it.
struct NodCardButton: View {
  let title: String
  var key = ""
  var weight = NodButtonStyle.Weight.secondary
  var hint = ""
  let action: () -> Void

  @Environment(\.isEnabled) private var isEnabled

  var body: some View {
    Button(action: action) {
      HStack(spacing: 6) {
        Text(title)
          .font(
            .nod(
              size: 13,
              weight: weight == .primary ? .semibold : weight == .secondary ? .medium : .regular))
        if !key.isEmpty {
          Text(key).font(.nod(size: 12)).accessibilityHidden(true)
        }
      }
      .lineLimit(1)
      .fixedSize()
      .foregroundStyle(ink)
      .padding(.horizontal, weight == .primary ? 13 : weight == .secondary ? 12 : 9)
      .frame(minHeight: 30)
      .background(RoundedRectangle(cornerRadius: 6).fill(fill))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(hint)
    .accessibilityHint(hint)
  }

  private var ink: Color {
    guard isEnabled else { return NodStyle.muted }
    switch weight {
    case .primary: return NodTokens.Palette.actionOnFill
    case .secondary: return NodStyle.ink
    case .plain: return NodStyle.secondary
    }
  }

  private var fill: Color {
    guard isEnabled else { return NodTokens.Palette.surfaceControl }
    switch weight {
    case .primary: return NodStyle.action
    case .secondary: return NodTokens.Palette.surfaceControl
    case .plain: return .clear
    }
  }
}

/// The answers of a card, with a quiet word at the end. A narrow card puts that word on its
/// own line, and lets the answers wrap.
struct NodCardFooter<Buttons: View, End: View>: View {
  @ViewBuilder let buttons: Buttons
  @ViewBuilder let end: End

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 8) {
        buttons
        Spacer(minLength: 8)
        end.fixedSize()
      }
      VStack(alignment: .leading, spacing: 6) {
        NodFlowRow(spacing: 8) { buttons }
        HStack(spacing: 8) { end }.padding(.leading, -6)
      }
    }
  }
}

struct NodCardHint: View {
  let text: String
  var lines: Int? = 1

  var body: some View {
    Text(text).font(.nod(size: 12)).foregroundStyle(NodStyle.muted).lineLimit(lines)
  }
}

struct NodCardLink: View {
  let title: String
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      Text(title)
        .font(.nod(size: 12.5, weight: .medium))
        .foregroundStyle(NodStyle.actionInk)
        .padding(.horizontal, 6)
        .frame(minHeight: 24)
        .contentShape(Rectangle())
        .modifier(NodBareWords())
    }
    .buttonStyle(.plain)
  }
}

/// What an answered card leaves behind: one quiet line.
struct NodSettledLine: View {
  let symbol: String
  let words: Text

  init(_ symbol: String, _ words: Text) {
    self.symbol = symbol
    self.words = words
  }

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 9) {
      Image(systemName: symbol).font(.nod(size: 10, weight: .semibold)).frame(width: 14)
        .accessibilityHidden(true)
      words
        .lineSpacing(NodTokens.Typography.activity.scaledLineSpacing)
        .fixedSize(horizontal: false, vertical: true)
      Spacer(minLength: 0)
    }
    .font(NodTokens.Typography.activity.scaledFont)
    .foregroundStyle(NodStyle.secondary)
    .frame(minHeight: 22)
  }
}

extension Text {
  @MainActor static func nodCode(_ text: String) -> Text {
    Text(text).font(.nod(size: 12.5, design: .monospaced))
  }
}

/// A field to write in inside a card.
struct NodCardField: View {
  let placeholder: String
  @Binding var text: String
  let onSubmit: () -> Void
  let onCancel: () -> Void

  @FocusState private var isFocused: Bool

  var body: some View {
    TextField(placeholder, text: $text, axis: .vertical)
      .textFieldStyle(.plain)
      .font(.nod(size: 14))
      .lineLimit(1...8)
      .foregroundStyle(NodStyle.ink)
      .focused($isFocused)
      .onSubmit(onSubmit)
      .onExitCommand(perform: onCancel)
      .padding(.horizontal, 12)
      .padding(.vertical, 10)
      .background(RoundedRectangle(cornerRadius: 8).fill(NodTokens.Palette.surfaceGround))
      .onAppear { isFocused = true }
  }
}

/// Content wider than its card scrolls sideways, and leaves up and down to the chat.
struct NodSideways<Content: View>: NSViewRepresentable {
  @ViewBuilder let content: (_ width: CGFloat) -> Content

  func makeNSView(context: Context) -> NodSidewaysScrollView {
    let scroll = NodSidewaysScrollView()
    let host = NSHostingView(rootView: AnyView(EmptyView()))
    host.sizingOptions = []
    scroll.documentView = host
    return scroll
  }

  func updateNSView(_ scroll: NodSidewaysScrollView, context: Context) {
    guard let host = scroll.documentView as? NSHostingView<AnyView> else { return }
    let size = size(max(scroll.bounds.width, 1))
    host.rootView = view(max(scroll.bounds.width, 1))
    if host.frame.size != size { host.setFrameSize(size) }
  }

  func sizeThatFits(_ proposal: ProposedViewSize, nsView: NodSidewaysScrollView, context: Context)
    -> CGSize?
  {
    var width: CGFloat = 400
    if let proposed = proposal.width, proposed.isFinite, proposed > 0 { width = proposed }
    let size = size(width)
    if let host = nsView.documentView as? NSHostingView<AnyView> {
      host.rootView = view(width)
      if host.frame.size != size { host.setFrameSize(size) }
    }
    return CGSize(width: width, height: size.height)
  }

  private func view(_ width: CGFloat) -> AnyView {
    AnyView(content(width).environment(\.colorScheme, .dark))
  }

  private func size(_ width: CGFloat) -> CGSize {
    let fitting = NSHostingView(rootView: view(width)).fittingSize
    return CGSize(width: max(ceil(fitting.width), width), height: ceil(fitting.height))
  }
}
