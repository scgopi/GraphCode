import SwiftUI

/// The 22pt strip over one side of a split: what it is, and whether it has the keyboard.
///
/// Splitting a workspace produced two identical black rectangles, one of them veiled;
/// which was the agent and which was the shell you had opened to poke at something was a
/// thing you remembered rather than a thing you read. The veil says *which* pane is
/// inactive and nothing about what either of them is.
///
/// A lone pane has none: the bar over the loop says what it is.
struct PaneHeaderView: View {
  let title: String
  let isFocused: Bool
  let onClose: () -> Void

  @State private var isHovering = false

  var body: some View {
    HStack(spacing: 6) {
      Circle()
        .fill(isFocused ? NodStyle.ink : NodStyle.muted)
        .frame(width: 5, height: 5)
      Text(title)
        .font(.system(size: 12, weight: isFocused ? .semibold : .regular))
        .foregroundStyle(isFocused ? NodStyle.ink : NodStyle.secondary)
      Spacer(minLength: 6)
      trailing
    }
    .lineLimit(1)
    .padding(.horizontal, 10)
    .frame(height: 22)
    .background(
      isFocused ? NodTokens.Palette.surfaceMenu : NodTokens.Palette.surfaceSidebar
    )
    .contentShape(Rectangle())
    .onHover { isHovering = $0 }
    .accessibilityElement(children: .combine)
    .accessibilityAddTraits(isFocused ? .isSelected : [])
  }

  /// How to get there, traded for an x while the strip is hovered: the same swap the tab
  /// pill makes of its ⌘-number. Without it a split had panes that could only ever be closed
  /// by focus gymnastics, which is the hole #254 was filed through.
  @ViewBuilder
  private var trailing: some View {
    if isHovering {
      Button(action: onClose) {
        Image(systemName: "xmark")
          .font(.system(size: 8, weight: .bold))
          .foregroundStyle(NodStyle.secondary)
      }
      .buttonStyle(.plain)
      .help("Close pane")
    } else if !isFocused {
      Text("⌘] to go here").font(.system(size: 12)).foregroundStyle(NodStyle.muted)
    }
  }
}
