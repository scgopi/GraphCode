import ComposableArchitecture
import SwiftUI

/// The two tabs of the sidebar, as icons in the title row. They stay there while the sidebar is
/// hidden.
struct SidebarTabsPill: View {
  static let size = CGSize(width: 82, height: 36)
  /// To the button that hides the sidebar.
  static let gap: CGFloat = 8

  let tab: SidebarTab
  /// Something in this tab waits for a person.
  let waiting: Set<SidebarTab>
  let choose: (SidebarTab) -> Void

  var body: some View {
    HStack(spacing: 0) {
      ForEach(SidebarTab.allCases, id: \.self) { each in
        SidebarTabIcon(
          tab: each, isOpen: each == tab, asks: each != tab && waiting.contains(each)
        ) { choose(each) }
      }
    }
    .padding(3)
    .frame(width: Self.size.width, height: Self.size.height)
    .modifier(TitleRowGlass())
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Sidebar")
  }
}

/// Reads the store apart from the window, which a change of these would otherwise draw.
struct AppSidebarTabs: View {
  let store: StoreOf<AppFeature>

  var body: some View {
    SidebarTabsPill(tab: store.sidebar.tab, waiting: store.state.waitingTabs) {
      store.send(.sidebar(.tabTapped($0)))
    }
  }
}

private struct SidebarTabIcon: View {
  let tab: SidebarTab
  let isOpen: Bool
  let asks: Bool
  let action: () -> Void

  @State private var isHovering = false

  var body: some View {
    Button(action: action) {
      Image(systemName: tab.symbol)
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(isOpen ? NodStyle.ink : NodStyle.body)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Capsule().fill(.white.opacity(isOpen ? 0.22 : isHovering ? 0.1 : 0)))
        .overlay(alignment: .topTrailing) {
          if asks {
            Circle().fill(NodStyle.attention).frame(width: 6, height: 6)
              .padding(EdgeInsets(top: 4, leading: 0, bottom: 0, trailing: 5))
          }
        }
        .contentShape(Capsule())
    }
    .buttonStyle(.plain)
    .overlay { if !TitleRowPress.isOff { TitleRowPress(action: action).accessibilityHidden(true) } }
    .focusable(false)
    .onHover { isHovering = $0 }
    .help(tab.title)
    .accessibilityLabel(asks ? "\(tab.title), something needs you" : tab.title)
    .accessibilityAddTraits(isOpen ? .isSelected : [])
  }
}

/// The glass of the title row, and a plain gray before macOS 26.
struct TitleRowGlass: ViewModifier {
  func body(content: Content) -> some View {
    if #available(macOS 26.0, *) {
      content.glassEffect(.regular, in: .capsule)
    } else {
      content.background(Capsule().fill(NodTokens.LeftSidebar.tabOpen))
    }
  }
}
