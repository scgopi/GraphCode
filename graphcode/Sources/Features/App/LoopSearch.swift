import Foundation

/// Which loops a search finds by name and by contents, closest first, with the line that
/// shows why. Values only: no window, no store, no file.
final class LoopSearch {
  enum Place: Equatable, Sendable {
    case goal, firstTask, result, summary
    /// Said in the chat, and found by the index.
    case person, answer, message, note

    var title: String {
      switch self {
      case .goal: "Goal"
      case .firstTask: "First task"
      case .result: "Result"
      case .summary: "Summary"
      case .person: "You wrote"
      case .answer: "Answer"
      case .message: "Message"
      case .note: "Notes"
      }
    }

    /// What the person asked for counts twice what the loop said about it.
    fileprivate var weight: Double {
      switch self {
      case .goal, .firstTask: 2
      case .result, .summary, .person, .answer, .message, .note: 1
      }
    }
  }

  struct PlacedText: Equatable, Sendable {
    let place: Place
    let text: String
  }

  struct Candidate: Equatable, Sendable {
    let title: String
    /// Its kind and its state, as they are shown.
    let attributes: [String]
    let project: String
    let texts: [PlacedText]
    let needsHuman: Bool
    let createdAt: Date
    var said: Said?
  }

  /// What the index found in a loop's chat. All words looked for are known to be in it.
  struct Said: Equatable, Sendable {
    let text: PlacedText
    /// 0 is the closest of all chats.
    let rank: Int
  }

  /// The order of the cases is the order of the list.
  enum Step: Int, Comparable, Sendable {
    case nameStart, name, attribute, contents, chat, project

    static func < (lhs: Step, rhs: Step) -> Bool { lhs.rawValue < rhs.rawValue }
  }

  struct Line: Equatable, Sendable {
    let place: Place
    let text: String
    let marks: [Range<String.Index>]
  }

  struct Match: Equatable, Sendable {
    /// Of the candidate.
    let index: Int
    let step: Step
    /// Only for a loop that its contents found.
    fileprivate let text: Int?
  }

  /// What one search found. A line is made when its row is drawn: a common word can find
  /// hundreds of loops, and six are shown.
  struct Found {
    let matches: [Match]
    fileprivate let query: Query
    fileprivate let candidates: [Candidate]

    /// "1 more" would take the place of the one.
    func shown(all: Bool) -> (matches: [Match], hidden: Int) {
      let contents = matches.indices.filter { [.contents, .chat].contains(matches[$0].step) }
      guard !all, contents.count > contentsShownAtFirst + 1 else { return (matches, 0) }
      let cut = Set(contents.dropFirst(contentsShownAtFirst))
      return (matches.indices.filter { !cut.contains($0) }.map { matches[$0] }, cut.count)
    }

    func titleMarks(of match: Match) -> [Range<String.Index>] {
      LoopSearch.marks(query, in: candidates[match.index].title)
    }

    func line(of match: Match) -> Line? {
      if match.step == .chat, let said = candidates[match.index].said {
        return LoopSearch.line(query, said.text.text, place: said.text.place)
      }
      guard let index = match.text else { return nil }
      let text = candidates[match.index].texts[index]
      return LoopSearch.line(query, text.text, place: text.place)
    }
  }

  static let contentsShownAtFirst = 6

  private let candidates: [Candidate]
  private let loops: [Folded]
  private lazy var knownWords = Self.words(in: loops)

  init(_ candidates: [Candidate]) {
    self.candidates = candidates
    loops = candidates.map(Folded.init)
  }

  /// - Parameter forgives: false if the words were found somewhere else, so they are no mistake.
  func find(_ typed: String, forgives: Bool = true) -> Found {
    let words = Self.fold(typed).split(whereSeparator: \.isWhitespace).map(String.init)
    let query = Query(words.map { [$0] })
    guard !words.isEmpty else { return Found(matches: [], query: query, candidates: candidates) }
    let found = ranked(query)
    guard forgives, found.isEmpty, let forgiven = forgiving(words) else {
      return Found(matches: found, query: query, candidates: candidates)
    }
    return Found(matches: ranked(forgiven), query: forgiven, candidates: candidates)
  }
}

