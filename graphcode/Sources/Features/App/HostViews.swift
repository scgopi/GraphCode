import GraphcodeKit
import SwiftUI

/// How a machine that runs its own loops is, in one glyph and one tint.
struct HostAppearance: Equatable {
  let glyph: String
  let tint: Color

  init(_ status: HostStatus, path: String) {
    switch status.state {
    case .connecting:
      glyph = "clock"
      tint = .secondary
    case .connected:
      let isLive = status.isLive(path)
      glyph = isLive ? "network" : "exclamationmark.triangle"
      tint = isLive ? .primary : .orange
    case .away:
      glyph = "network.slash"
      tint = .orange
    case .refused:
      glyph = "exclamationmark.triangle"
      tint = .orange
    }
  }
}

/// Over a project whose machine is not answering: how old what is shown is, and what still
/// works. Draws nothing while the machine tells what happens. Fixed inks on the app's own
/// dark bands, like every bar beside it.
struct HostNotice: View {
  let status: HostStatus?
  let path: String
  /// Changes each time something was asked for that has to wait.
  var heldRequests = 0
  var hasOpenTerminal = false

  @State private var isAnswering = false

  private func details(_ status: HostStatus) -> String {
    let end = Self.end(of: status.state)
    let limits =
      hasOpenTerminal
      ? "Nothing can be created or changed until \(end). The open terminal goes on as long as its "
        + "own connection does."
      : "Nothing can be created, changed or opened in a terminal until \(end)."
    return "These are the last known loops. \(limits) Messages and posts are saved and go out then."
  }

  static func end(of state: HostStatus.State) -> String {
    switch state {
    case .connecting: "the machine answers"
    case .away: "the machine is back"
    case .connected, .refused: "that is solved"
    }
  }

  var body: some View {
    if let status, !status.isLive(path) {
      let look = HostAppearance(status, path: path)
      HStack(alignment: .firstTextBaseline, spacing: 9) {
        Image(systemName: look.glyph)
          .font(.system(size: 12, weight: .semibold))
          .foregroundStyle(look.tint == .orange ? Color.orange : .white.opacity(0.6))
        VStack(alignment: .leading, spacing: 2) {
          Text(status.summary(of: path))
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.white.opacity(0.92))
          Text(details(status))
            .font(.system(size: 11))
            .foregroundStyle(.white.opacity(isAnswering ? 0.95 : 0.6))
        }
        .fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 0)
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 8)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(Theme.windowTone)
      .background(alignment: .bottom) { Rectangle().fill(.white.opacity(0.08)).frame(height: 1) }
      .overlay { Color.orange.opacity(isAnswering ? 0.22 : 0.06).allowsHitTesting(false) }
      .accessibilityElement(children: .combine)
      .onChange(of: heldRequests) { _, count in
        guard count > 0 else { return }
        isAnswering = true
        withAnimation(.easeOut(duration: 1.6)) { isAnswering = false }
      }
    }
  }
}

/// Where a loop's terminal would be while its machine is not answering.
struct HostAwayPane: View {
  let status: HostStatus
  let path: String

  var body: some View {
    VStack(spacing: 10) {
      Image(systemName: HostAppearance(status, path: path).glyph)
        .font(.system(size: 26))
        .foregroundStyle(.white.opacity(0.35))
      Text("The terminal needs \(status.displayName)")
        .font(.system(size: 14, weight: .semibold))
        .foregroundStyle(.white.opacity(0.85))
      Text("It opens here by itself once \(HostNotice.end(of: status.state)).")
        .font(.system(size: 12))
        .foregroundStyle(.white.opacity(0.5))
        .multilineTextAlignment(.center)
        .frame(maxWidth: 360)
    }
    .padding(24)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Theme.canvasTone)
    .accessibilityElement(children: .combine)
  }
}

/// A project a machine runs for this Mac that has no row of its own here.
struct ProjectWithoutRow: View {
  let status: HostStatus
  let path: String
  let onOpen: () -> Void

  static func name(of path: String) -> String {
    RemoteProjectLocation.parse(projectPath: path)?.displayName ?? path
  }

  var body: some View {
    HStack(spacing: 6) {
      SidebarIcon(systemName: HostAppearance(status, path: path).glyph, tint: .secondary)
      Text(Self.name(of: path)).lineLimit(1).foregroundStyle(.secondary)
      Spacer()
      Button("Show", action: onOpen)
        .buttonStyle(.plain)
        .font(.caption.weight(.semibold))
        .foregroundStyle(Color.accentColor)
    }
    .help("Its loops still run there. \(status.summary(of: path))")
  }
}

extension ProjectFeature.State {
  /// Why this loop asks before everything it does: its host has not got the settings yet.
  func strictReason(for node: LoopNode) -> String? {
    node.isResolved ? nil : graph.strictReasons?[node.backend.rawValue]
  }
}

struct StrictNotice: View {
  let reason: String

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 9) {
      Image(systemName: "hand.raised").font(.system(size: 12, weight: .semibold))
      Text(reason).font(.system(size: 11)).fixedSize(horizontal: false, vertical: true)
      Spacer(minLength: 0)
    }
    .foregroundStyle(.white.opacity(0.7))
    .padding(.horizontal, 12)
    .padding(.vertical, 7)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Theme.windowTone)
    .overlay(alignment: .bottom) { Rectangle().fill(.white.opacity(0.08)).frame(height: 1) }
    .accessibilityElement(children: .combine)
  }
}

/// A machine that still has GraphCode's daemon and runs nothing for this Mac any more.
struct HostWithoutProject: View {
  let status: HostStatus

  var body: some View {
    HStack(spacing: 6) {
      SidebarIcon(systemName: "network", tint: .secondary)
      Text(status.displayName).lineLimit(1).foregroundStyle(.secondary)
      Spacer()
      Text("no project").font(.caption2).foregroundStyle(.tertiary)
    }
    .contentShape(Rectangle())
    .help("GraphCode’s daemon is still installed there and runs no project of this Mac.")
  }
}

/// A menu about a project whose machine is away: the same entries, off, under the reason.
/// With no reason it is the menu itself.
struct HostMenu<Content: View>: View {
  let reason: String?
  @ViewBuilder let content: () -> Content

  var body: some View {
    if let reason {
      Section(reason) { content().disabled(true) }
    } else {
      content()
    }
  }
}
