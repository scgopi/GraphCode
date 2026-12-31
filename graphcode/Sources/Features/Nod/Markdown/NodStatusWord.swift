import AppKit

/// A word in a State or Status column that says whether something is all right. It gets an
/// icon beside it, and any other word is left as it is.
enum NodStatusWord {
  case good, attention

  static let side: CGFloat = 13
  private static let gap: CGFloat = 6
  private static let titles: Set<String> = ["state", "status"]
  private static let goodWords: Set<String> = [
    "works", "working", "fine", "done", "ok", "okay", "good", "pass", "passed", "passes", "passing",
    "ready", "fixed", "complete", "completed", "merged", "met", "healthy",
  ]
  private static let attentionWords: Set<String> = [
    "needs work", "needs you", "needs review", "needs a fix", "warning", "at risk", "blocked",
    "broken", "error", "fail", "failed", "fails", "failing", "missing", "not met", "not working",
  ]

  init?(_ word: String) {
    let word = word.trimmingCharacters(in: .whitespaces).lowercased()
    if Self.goodWords.contains(word) {
      self = .good
    } else if Self.attentionWords.contains(word) {
      self = .attention
    } else {
      return nil
    }
  }

  static func isStatus(_ title: NSAttributedString) -> Bool {
    titles.contains(title.string.trimmingCharacters(in: .whitespaces).lowercased())
  }

  /// `cell` with room for the icon in front of its word, or as it was.
  static func marking(_ cell: NSAttributedString) -> NSAttributedString {
    guard cell.length > 0, let status = NodStatusWord(cell.string) else { return cell }
    var attributes = cell.attributes(at: 0, effectiveRange: nil)
    guard attributes[.nodChip] == nil, attributes[.link] == nil else { return cell }
    let room = "\u{2003}"
    let width = (room as NSString).size(withAttributes: [.font: attributes[.font] as Any]).width
    attributes[.kern] = side + gap - width
    attributes[.nodStatus] = status
    attributes[.nodCopyAs] = ""
    let result = NSMutableAttributedString(string: room, attributes: attributes)
    result.append(cell)
    return result
  }

  /// The design's own icons, drawn for a flipped view.
  func path(scale: CGFloat) -> NSBezierPath {
    let lines: [[(CGFloat, CGFloat)]]
    switch self {
    case .good: lines = [[(3.5, 8.5), (6.5, 11.5), (12.5, 4.5)]]
    case .attention:
      lines = [
        [(8, 2.5), (14, 13.5), (2, 13.5), (8, 2.5)], [(8, 6.8), (8, 9.8)],
        [(8, 11.8), (8.01, 11.8)],
      ]
    }
    let path = NSBezierPath()
    for line in lines {
      for (index, point) in line.enumerated() {
        let point = NSPoint(x: point.0 * scale, y: point.1 * scale)
        if index == 0 { path.move(to: point) } else { path.line(to: point) }
      }
    }
    return path
  }
}