// MARK: - Finding

/// A text as it is compared, in bytes: every letter typed looks through all of them.
private struct FoldedText {
  private let bytes: [UInt8]

  init(_ text: String) { bytes = Array(LoopSearch.fold(text).utf8) }

  var string: String { String(bytes: bytes, encoding: .utf8) ?? "" }

  func contains(_ word: [UInt8]) -> Bool { next(word, from: 0) != nil }

  func hasPrefix(_ word: [UInt8]) -> Bool { bytes.starts(with: word) }

  func hasWord(beginningWith word: [UInt8]) -> Bool {
    var from = 0
    while let hit = next(word, from: from) {
      if hit == 0 || !Self.isOfAWord(bytes[hit - 1]) { return true }
      from = hit + 1
    }
    return false
  }

  private func next(_ word: [UInt8], from: Int) -> Int? {
    bytes.withUnsafeBytes { all in
      guard let base = all.baseAddress, from < all.count,
        let hit = memmem(base + from, all.count - from, word, word.count)
      else { return nil }
      return UnsafeRawPointer(hit) - base
    }
  }

  /// Every byte of a letter that is not ASCII counts as one.
  private static func isOfAWord(_ byte: UInt8) -> Bool {
    byte >= 128 || (48...57).contains(byte) || (97...122).contains(byte)
  }
}

private struct Folded {
  let title: FoldedText
  let attributes: [FoldedText]
  let project: FoldedText
  let texts: [FoldedText]

  init(_ candidate: LoopSearch.Candidate) {
    title = FoldedText(candidate.title)
    attributes = candidate.attributes.map(FoldedText.init)
    project = FoldedText(candidate.project)
    texts = candidate.texts.map { FoldedText($0.text) }
  }
}

/// Every word has to be found, each as one of its spellings.
private struct Query {
  struct Spelling {
    let text: String
    let bytes: [UInt8]

    init(_ text: String) {
      self.text = text
      bytes = Array(text.utf8)
    }
  }

  let words: [[Spelling]]
  /// Nil where a spelling was forgiven: there is no phrase to look for then.
  let phrase: Spelling?

  init(_ words: [[String]]) {
    self.words = words.map { $0.map(Spelling.init) }
    let typed = words.compactMap { $0.count == 1 ? $0[0] : nil }
    phrase = typed.count == words.count ? Spelling(typed.joined(separator: " ")) : nil
  }

  func isIn(_ text: FoldedText) -> Bool {
    words.allSatisfy { $0.contains { text.contains($0.bytes) } }
  }

  var isLongEnoughForContents: Bool { words.contains { $0.contains { $0.text.count > 1 } } }
}

private struct Ranked {
  let match: LoopSearch.Match
  let score: Double
  let candidate: LoopSearch.Candidate

  func isBefore(_ other: Ranked) -> Bool {
    if match.step != other.match.step { return match.step < other.match.step }
    if score != other.score { return score > other.score }
    if candidate.needsHuman != other.candidate.needsHuman { return candidate.needsHuman }
    if match.step == .contents, candidate.createdAt != other.candidate.createdAt {
      return candidate.createdAt > other.candidate.createdAt
    }
    let order = candidate.title.localizedCaseInsensitiveCompare(other.candidate.title)
    return order == .orderedSame ? match.index < other.match.index : order == .orderedAscending
  }
}

