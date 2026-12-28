import AppKit
import SwiftUI

/// What a search found inside one row: every match is tinted, the current one stands out.
struct NodMarks: Equatable {
  var query = ""
  /// Which match of this row is the current one.
  var current: Int?

  static let hit = NSColor(srgbRed: 0.22, green: 0.31, blue: 0.27, alpha: 1)

  /// The same marks for a part of the row that has `count` matches before it.
  func after(_ count: Int) -> NodMarks {
    NodMarks(query: query, current: current.map { $0 - count })
  }

  static func ranges(of query: String, in text: String) -> [NSRange] {
    guard !query.isEmpty else { return [] }
    let text = text as NSString
    var found: [NSRange] = []
    var rest = NSRange(location: 0, length: text.length)
    while rest.length > 0 {
      let hit = text.range(
        of: query, options: [.caseInsensitive, .diacriticInsensitive], range: rest)
      guard hit.length > 0 else { break }
      found.append(hit)
      rest = NSRange(location: NSMaxRange(hit), length: text.length - NSMaxRange(hit))
    }
    return found
  }

  /// Drawn over the text without changing it, so nothing is measured again.
  @MainActor
  func paint(_ manager: NSLayoutManager) {
    guard let storage = manager.textStorage else { return }
    let whole = NSRange(location: 0, length: storage.length)
    manager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: whole)
    manager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: whole)
    for (index, range) in Self.ranges(of: query, in: storage.string).enumerated() {
      let isCurrent = index == current
      manager.addTemporaryAttribute(
        .backgroundColor, value: isCurrent ? NodInk.strong : Self.hit, forCharacterRange: range)
      manager.addTemporaryAttribute(
        .foregroundColor, value: isCurrent ? NSColor.black : NodInk.strong, forCharacterRange: range
      )
    }
  }

  func paint(_ text: AttributedString) -> AttributedString {
    var text = text
    let plain = String(text.characters)
    for (index, range) in Self.ranges(of: query, in: plain).enumerated() {
      guard let range = Range(range, in: plain),
        let from = AttributedString.Index(range.lowerBound, within: text),
        let to = AttributedString.Index(range.upperBound, within: text)
      else { continue }
      let isCurrent = index == current
      text[from..<to].backgroundColor =
        isCurrent ? NodTokens.Palette.textStrong : Color(nsColor: Self.hit)
      text[from..<to].foregroundColor = isCurrent ? .black : NodTokens.Palette.textStrong
    }
    return text
  }
}

private struct NodMarksKey: EnvironmentKey {
  static let defaultValue = NodMarks()
}

extension EnvironmentValues {
  var nodMarks: NodMarks {
    get { self[NodMarksKey.self] }
    set { self[NodMarksKey.self] = newValue }
  }
}
