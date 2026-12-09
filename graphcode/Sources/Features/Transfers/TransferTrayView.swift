import ComposableArchitecture
import SwiftUI

/// The bottom-of-window tray: one row per transfer, newest last. Takes no space at all
/// while nothing is moving.
struct TransferTrayView: View {
  let store: StoreOf<TransferTrayFeature>

  var body: some View {
    if !store.transfers.isEmpty {
      VStack(spacing: 0) {
        Divider()
        VStack(spacing: 6) {
          ForEach(store.transfers) { transfer in
            TransferRow(
              transfer: transfer,
              onCancel: { store.send(.cancelTapped(transfer.id)) },
              onRetry: { store.send(.retryTapped(transfer.id)) },
              onDismiss: { store.send(.dismissTapped(transfer.id)) },
              onOpen: { store.send(.successTapped(transfer.id)) })
          }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
      }
      .background(.bar)
      .transition(.move(edge: .bottom).combined(with: .opacity))
    }
  }
}

struct TransferRow: View {
  let transfer: TransferTrayFeature.Transfer
  var onCancel: () -> Void = {}
  var onRetry: () -> Void = {}
  var onDismiss: () -> Void = {}
  var onOpen: () -> Void = {}

  var body: some View {
    HStack(spacing: 10) {
      statusIcon
        .frame(width: 18)
      VStack(alignment: .leading, spacing: 3) {
        HStack(alignment: .firstTextBaseline) {
          Text(transfer.title)
            .font(.callout.weight(.medium))
            .lineLimit(1)
            .truncationMode(.middle)
          Spacer(minLength: 8)
          if case .running = transfer.phase {
            Text(transfer.detail)
              .font(.caption.monospacedDigit())
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
        }
        if case .running = transfer.phase {
          if let fraction = transfer.fraction {
            ProgressView(value: fraction).progressViewStyle(.linear).controlSize(.small)
          } else {
            ProgressView().progressViewStyle(.linear).controlSize(.small)
          }
        } else {
          Text(transfer.detail)
            .font(.caption)
            .foregroundStyle(detailStyle)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      actions
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 7)
    .background(
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .fill(Color(nsColor: .controlBackgroundColor).opacity(0.7))
    )
    .overlay(
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .strokeBorder(borderColor, lineWidth: 1)
    )
    .contentShape(Rectangle())
    .onTapGesture { if transfer.phase.isSuccess { onOpen() } }
    .help(transfer.phase.isSuccess ? "Show on the canvas" : "")
  }

  @ViewBuilder
  private var statusIcon: some View {
    switch transfer.phase {
    case .running:
      Image(systemName: transfer.job.verb.symbol).foregroundStyle(.secondary)
    case .succeeded:
      Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
    case .failed:
      Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
    }
  }

  @ViewBuilder
  private var actions: some View {
    switch transfer.phase {
    case .running:
      Button(action: onCancel) {
        Image(systemName: "xmark.circle.fill")
      }
      .buttonStyle(.borderless)
      .foregroundStyle(.secondary)
      .disabled(!transfer.isCancellable)
      .help("Cancel")
    case .succeeded(let outcome):
      HStack(spacing: 6) {
        if case .landed = outcome {
          Button("Show", action: onOpen).controlSize(.small)
        }
        Button(action: onDismiss) {
          Image(systemName: "xmark")
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.tertiary)
        .help("Dismiss")
      }
    case .failed:
      HStack(spacing: 6) {
        Button("Retry", action: onRetry).controlSize(.small)
        Button(action: onDismiss) {
          Image(systemName: "xmark")
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.tertiary)
        .help("Dismiss")
      }
    }
  }

  private var detailStyle: AnyShapeStyle {
    switch transfer.phase {
    case .failed: AnyShapeStyle(Color.orange)
    case .succeeded: AnyShapeStyle(Color.green)
    case .running: AnyShapeStyle(.secondary)
    }
  }

  private var borderColor: Color {
    switch transfer.phase {
    case .failed: .orange.opacity(0.45)
    case .succeeded: .green.opacity(0.35)
    case .running: Color.primary.opacity(0.08)
    }
  }
}

extension TransferJob.Verb {
  var symbol: String {
    switch self {
    case .copy: "doc.on.doc"
    case .export: "square.and.arrow.up"
    case .paste: "doc.on.clipboard"
    case .importBundle: "square.and.arrow.down"
    case .move: "arrow.right.doc.on.clipboard"
    }
  }
}
