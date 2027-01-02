import Foundation

/// The name of a chat, made on this Mac from its first message.
enum ChatName {
  static let mostLetters = 48

  /// Nil when there is no word in it, such as a picture alone.
  static func from(_ message: String) -> String? {
    let lines = message.split(whereSeparator: \.isNewline).map { plain(String($0)) }
    guard let line = lines.first(where: { $0.contains { $0.isLetter || $0.isNumber } }) else {
      return nil
    }
    return cut(line)
  }

  private static func plain(_ line: String) -> String {
    line
      .replacing(/^\s*(?:(?:#{1,6}|>|[-*+]|\d{1,3}[.)])\s+)+/, with: "")
      .replacing(/^\s*(?:```|~~~).*/, with: "")
      .replacing(/!?\[([^\]]*)\]\([^)]*\)/) { String($0.1) }
      .replacing(/\*\*|__|~~|`/, with: "")
      .split(whereSeparator: \.isWhitespace).joined(separator: " ")
  }

  private static func cut(_ line: String) -> String {
    guard line.count > mostLetters else { return line }
    let start = line.prefix(mostLetters)
    // A language without blanks, or one long address, has no word to stop at.
    let end = start.lastIndex(of: " ").map { start[..<$0] } ?? start.dropLast()
    return end.trimmingCharacters(in: .whitespaces.union(.punctuationCharacters)) + "…"
  }
}
