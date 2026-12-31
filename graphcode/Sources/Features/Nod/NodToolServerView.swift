import Foundation
import GraphcodeKit
import SwiftUI

extension NodTranscript {
  mutating func replaceToolServers(_ servers: [NodToolServer]) {
    toolServers = servers
    guard let turn = currentTurn?.number ?? turns.last?.number else { return }
    for server in servers where !updateLine(server) && server.isOnlyALine && !takeUpLine(server) {
      let line = ServerLine(seq: lastSeq, server: server, isCurrent: !server.isDone)
      append(.serverLine(line), toTurn: turn)
    }
  }

  /// A missing sign-in stays the same after a restart, so the line it has counts again.
  private mutating func takeUpLine(_ server: NodToolServer) -> Bool {
    guard server.state == .needsSignIn else { return false }
    for turn in turns.indices.reversed() {
      for item in turns[turn].items.indices.reversed() {
        guard case .serverLine(var line) = turns[turn].items[item], line.server.id == server.id,
          line.server.state == .needsSignIn
        else { continue }
        line.server = server
        line.isCurrent = true
        turns[turn].items[item] = .serverLine(line)
        return true
      }
    }
    return false
  }

  mutating func closeServerLines() {
    toolServers = []
    changeServerLines { $0.isCurrent = false }
  }

  /// What becomes of a server is said in the line it already has.
  private mutating func updateLine(_ server: NodToolServer) -> Bool {
    var isKnown = false
    changeServerLines { line in
      guard line.isCurrent, line.server.id == server.id else { return }
      line.server = server
      line.isCurrent = !server.isDone
      isKnown = true
    }
    return isKnown
  }

  private mutating func changeServerLines(_ change: (inout ServerLine) -> Void) {
    for turn in turns.indices {
      for item in turns[turn].items.indices {
        guard case .serverLine(var line) = turns[turn].items[item] else { continue }
        change(&line)
        turns[turn].items[item] = .serverLine(line)
      }
    }
  }

  /// One at a time: the next one follows when this one is done or put away.
  var shownToolServer: NodToolServer? {
    toolServers.first { !$0.isOnlyALine }
  }
}

extension NodToolServer {
  var isDone: Bool { state == .signedIn || state == .started }

  var isOnlyALine: Bool {
    switch state {
    case .signedIn, .didNotStart, .starting, .started: return true
    case .needsSignIn, .pageComing, .pageReady, .pageOpen, .didNotFinish:
      return isLineOnly == true || isPutAway == true
    }
  }

  private var shortName: String { name ?? "a tool server" }

  /// The first step finds out where the page is, and a second one opens it.
  var isStrange: Bool { from != "settings" }

  var line: String {
    switch state {
    case .signedIn: return "Signed in to \(shortName). Nod can use its tools now."
    case .didNotStart where didHangLastTime == true:
      return
        "\(name ?? "A tool server") is not started, so Nod works without its tools. Did not start in 60 seconds last time."
    case .didNotStart:
      return "\(name ?? "A tool server") did not start, so Nod works without its tools."
    case .starting: return "Starting \(shortName)"
    case .started: return "\(name ?? "The tool server") is ready. Nod can use its tools now."
    default: break
    }
    return name.map { "\($0) needs a sign-in, so Nod works without its tools." }
      ?? "A tool server needs a sign-in, so Nod works without its tools."
  }

  var title: String {
    switch state {
    case .pageOpen: return "Finish the sign-in in your browser"
    case .didNotFinish: return "The sign-in to \(shortName) did not finish"
    default: return "Sign in to \(shortName)"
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
    case "plugin": return "from a Copilot plugin. Sign in only if you know it."
    default: return "Nod can’t tell where it comes from. Sign in only if you know it."
    }
  }
}

/// A tool server that needs the person, over the message box. The chat goes on meanwhile.
struct NodToolServerView: View {
  let server: NodToolServer
  let onStep: (NodCommand.SignInServer.Step) -> Void

  var body: some View {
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
    case .pageComing:
      Button(server.isStrange ? "Finding the sign-in page…" : "Opening the sign-in page…") {}
        .buttonStyle(NodButtonStyle(weight: .secondary))
        .disabled(true)
    default:
      Button(server.isStrange ? "Find the sign-in page" : "Open the sign-in page") {
        onStep(.begin)
      }
      .buttonStyle(NodButtonStyle(weight: .primary))
    }
    Button("Not now") { onStep(.putAway) }
      .buttonStyle(NodButtonStyle(weight: .plain))
  }
}

/// What the chat says of a server in passing.
struct NodToolServerLine: View {
  let line: NodTranscript.ServerLine
  let onStep: (NodCommand.SignInServer.Step) -> Void

  private var canTryAgain: Bool {
    line.isCurrent && line.server.state == .didNotStart && line.server.isLineOnly != true
  }

  var body: some View {
    HStack(spacing: 10) {
      Text(line.server.line)
      if canTryAgain {
        Button("Try again") { onStep(.start) }
          .buttonStyle(NodLinkButtonStyle())
      } else if line.isCurrent && line.server.isPutAway == true {
        Button("Sign in") { onStep(.begin) }
          .buttonStyle(NodLinkButtonStyle())
      }
      Spacer(minLength: 0)
    }
    .font(NodTokens.Typography.activity.scaledFont)
    .foregroundStyle(NodStyle.muted)
  }
}
