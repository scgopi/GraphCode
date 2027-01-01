import SwiftUI

/// The pieces that every part of the sidebar is made of.
enum SidebarStyle {
  typealias Colors = NodTokens.Sidebar

  static let inset: CGFloat = 12
  /// From the edge of the sidebar to its text.
  static let textInset: CGFloat = 21
  static let rowInset: CGFloat = 9
  static let narrowBelow: CGFloat = 340
  static let text = NodTokens.TextStyle(size: 13, lineHeight: 20)
  static let twoLines = NodTokens.TextStyle(size: 13, lineHeight: 18)
}

struct SidebarDot: View {
  let tone: LoopTopBarContent.Tone

  var body: some View {
    Group {
      if tone == .quiet {
        Circle().strokeBorder(NodTokens.Sidebar.emptyDot, lineWidth: 1.5)
      } else {
        Circle().fill(tone.dot)
      }
    }
    .frame(width: 7, height: 7)
  }
}

struct SidebarDivider: View {
  var body: some View {
    Rectangle().fill(NodTokens.Sidebar.divider).frame(height: 1).padding(.top, 8)
  }
}

/// The name of a part, a count behind it, and what can be done with it.
struct SidebarHeading<Trailing: View>: View {
  let title: String
  var count: String?
  var bottom: CGFloat = 4
  var fold: (isFolded: Bool, toggle: () -> Void)?
  @ViewBuilder var trailing: Trailing

  var body: some View {
    HStack(spacing: 8) {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Text(verbatim: title).font(.system(size: 13, weight: .semibold))
          .foregroundStyle(NodStyle.ink)
        if let count {
          Text(verbatim: count).font(.system(size: 12)).foregroundStyle(NodStyle.secondary)
        }
      }
      .lineLimit(1)
      .accessibilityElement(children: .combine)
      .accessibilityAddTraits(.isHeader)
      Spacer(minLength: 0)
      trailing
      if let fold {
        SidebarIconButton(
          symbol: fold.isFolded ? "chevron.down" : "chevron.up",
          label: fold.isFolded ? "Unfold \(title)" : "Fold \(title)", action: fold.toggle)
      }
    }
    .frame(minHeight: 28)
    .padding(EdgeInsets(top: 8, leading: SidebarStyle.textInset, bottom: bottom, trailing: 6))
  }
}

extension SidebarHeading where Trailing == EmptyView {
  init(title: String, count: String? = nil, fold: (isFolded: Bool, toggle: () -> Void)? = nil) {
    self.init(title: title, count: count, fold: fold) { EmptyView() }
  }
}

struct SidebarIconButton: View {
  let symbol: String
  let label: String
  let action: () -> Void

  var body: some View {
    Button(action: action) { SidebarIcon(symbol: symbol) }
      .buttonStyle(.plain)
      .help(label)
      .accessibilityLabel(label)
  }
}

struct SidebarIcon: View {
  let symbol: String
  @State private var isHovering = false

  var body: some View {
    Image(systemName: symbol)
      .font(.system(size: 11, weight: .medium))
      .foregroundStyle(isHovering ? NodStyle.ink : NodStyle.secondary)
      .frame(width: 28, height: 28)
      .contentShape(Rectangle())
      .onHover { isHovering = $0 }
  }
}

/// 26 high, as the buttons of a message and of the mail's own line.
struct SidebarButtonStyle: ButtonStyle {
  enum Look { case bare, quiet, filled }
  var look: Look = .bare

  @Environment(\.isEnabled) private var isEnabled

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(.system(size: 12.5, weight: look == .filled ? .semibold : .regular))
      .foregroundStyle(ink)
      .lineLimit(1)
      .padding(.horizontal, 10)
      .frame(height: 26)
      .background(RoundedRectangle(cornerRadius: 7).fill(ground))
      .opacity(configuration.isPressed ? 0.7 : 1)
      .contentShape(Rectangle())
  }

  private var ink: Color {
    switch look {
    case .bare: NodStyle.secondary
    case .quiet: NodStyle.ink
    case .filled: isEnabled ? NodTokens.Palette.actionOnFill : NodStyle.muted
    }
  }

  private var ground: Color {
    switch look {
    case .bare: .clear
    case .quiet: NodTokens.Sidebar.button
    case .filled: isEnabled ? NodStyle.action : NodTokens.Palette.surfaceControl
    }
  }
}
