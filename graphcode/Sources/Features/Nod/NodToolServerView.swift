import Foundation
import GraphcodeKit
import SwiftUI

extension NodTranscript {
  mutating func replaceToolServers(_ servers: [NodToolServer]) {
    let turn = currentTurn?.number ?? turns.last?.number
    for server in servers where server.state == .signedIn || server.isOnlyALine {
      if let turn, server.state == .signedIn || !hasLine(for: server) {
        append(.serverLine(ServerLine(seq: lastSeq, server: server)), toTurn: turn)
      }
    }
    if toolServers.first?.id != servers.first?.id { toolServersAt = lastAt }
    toolServers = servers
  }

  private func hasLine(for server: NodToolServer) -> Bool {
    turns.contains { turn in
      turn.items.contains {
        if case .serverLine(let line) = $0 {
          return line.server.id == server.id
        } else {
          return false
        }
      }
    }
  }

  /// One at a time: the next one follows when this one is done or put away.
  var shownToolServer: NodToolServer? {
    toolServers.first { $0.state != .signedIn && !$0.isOnlyALine }
  }
}

extension NodToolServer {
  var isOnlyALine: Bool { isLineOnly == true && state != .connecting }

  private var shortName: String { name ?? "a tool server" }

  /// The first step finds out where the page is, and a second one opens it.
  var isStrange: Bool { from != "settings" }

  var line: String {
    if state == .signedIn { return "Signed in to \(shortName). Nod can use its tools now." }
    return name.map { "\($0) needs a sign-in, so Nod works without its tools." }
      ?? "A tool server needs a sign-in, so Nod works without its tools."
  }

  var title: String {
    switch state {
    case .connecting: return "Connecting to \(shortName)"
    case .pageOpen: return "Finish the sign-in in your browser"
    case .didNotFinish: return "The sign-in to \(shortName) did not finish"
    case .needsSignIn, .pageComing, .pageReady, .signedIn: return "Sign in to \(shortName)"
    }
  }

  var message: String {
    switch state {
    case .pageOpen:
      return "The page for \(name ?? "this server") is open at \(pageHost ?? "its address")."
    case .pageReady: return "The sign-in page is at \(pageHost ?? "another address")."
    case .didNotFinish: return "Nod still can’t use its tools."
    default: return "Nod can’t use the tools of this server until you sign in."
    }
  }

  var origin: String {
    switch from {
    case "settings": return "from your Copilot settings"
    case "project": return "from this project. Sign in only if you know it."
    default: return "Nod can’t tell where it comes from. Sign in only if you know it."
    }
  }
}

/// A tool server that needs the person, over the message box. The chat goes on meanwhile.
struct NodToolServerView: View {
  let server: NodToolServer
  let since: Date
  let onStep: (NodCommand.SignInServer.Step) -> Void

  var body: some View {
    if server.state == .connecting {
      NodStatusLine(text: server.title, since: since)
    } else {
      NodCard {
        Text(server.title)
          .font(.nod(size: 13, weight: .semibold))
          .foregroundStyle(NodStyle.ink)
        Text(server.message)
          .font(NodTokens.Typography.cardNote.scaledFont)
          .lineSpacing(NodTokens.Typography.cardNote.scaledLineSpacing)
          .foregroundStyle(NodStyle.body)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.top, 2)
        if server.state != .pageOpen { origin.padding(.top, 7) }
        NodFlowRow(spacing: 8) { buttons }
          .padding(.top, 11)
      }
      .accessibilityElement(children: .contain)
    }
  }

  private var origin: some View {
    let words = Text(server.origin)
      .foregroundStyle(server.isStrange ? NodStyle.ink : NodStyle.secondary)
    let host = Text(server.host ?? "").font(.nod(size: 12, design: .monospaced))
      .foregroundStyle(NodStyle.ink)
    return
      (server.host == nil
      ? words : host + Text(" · ").foregroundStyle(NodStyle.secondary) + words)
      .font(NodTokens.Typography.cardNote.scaledFont)
      .fixedSize(horizontal: false, vertical: true)
  }

  @ViewBuilder
  private var buttons: some View {
    switch server.state {
    case .pageOpen:
      Button("Open the page again") { onStep(.open) }
        .buttonStyle(NodButtonStyle(weight: .secondary))
    case .pageReady:
      Button("Open \(server.pageHost ?? "the page")") { onStep(.open) }
        .buttonStyle(NodButtonStyle(weight: .primary))
    case .didNotFinish:
      Button("Try again") { onStep(.begin) }
        .buttonStyle(NodButtonStyle(weight: .primary))
    default:
      Button(server.isStrange ? "Find the sign-in page" : "Open the sign-in page") {
        onStep(.begin)
      }
      .buttonStyle(NodButtonStyle(weight: .primary))
      .disabled(server.state == .pageComing)
    }
    Button("Not now") { onStep(.putAway) }
      .buttonStyle(NodButtonStyle(weight: .plain))
  }
}