extension LoopSearch {
  private static let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]

  fileprivate static func fold(_ text: String) -> String {
    text.utf8.allSatisfy { $0 < 128 }
      ? text.lowercased() : text.folding(options: options, locale: nil)
  }

  private func ranked(_ query: Query) -> [Match] {
    loops.indices.compactMap { rank(query, at: $0) }.sorted { $0.isBefore($1) }.map(\.match)
  }

  private func rank(_ query: Query, at index: Int) -> Ranked? {
    let loop = loops[index]
    func found(_ step: Step, score: Double = 0, text: Int? = nil) -> Ranked {
      Ranked(
        match: Match(index: index, step: step, text: text), score: score,
        candidate: candidates[index])
    }
    let phrase = query.phrase?.bytes
    if let phrase, loop.title.hasPrefix(phrase) { return found(.nameStart) }
    if query.isIn(loop.title) { return found(.name) }
    if let phrase, loop.attributes.contains(where: { $0.contains(phrase) }) {
      return found(.attribute)
    }
    if let best = bestText(query, at: index) {
      return found(.contents, score: best.score, text: best.text)
    }
    if let said = candidates[index].said { return found(.chat, score: -Double(said.rank)) }
    if let phrase, loop.project.contains(phrase) { return found(.project) }
    return nil
  }

  private func bestText(_ query: Query, at loop: Int) -> (text: Int, score: Double)? {
    guard query.isLongEnoughForContents else { return nil }
    var best: (text: Int, score: Double)?
    for (index, text) in loops[loop].texts.enumerated() where query.isIn(text) {
      let begins = query.words.allSatisfy { $0.contains { text.hasWord(beginningWith: $0.bytes) } }
      let isPhrase = query.words.count > 1 && query.phrase.map { text.contains($0.bytes) } == true
      let weight = candidates[loop].texts[index].place.weight
      let score = weight * (begins ? 1 : 0.3) * (isPhrase ? 3 : 1)
      if score > best?.score ?? 0 { best = (index, score) }
    }
    return best
  }
}

// MARK: - The line

extension LoopSearch {
  /// The part of a long message that its line shows, so that the whole need not be kept.
  static func excerpt(of text: String, for typed: String) -> String {
    let words = fold(typed).split { !$0.isLetter && !$0.isNumber }.map(String.init)
    let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    return excerpt(Query(words.map { [$0] }), flat)
  }

  /// Whether an excerpt found for an earlier letter still holds what is typed now.
  static func holds(_ text: String, _ typed: String) -> Bool {
    let words = fold(typed).split { !$0.isLetter && !$0.isNumber }
    let text = FoldedText(text)
    return !words.isEmpty && words.allSatisfy { text.hasWord(beginningWith: Array($0.utf8)) }
  }

  private static let before = 24
  /// A match this near the beginning is seen without cutting anything off.
  private static let seen = 40
  private static let length = 160
  /// How far apart words may stand and still be seen in one line.
  private static let window = 70
  private static let hitsLookedAt = 200

  fileprivate static func line(_ query: Query, _ text: String, place: Place) -> Line {
    let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    let shown = excerpt(query, flat)
    return Line(place: place, text: shown, marks: marks(query, in: shown))
  }

  private static func excerpt(_ query: Query, _ text: String) -> String {
    guard let hit = bestHit(query, text) else { return String(text.prefix(length)) }
    var start = text.startIndex
    if text.distance(from: start, to: hit) > seen {
      start = text.index(hit, offsetBy: -before)
      if let space = text[start..<hit].firstIndex(of: " ") { start = text.index(after: space) }
    }
    let end = text.index(start, offsetBy: length, limitedBy: text.endIndex) ?? text.endIndex
    return (start > text.startIndex ? "…" : "") + text[start..<end]
      + (end < text.endIndex ? "…" : "")
  }

