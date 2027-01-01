import Foundation
import GraphcodeKit
import SwiftUI

/// What was typed, and whether a text has it. The sidebar and quick search both ask this, so they
/// find the same.
struct SidebarQuery: Equatable {
  let text: String

  static let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]

  init(_ typed: String) { text = typed.trimmingCharacters(in: .whitespacesAndNewlines) }

  var isEmpty: Bool { text.isEmpty }

  func matches(_ other: String) -> Bool {
    !isEmpty && other.range(of: text, options: Self.options) != nil
  }

  func matches(_ message: SidebarMessage) -> Bool {
    if matches(message.sender) || matches(message.text) { return true }
    switch message.receiver {
    case .loop(let name, _): return matches(name)
    case .everyone: return message.topic.map(matches) ?? false
    case .unknown: return false
    }
  }

  /// The text from just before the first match, if that is too far in to be seen otherwise.
  func excerpt(of text: String, before: Int = 30, seen: Int = 70) -> String {
    guard !isEmpty, let hit = text.range(of: self.text, options: Self.options),
      text.distance(from: text.startIndex, to: hit.upperBound) > seen
    else { return text }
    let start =
      text.index(hit.lowerBound, offsetBy: -before, limitedBy: text.startIndex) ?? text.startIndex
    return "…" + text[start...]
  }

  func marked(_ plain: String, isChosen: Bool = false) -> AttributedString {
    marked(AttributedString(plain), isChosen: isChosen)
  }

  func marked(_ text: AttributedString, isChosen: Bool = false) -> AttributedString {
    var text = text
    let plain = String(text.characters)
    for range in NodMarks.ranges(of: self.text, in: plain) {
      guard let range = Range(range, in: plain),
        let from = AttributedString.Index(range.lowerBound, within: text),
        let to = AttributedString.Index(range.upperBound, within: text)
      else { continue }
      text[from..<to].backgroundColor =
        isChosen ? NodTokens.Sidebar.markChosen : NodTokens.Sidebar.mark
      text[from..<to].foregroundColor = NodStyle.ink
    }
    return text
  }
}

enum SidebarHit: Hashable {
  case loop(UUID)
  case message(Int)
}

/// What the sidebar found in its own project.
struct SidebarFound: Equatable {
  let loops: [SidebarLoop]
  let messages: [SidebarMessage]
  /// Of all mail, also what the chosen list leaves out.
  let allMessages: Int
  let searchedLoops: Int
  let searchedMessages: Int

  var hits: [SidebarHit] { loops.map { .loop($0.id) } + messages.map { .message($0.id) } }

  var isNothing: Bool { loops.isEmpty && allMessages == 0 }

  init(
    _ query: SidebarQuery, graph: LoopGraph, loop: UUID, filter: SidebarMailFilter, hasMail: Bool
  ) {
    let named = graph.nodes.filter { query.matches($0.title) }
    let first = named.filter {
      $0.title.range(of: query.text, options: SidebarQuery.options.union(.anchored)) != nil
    }
    let firstIDs = Set(first.map(\.id))
    loops = (first + named.filter { !firstIDs.contains($0.id) }).map { SidebarLoops.row($0) }
    let written = hasMail ? SidebarMessage.all(in: graph).filter { !$0.isReceipt } : []
    let found = written.filter(query.matches)
    messages = found.filter { $0.passes(filter, loop: loop) }
    allMessages = found.count
    searchedLoops = graph.nodes.count
    searchedMessages = written.count
  }

  func searched(in project: String) -> String {
    let loops = searchedLoops == 1 ? "1 loop" : "\(searchedLoops) loops"
    guard searchedMessages > 0 else { return "Searched \(loops) in \(project)." }
    let mail = searchedMessages == 1 ? "1 message" : "\(searchedMessages) messages"
    return "Searched \(loops) and \(mail) in \(project)."
  }

  /// For VoiceOver, once the typing has stopped.
  var spoken: String {
    if isNothing { return "Nothing found" }
    let first = loops.count == 1 ? "1 loop" : "\(loops.count) loops"
    return "\(first), \(messages.count == 1 ? "1 message" : "\(messages.count) messages")"
  }

  func spoken(_ hit: SidebarHit) -> String? {
    switch hit {
    case .loop(let id): loops.first { $0.id == id }?.spoken
    case .message(let id):
      messages.first { $0.id == id }.map {
        String(SidebarMessageWords.title($0, seenFrom: nil).characters) + ". " + $0.text
      }
    }
  }
}
