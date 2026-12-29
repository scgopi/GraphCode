import AppKit

/// The Markdown behind a piece of a cell, which drawing it left out.
struct NodCellSource: Hashable {
  /// Keeps two equal pieces that touch apart.
  var order: Int
  var text: String
  var intent: InlinePresentationIntent = []
  var address: String?
  var isImage = false

  static let lineBreak = "<br>"

  /// `pieces` as the inside of a table's cell.
  static func markdown(_ pieces: [NodCellSource]) -> String {
    grouped(pieces, by: \.address).map { address, pieces in
      guard let address else { return styled(pieces) }
      if pieces.count == 1, pieces[0].text == address, pieces[0].intent.isEmpty,
        !pieces[0].isImage
      {
        return escapingBars(address)
      }
      let words =
        pieces.allSatisfy(\.isImage)
        ? pieces.map { escaped($0.text) }.joined() : styled(pieces)
      let target =
        address.contains(where: { " ()<>".contains($0) })
        ? "<\(address.replacingOccurrences(of: ">", with: "%3E"))>" : address
      return (pieces[0].isImage ? "!" : "") + "[\(words)](\(escapingBars(target)))"
    }.joined()
  }

  private static let marks: [(InlinePresentationIntent, String)] = [
    (.stronglyEmphasized, "**"), (.emphasized, "*"), (.strikethrough, "~~"),
  ]

  private static func styled(_ pieces: [NodCellSource], _ level: Int = 0) -> String {
    guard level < marks.count else { return pieces.map(\.inner).joined() }
    let (intent, mark) = marks[level]
    return grouped(pieces, by: { $0.intent.contains(intent) }).map { isMarked, pieces in
      let inner = styled(pieces, level + 1)
      guard isMarked else { return inner }
      // A mark beside a space marks nothing.
      let start = inner.prefix(while: \.isWhitespace)
      let words = inner.dropFirst(start.count)
      let end = words.reversed().prefix(while: \.isWhitespace).count
      guard !words.isEmpty else { return inner }
      return start + mark + words.dropLast(end) + mark + words.suffix(end)
    }.joined()
  }

  private var inner: String {
    if intent.contains(.lineBreak) { return Self.lineBreak }
    if intent.contains(.code) { return Self.escapingBars(Self.code(text)) }
    return Self.escaped(text)
  }

  private static func grouped<Key: Equatable>(
    _ pieces: [NodCellSource], by key: (NodCellSource) -> Key
  ) -> [(Key, [NodCellSource])] {
    var groups: [(Key, [NodCellSource])] = []
    for piece in pieces {
      if let last = groups.indices.last, groups[last].0 == key(piece) {
        groups[last].1.append(piece)
      } else {
        groups.append((key(piece), [piece]))
      }
    }
    return groups
  }

  static func code(_ text: String) -> String {
    let runs = text.split(whereSeparator: { $0 != "`" }).map(\.count)
    let fence = String(repeating: "`", count: (runs.max() ?? 0) + 1)
    let room = text.hasPrefix("`") || text.hasSuffix("`") ? " " : ""
    return fence + room + text + room + fence
  }

  static func escapingBars(_ text: String) -> String {
    text.replacingOccurrences(of: "|", with: "\\|")
      .replacingOccurrences(of: "\n", with: lineBreak)
  }

  /// Only the signs that would be read as Markdown where they stand: `snake_case` and `2 * 3`
  /// stay as they are.
  static func escaped(_ text: String) -> String {
    let characters = Array(text)
    let isWord = { (index: Int) in
      characters.indices.contains(index)
        && (characters[index].isLetter || characters[index].isNumber)
    }
    let isSpace = { (index: Int) in
      !characters.indices.contains(index) || characters[index].isWhitespace
    }
    var result = ""
    for (index, character) in characters.enumerated() {
      let isSign: Bool
      switch character {
      case "`": isSign = true
      case "*": isSign = !(isSpace(index - 1) && isSpace(index + 1))
      case "_": isSign = !(isWord(index - 1) && isWord(index + 1))
      case "~": isSign = characters.indices.contains(index + 1) && characters[index + 1] == "~"
      case "]":
        isSign = characters.indices.contains(index + 1) && "([".contains(characters[index + 1])
      case "<":
        isSign = isWord(index + 1) || (!isSpace(index + 1) && "/!?".contains(characters[index + 1]))
      case "&":
        let name = characters[(index + 1)...].prefix { $0 == "#" || $0.isLetter || $0.isNumber }
        isSign =
          !name.isEmpty && name.endIndex < characters.count && characters[name.endIndex] == ";"
      case "\\":
        isSign =
          characters.indices.contains(index + 1) && characters[index + 1].isASCII
          && !isWord(index + 1) && !isSpace(index + 1)
      default: isSign = false
      }
      if isSign { result.append("\\") }
      result.append(character)
    }
    return escapingBars(result)
  }
}

extension NSAttributedString {
  /// A cell as Markdown, with its links, weights and code.
  var nodCellMarkdown: String {
    var pieces: [NodCellSource] = []
    enumerateAttribute(.nodCellSource, in: NSRange(location: 0, length: length)) { value, _, _ in
      if let piece = value as? NodCellSource, piece != pieces.last { pieces.append(piece) }
    }
    guard pieces.isEmpty else { return NodCellSource.markdown(pieces) }
    return NodCellSource.escaped(nodPlainText.replacingOccurrences(of: "\u{2028}", with: "\n"))
  }
}