  /// Where the most words stand close together.
  private static func bestHit(_ query: Query, _ text: String) -> String.Index? {
    if let phrase = query.phrase, let hit = text.range(of: phrase.text, options: options) {
      return hit.lowerBound
    }
    let hits = query.words.enumerated().flatMap { word, spellings in
      ranges(of: spellings, in: text, limit: hitsLookedAt).map { (at: $0.lowerBound, word: word) }
    }
    .sorted { $0.at < $1.at }
    var best: (at: String.Index, words: Int)?
    for (index, hit) in hits.enumerated() {
      let end = text.index(hit.at, offsetBy: window, limitedBy: text.endIndex) ?? text.endIndex
      let near = hits[index...].prefix { $0.at < end }
      let words = Set(near.map(\.word)).count
      if words > best?.words ?? 0 { best = (hit.at, words) }
      if words == query.words.count { break }
    }
    return best?.at
  }

  fileprivate static func marks(_ query: Query, in text: String) -> [Range<String.Index>] {
    let all = query.words.flatMap { ranges(of: $0, in: text, limit: length) }
      .sorted { $0.lowerBound < $1.lowerBound }
    return all.reduce(into: []) { marks, range in
      guard let last = marks.last, range.lowerBound < last.upperBound else {
        marks.append(range)
        return
      }
      marks[marks.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
    }
  }

  private static func isWordStart(_ index: String.Index, in text: String) -> Bool {
    guard index > text.startIndex else { return true }
    let before = text[text.index(before: index)]
    return !before.isLetter && !before.isNumber
  }

  private static func ranges(of spellings: [Query.Spelling], in text: String, limit: Int)
    -> [Range<String.Index>]
  {
    spellings.flatMap { spelling in
      var found: [Range<String.Index>] = []
      var from = text.startIndex
      while found.count < limit,
        let hit = text.range(of: spelling.text, options: options, range: from..<text.endIndex)
      {
        if spelling.text.count > 1 || isWordStart(hit.lowerBound, in: text) { found.append(hit) }
        from = hit.upperBound
      }
      return found
    }
  }
}

// MARK: - One wrong letter

extension LoopSearch {
  private static let shortestForgiven = 4

  private static func words(in loops: [Folded]) -> [[Character]] {
    var words: Set<Substring> = []
    for text in loops.flatMap({ [$0.title] + $0.texts }) {
      let all = text.string.split { !$0.isLetter && !$0.isNumber }
      words.formUnion(all.filter { $0.count >= shortestForgiven - 1 })
    }
    return words.map { Array($0) }
  }

  /// The same search with the words that stand nowhere in the spellings one letter away. A
  /// number is never forgiven: issue 1139 is not issue 1138.
  private func forgiving(_ words: [String]) -> Query? {
    let missing = Set(
      words.filter { word in
        let bytes = Array(word.utf8)
        return !loops.contains { loop in
          loop.title.contains(bytes) || loop.texts.contains { $0.contains(bytes) }
        }
      })
    guard !missing.isEmpty,
      missing.allSatisfy({ $0.count >= Self.shortestForgiven && !$0.contains(where: \.isNumber) })
    else { return nil }
    var spellings: [String: [String]] = [:]
    for word in missing {
      let typed = Array(word)
      let near = knownWords.filter { Self.begins($0, almostLike: typed) }.map { String($0) }
      guard !near.isEmpty else { return nil }
      spellings[word] = near.sorted()
    }
    return Query(words.map { spellings[$0] ?? [$0] })
  }

  /// At most one letter away: one wrong, one missing, one too many, or two beside each other
  /// changed round.
  private static func begins(_ word: [Character], almostLike typed: [Character]) -> Bool {
    guard word.count >= typed.count - 1 else { return false }
    let same = zip(typed, word).prefix { $0 == $1 }.count
    let rest = typed[same...]
    let other = word[same...]
    if other.dropFirst().starts(with: rest.dropFirst()) { return true }
    if other.starts(with: rest.dropFirst()) || other.dropFirst().starts(with: rest) { return true }
    let isChangedRound = rest.count > 1 && other.prefix(2).reversed().elementsEqual(rest.prefix(2))
    return isChangedRound && other.dropFirst(2).starts(with: rest.dropFirst(2))
  }
}
