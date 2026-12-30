import Foundation
import GraphcodeKit

/// Which of the versions of a message is shown.
struct NodVersion: Equatable {
  var index: Int
  var count: Int
}

/// Where a fork leaves the chat it comes from.
struct NodForkPlace: Equatable, Sendable {
  var messageID: String
  /// The first turn the fork does not know, in the engine's words. `nil` is the whole chat.
  var mark: String?
  /// The person's message the fork begins with, when it leaves at one.
  var asked: String?
}

extension NodTranscript {
  /// The numbers of the turns that began with this message, oldest first.
  func versions(of number: Int) -> [Int] {
    guard !replaced.isEmpty else { return [number] }
    var older: [Int: Int] = [:]
    for turn in turns + replaced.values.joined() {
      if let replaces = turn.replaces { older[turn.number] = replaces }
    }
    let newer = Dictionary(older.map { ($0.value, $0.key) }, uniquingKeysWith: { max($0, $1) })
    var chain = [number]
    while let before = older[chain[0]], !chain.contains(before) { chain.insert(before, at: 0) }
    while let after = newer[chain[chain.count - 1]], !chain.contains(after) { chain.append(after) }
    return chain
  }

  /// Only the messages that were sent more than once.
  func versionsByTurn() -> [Int: NodVersion] {
    guard !replaced.isEmpty else { return [:] }
    var found: [Int: NodVersion] = [:]
    for turn in turns + replaced.values.joined()
    where turn.replaces != nil && found[turn.number] == nil {
      let chain = versions(of: turn.number)
      for (index, number) in chain.enumerated() {
        found[number] = NodVersion(index: index, count: chain.count)
      }
    }
    return found
  }

  /// The chat as it was with older versions in place. `shown` names the version by the number
  /// of the first one.
  func showing(_ shown: [Int: Int]) -> NodTranscript {
    guard !shown.isEmpty, !replaced.isEmpty else { return self }
    var result = self
    var tail = turns[...]
    var kept: [Turn] = []
    while let turn = tail.first {
      let chain = versions(of: turn.number)
      if let wanted = shown[chain[0]], wanted != turn.number, let older = replaced[wanted] {
        tail = older[...]
        if older.first?.number == wanted, let first = tail.popFirst() { kept.append(first) }
        result.queued = []
        result.forPerson = []
      } else {
        kept.append(turn)
        tail = tail.dropFirst()
      }
    }
    result.turns = kept
    return result
  }

  func turn(ofMessage id: String) -> Turn? {
    turns.last { turn in
      turn.prompt?.id == id
        || turn.items.contains {
          if case .text(let message) = $0 { return message.id == id }
          return false
        }
    }
  }

  /// Where a fork from this message begins, or `nil` when the chat cannot be copied up to it.
  func forkPlace(_ messageID: String) -> NodForkPlace? {
    guard let turn = turn(ofMessage: messageID), !turn.isRunning,
      let index = turns.lastIndex(where: { $0.number == turn.number })
    else { return nil }
    if turn.prompt?.id == messageID {
      guard let mark = turn.ended?.mark, !isCompacted(turn) else { return nil }
      return NodForkPlace(messageID: messageID, mark: mark, asked: turn.prompt?.text)
    }
    guard index < turns.count - 1 else { return NodForkPlace(messageID: messageID) }
    guard let mark = turns[index + 1].ended?.mark, !isCompacted(turns[index + 1]) else {
      return nil
    }
    return NodForkPlace(messageID: messageID, mark: mark)
  }

  /// The part of the chat a fork from there knows.
  func upTo(_ place: NodForkPlace) -> NodTranscript {
    guard let turn = turn(ofMessage: place.messageID),
      let index = turns.lastIndex(where: { $0.number == turn.number })
    else { return self }
    var result = self
    result.turns = Array(place.asked == nil ? turns[...index] : turns[..<index])
    return result
  }

  /// Messages in this turn besides the one it answers.
  func otherMessages(inTurn number: Int) -> Int {
    guard let turn = turns.last(where: { $0.number == number }) else { return 0 }
    return turn.items.count { if case .steer = $0 { return true } else { return false } }
  }

  /// How many answers sending this turn's message again would replace.
  func answers(from number: Int) -> Int {
    turns.filter { turn in
      turn.number >= number
        && turn.items.contains { if case .text = $0 { return true } else { return false } }
    }.count
  }
}
