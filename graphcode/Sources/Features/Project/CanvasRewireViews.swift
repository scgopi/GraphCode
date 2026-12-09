import GraphcodeKit
import SwiftUI

/// An edge's arrowhead in flight: the loop it arrives at is being carried to a new
/// parent. Drawn from the pointer to the child, the shape the re-wired edge will have,
/// with the card under the pointer outlined and a caption saying what letting go does.
struct EdgeRewirePreview: View {
  let child: CGPoint
  let pointer: CGPoint
  /// The card under the pointer, if any.
  let target: CGRect?
  let caption: String
  let isRefused: Bool

  private var tint: Color { isRefused ? Self.refusedTint : .accentColor }

  var body: some View {
    ZStack {
      Path { path in
        path.move(to: pointer)
        let bend = max(abs(child.x - pointer.x) / 2, 40)
        path.addCurve(
          to: child,
          control1: CGPoint(x: pointer.x + bend, y: pointer.y),
          control2: CGPoint(x: child.x - bend, y: child.y))
      }
      .stroke(tint, style: StrokeStyle(lineWidth: 2, dash: [5, 4]))
      if let target {
        RoundedRectangle(cornerRadius: 12)
          .stroke(tint, lineWidth: 2)
          .frame(width: target.width + 8, height: target.height + 8)
          .position(x: target.midX, y: target.midY)
      }
      Circle()
        .fill(tint)
        .frame(width: 10, height: 10)
        .position(pointer)
      Text(caption)
        .font(.caption.weight(.medium))
        .foregroundStyle(.white)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Capsule().fill(tint.opacity(0.9)))
        .fixedSize()
        .position(x: pointer.x, y: pointer.y - 22)
    }
    .allowsHitTesting(false)
  }

  static let refusedTint = Color(red: 1.0, green: 0.42, blue: 0.38)
}

/// Marks every card of a cut subtree until it is pasted or the cut is cancelled.
struct CutBadge: View {
  var body: some View {
    Label("Cut", systemImage: "scissors")
      .font(.caption2.weight(.semibold))
      .foregroundStyle(.white)
      .padding(.horizontal, 6)
      .padding(.vertical, 2)
      .background(Capsule().fill(Color.orange.opacity(0.85)))
      .fixedSize()
  }
}

extension View {
  /// Translucent with a Cut badge while `isCut`.
  func cutAppearance(_ isCut: Bool) -> some View {
    opacity(isCut ? 0.4 : 1)
      .overlay(alignment: .topTrailing) {
        if isCut { CutBadge().offset(x: 6, y: -8) }
      }
  }
}

/// The strip above the canvas while a loop is cut, or after a move was refused or
/// finished. Cancel Cut answers Escape, so it works without the canvas holding focus.
struct CanvasRewireBar: View {
  let cutTitle: String?
  let notice: ProjectFeature.RewireNotice?
  let onCancelCut: () -> Void
  let onDismissNotice: () -> Void

  var body: some View {
    VStack(spacing: 0) {
      if let cutTitle {
        HStack(spacing: 8) {
          Image(systemName: "scissors")
          Text("Cut “\(cutTitle)” — Paste Loops Here on a card to move it there.")
            .lineLimit(1)
          Spacer()
          Button("Cancel Cut", action: onCancelCut)
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.18))
      }
      if let notice {
        HStack(spacing: 8) {
          Image(systemName: notice.isRefusal ? "exclamationmark.triangle.fill" : "checkmark.circle")
            .foregroundStyle(notice.isRefusal ? EdgeRewirePreview.refusedTint : .secondary)
          Text(notice.text).lineLimit(2)
          Spacer()
          Button("Dismiss", action: onDismissNotice).buttonStyle(.borderless)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(
          notice.isRefusal ? EdgeRewirePreview.refusedTint.opacity(0.15) : Color.white.opacity(0.06))
      }
    }
    .font(.caption)
  }
}
