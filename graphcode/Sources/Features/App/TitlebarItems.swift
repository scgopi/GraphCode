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

/// The sidebar's bottom-left update banner — quiet standing news that a newer build is
/// waiting, set by the silent launch check (`AppFeature.checkForUpdatesInBackground`).
///
/// Accent blue, not amber: an update is an offer, not something that needs a human the
/// way the attention surfaces do. Clicking it opens the same offer alert the menu's
/// "Check for Updates" raises on success — Install / Release Notes / Later.
struct SidebarUpdateBanner: View {
  let version: String
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      HStack(spacing: 8) {
        Image(systemName: "arrow.down.circle.fill")
          .font(.system(size: 14))
          .foregroundStyle(Self.accent)
        VStack(alignment: .leading, spacing: 1) {
          Text("Update available")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.white.opacity(0.92))
          Text("\(version) · click to install")
            .font(.system(size: 10.5))
            .foregroundStyle(.white.opacity(0.55))
            .lineLimit(1)
        }
        Spacer(minLength: 0)
      }
      .padding(.vertical, 7)
      .padding(.horizontal, 10)
      .frame(maxWidth: .infinity, alignment: .leading)
      // Two layers, and the opaque one is load-bearing. A 12% tint over the sidebar's own
      // translucency let whatever sat behind the window read straight through the banner,
      // and 10.5pt secondary text over a moving background is text nobody can read. The
      // tint keeps its accent; `surface` is what stops the room showing through it.
      .background(Self.accent.opacity(0.16), in: RoundedRectangle(cornerRadius: 8))
      .background(Self.surface, in: RoundedRectangle(cornerRadius: 8))
      .overlay {
        RoundedRectangle(cornerRadius: 8).stroke(Self.accent.opacity(0.45), lineWidth: 1)
      }
    }
    .buttonStyle(.plain)
    .help("A newer version of GraphCode is available — click to install")
  }

  private static let accent = Color(red: 0.039, green: 0.518, blue: 1.0)  // #0A84FF
  /// Fully opaque, and a shade lighter than the sidebar it sits on so the banner still
  /// reads as a raised control rather than a painted-over rectangle.
  private static let surface = Color(red: 0.145, green: 0.149, blue: 0.161)
}
