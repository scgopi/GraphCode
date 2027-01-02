import GraphcodeKit
import SwiftUI

/// The titlebar's centred chip: how many loops want a human, and nothing else.
///
/// It used to carry standing counts of running and idle loops beside this one. They were
/// answers to a question nobody was asking: knowing five loops are running and four are
/// not is not something you act on, and both numbers are already legible from the cards,
/// the sidebar rows and the canvas rail — so the strip that is on screen in every pane
/// spent itself restating them. What is left is the only count that asks for something
/// back, and it is absent whenever the answer is zero.
///
/// The number is the same `AttentionRollup` the rail and the sidebar read; nothing here
/// rolls up twice.
struct NeedsYouChip: View {
  let count: Int
  /// The same verb as the canvas rail's Review button and ⇧⌘R: open the loop waiting
  /// longest, then the next on each press. A count that names loops wanting a human
  /// and does nothing when clicked reads as broken.
  let action: () -> Void

  var body: some View {
    // Its own tint is the container. Every item that holds it hides the glass the system
    // puts behind a toolbar item, or the tint is a band across a gray capsule.
    Button(action: action) {
      HStack(spacing: 5) {
        StateIndicator(state: .awaitingInput, diameter: 6)
        Text("\(count) need you")
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(Self.ink)
      }
      .padding(.horizontal, 10)
      .frame(height: 24)
      .background(Self.tint, in: Capsule())
      .contentShape(Capsule())
    }
    .buttonStyle(.plain)
    .help("Review what needs you (⇧⌘R)")
  }

  private static let tint = Color(red: 1.0, green: 0.624, blue: 0.039).opacity(0.16)
  private static let ink = Color(red: 1.0, green: 0.745, blue: 0.361)  // #ffbe5c
}

/// The middle of the window's title row: the chip while no loop is open. An open loop has it
/// beside its buttons, and then this is empty.
///
/// The *item* is unconditional; its content is not. Dropping the whole item is what put the
/// trailing controls on the left: a principal item is what makes macOS lay the titlebar out as
/// leading / centre / trailing runs at all, and without one every item flows left-to-right from
/// the sidebar toggles. `ToolbarSpacer(.flexible)` was tried in that arrangement and contributed
/// no width — the trailing group has to be measured against something.
struct TitleRowMiddle: ToolbarContent {
  /// How many loops wait, and zero while a loop is open.
  let waiting: Int
  let onReview: () -> Void

  var body: some ToolbarContent {
    if #available(macOS 26.0, *) {
      // Without this the empty item draws a thin line of glass.
      ToolbarItem(placement: .principal) { content }.sharedBackgroundVisibility(.hidden)
    } else {
      ToolbarItem(placement: .principal) { content }
    }
  }

  @ViewBuilder
  private var content: some View {
    if waiting > 0 {
      NeedsYouChip(count: waiting, action: onReview)
    } else {
      Color.clear.frame(width: 1, height: 1)
    }
  }
}

/// The sidebar's part of the title row: its tabs, and the button that hides it. Both stay when it
/// is hidden.
///
/// One item and not two: beside a hidden sidebar macOS keeps only the first, and moves the next
/// into the » menu, where the sidebar could not be brought back from.
struct SidebarTitleRow<Tabs: View>: ViewModifier {
  @Binding var columns: NavigationSplitViewVisibility
  /// The tabs again, for the » menu.
  var choices: [TitleRowMenuEntry.Choice] = []
  @ViewBuilder let tabs: Tabs

  func body(content: Content) -> some View {
    content
      .toolbar(removing: .sidebarToggle)
      .toolbar {
        if #available(macOS 26.0, *) {
          // To the sidebar's right edge. Without a sidebar it would push the loop's name away.
          if columns != .detailOnly {
            ToolbarSpacer(.flexible, placement: .primaryAction)
          }
          ToolbarItem(placement: .primaryAction) { both }.sharedBackgroundVisibility(.hidden)
        } else {
          ToolbarItem(placement: .primaryAction) { both }
        }
      }
  }

  private var both: some View {
    HStack(spacing: SidebarTabsPill.gap) {
      tabs
      if TitleRowProbe.variant == "systemButton" {
        ProbeButton(action: toggle).frame(width: 28, height: 28)
      } else {
        SidebarToggleButton(isHidden: columns == .detailOnly, action: toggle)
      }
    }
    .background {
      TitleRowMenuEntry(
        title: "Sidebar",
        choices: choices + [
          .init(
            title: columns == .detailOnly ? "Show the sidebar" : "Hide the sidebar", action: toggle)
        ])
    }
  }

  private func toggle() {
    withAnimation { columns = columns == .detailOnly ? .all : .detailOnly }
  }
}

private struct SidebarToggleButton: View {
  let isHidden: Bool
  let action: () -> Void

  @State private var isHovering = false

  var body: some View {
    Button(action: action) {
      Image(systemName: "sidebar.left")
        .font(.system(size: 15))
        .foregroundStyle(NodStyle.ink)
        .frame(width: SidebarTabsPill.size.height, height: SidebarTabsPill.size.height)
        .background(Circle().fill(.white.opacity(isHovering ? 0.1 : 0)))
        .contentShape(Circle())
    }
    .buttonStyle(.plain)
    .focusable(false)
    .modifier(TitleRowGlass())
    .onHover { isHovering = $0 }
    .help(isHidden ? "Show the sidebar" : "Hide the sidebar")
    .accessibilityLabel(isHidden ? "Show the sidebar" : "Hide the sidebar")
  }
}

/// The sidebar's bottom-left update banner — quiet standing news that a newer build is
/// waiting, set by the silent launch check (`AppFeature.checkForUpdatesInBackground`).
///
/// Gray and not orange: an update is an offer, nothing waits for a person. A click opens the same
/// offer as the menu's "Check for Updates".
struct SidebarUpdateBanner: View {
  let version: String
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      HStack(spacing: 14) {
        Image(systemName: "arrow.up")
          .font(.system(size: 12, weight: .medium))
          .foregroundStyle(NodStyle.secondary)
          .frame(width: 16)
        VStack(alignment: .leading, spacing: 2) {
          Text("Version \(version)").font(.system(size: 13)).foregroundStyle(NodStyle.body)
          Text("Ready to install").font(.system(size: 12)).foregroundStyle(NodStyle.secondary)
        }
        .lineLimit(1)
        Spacer(minLength: 0)
      }
      .padding(.horizontal, 12)
      .frame(height: 44)
      .background(
        RoundedRectangle(cornerRadius: 8).fill(NodTokens.LeftSidebar.tabs)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .focusable(false)
    .help("Install version \(version)")
  }
}

private struct ProbeButton: NSViewRepresentable {
  let action: () -> Void

  final class Target: NSObject {
    var action: () -> Void = {}
    @objc func press() { action() }
  }

  func makeCoordinator() -> Target { Target() }

  func makeNSView(context: Context) -> NSButton {
    let image = NSImage(systemSymbolName: "sidebar.left", accessibilityDescription: nil) ?? NSImage()
    let button = NSButton(
      image: image, target: context.coordinator, action: #selector(Target.press))
    button.isBordered = false
    return button
  }

  func updateNSView(_ view: NSButton, context: Context) { context.coordinator.action = action }
}
