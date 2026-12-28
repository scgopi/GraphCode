import Foundation
import SwiftUI

/// Looks through the whole chat, folded steps and shortened turns included.
@MainActor
@Observable
final class NodSearch {
  struct Match: Equatable, Sendable {
    var row: String
    /// Which match within its row.
    var occurrence: Int
    /// Folded rows that have to open before it can be seen.
    var opens: [String]
    var isCompacted: Bool
  }

  private(set) var isOpen = false
  private(set) var matches: [Match] = []
  private(set) var index: Int?
  private(set) var isSearching = false
  var query = "" { didSet { if query != oldValue { start(keepingPlace: false) } } }

  /// Changes when the field should take the keyboard.
  private(set) var focusRequests = 0

  @ObservationIgnored var onShow: (Match) -> Void = { _ in }
  @ObservationIgnored private var input: NodRowInput?
  @ObservationIgnored private var isDirty = false
  @ObservationIgnored private var isBusy = false
  @ObservationIgnored private var keepsPlace = false
  @ObservationIgnored private nonisolated(unsafe) let builder = NodRowBuilder()
  @ObservationIgnored private let queue = DispatchQueue(label: "nod.search", qos: .userInitiated)

  var current: Match? { index.flatMap { matches.indices.contains($0) ? matches[$0] : nil } }

  var count: String {
    if query.isEmpty { return "" }
    guard let index else { return isSearching ? "" : "None" }
    return "\(index + 1) of \(matches.count)"
  }

  func open(_ input: NodRowInput) {
    isOpen = true
    focusRequests += 1
    follow(input)
  }

  func close() {
    isOpen = false
    query = ""
    matches = []
    index = nil
  }

  /// The chat went on while the search was open.
  func follow(_ input: NodRowInput) {
    var input = input
    input.folds = [:]
    input.opensEverything = true
    input.showsCompacted = true
    guard input != self.input else { return }
    self.input = input
    if isOpen, !query.isEmpty { start(keepingPlace: true) }
  }

  func move(by step: Int) {
    guard !matches.isEmpty else { return }
    let next = ((index ?? 0) + step + matches.count) % matches.count
    index = next
    onShow(matches[next])
  }

  private func start(keepingPlace: Bool) {
    keepsPlace = keepingPlace
    guard !query.isEmpty else {
      matches = []
      index = nil
      return
    }
    guard !isBusy else {
      isDirty = true
      return
    }
    guard let input else { return }
    isBusy = true
    isSearching = true
    let query = query
    nonisolated(unsafe) let builder = builder
    queue.async { [weak self] in
      let matches = Self.find(query, in: builder.allRows(input))
      DispatchQueue.main.async { self?.finish(matches) }
    }
  }

  private func finish(_ found: [Match]) {
    isBusy = false
    if isDirty {
      isDirty = false
      start(keepingPlace: keepsPlace)
      return
    }
    isSearching = false
    let before = current
    matches = query.isEmpty ? [] : found
    if keepsPlace, let before, let same = matches.firstIndex(where: { $0.isSamePlace(before) }) {
      index = same
    } else {
      // The newest match is the likeliest to be meant, and the nearest.
      index = matches.isEmpty ? nil : matches.count - 1
      if let current { onShow(current) }
    }
  }

  nonisolated static func find(_ query: String, in rows: [NodRow]) -> [Match] {
    var matches: [Match] = []
    var fold: String?
    for row in rows {
      var opens: [String] = []
      switch row.content {
      case .activity: fold = row.id
      case .step: opens = [fold, row.id].compactMap(\.self)
      default: fold = nil
      }
      let count = row.searchTexts.map { NodMarks.ranges(of: query, in: $0).count }.reduce(0, +)
      for occurrence in 0..<count {
        matches.append(
          Match(row: row.id, occurrence: occurrence, opens: opens, isCompacted: row.isDimmed))
      }
    }
    return matches
  }
}

extension NodSearch.Match {
  fileprivate func isSamePlace(_ other: NodSearch.Match) -> Bool {
    row == other.row && occurrence == other.occurrence
  }
}

extension NodRow {
  /// Every text the row draws marks in, in the order it draws them.
  var searchTexts: [String] {
    switch content {
    case .prose(let text): return [text.string]
    case .code(let code): return [code.text.string]
    case .table(let table): return table.searchTexts
    case .prompt(_, _, let text, _, _): return text.blocks.flatMap(\.searchTexts)
    case .step(let step, _):
      return [step.title]
        + [NodStepOutput(step.tool?.result?.output, isFailed: step.isFailed, showsAll: true)?.text]
        .compactMap(\.self)
    default: return []
    }
  }
}

extension NodTable {
  var searchTexts: [String] { columns.map(\.title.string) + rows.flatMap { $0.map(\.string) } }
}

extension NodMarkdown.Block {
  var searchTexts: [String] {
    switch content {
    case .prose(let text): return [text.string]
    case .code(let code): return [code.text.string]
    case .table(let table): return table.searchTexts
    case .images, .rule: return []
    }
  }
}
