import Foundation

/// Puts a reply's text in order before it is parsed: damaged tables become whole, and a
/// reply that is still arriving ends where a reader can make sense of it.
enum NodMarkdownSource {
  /// Marks a fenced block this type wrote because the text only looked like a table.
  static let brokenTableInfo = "text nod-broken-table"

  static func prepare(_ text: String, isLive: Bool = false, keepsLineBreaks: Bool = false)
    -> String
  {
    var lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    if isLive { lines = settled(lines) }
    lines = repairTables(lines)
    if keepsLineBreaks { lines = hardBreaks(lines) }
    return lines.joined(separator: "\n")
  }

  // MARK: Fences

  private struct Fence {
    let mark: Character
    let length: Int

    init?(opening line: String) {
      let trimmed = line.drop { $0 == " " || $0 == "\t" }
      guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
      let run = trimmed.prefix { $0 == first }.count
      guard run >= 3 else { return nil }
      if first == "`", trimmed.dropFirst(run).contains("`") { return nil }
      mark = first
      length = run
    }

    func isClosed(by line: String) -> Bool {
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      return trimmed.count >= length && trimmed.allSatisfy { $0 == mark }
    }
  }

  /// Whether each line is inside a fenced block, its fences included.
  private static func fenced(_ lines: [String]) -> (inside: [Bool], openedAt: Int?) {
    var inside: [Bool] = []
    var fence: Fence?
    var openedAt: Int?
    for (index, line) in lines.enumerated() {
      if let open = fence {
        inside.append(true)
        if open.isClosed(by: line) { fence = nil }
      } else {
        fence = Fence(opening: line)
        openedAt = index
        inside.append(fence != nil)
      }
    }
    return (inside, fence == nil ? nil : openedAt)
  }

  // MARK: Tables

  static func cells(in line: String) -> [String] {
    var cells = [""]
    var isEscaped = false
    for character in line.trimmingCharacters(in: .whitespaces) {
      if character == "|", !isEscaped {
        cells.append("")
      } else {
        cells[cells.count - 1].append(character)
      }
      isEscaped = character == "\\" && !isEscaped
    }
    if cells.first?.allSatisfy(\.isWhitespace) == true { cells.removeFirst() }
    if cells.count > 1, cells.last?.allSatisfy(\.isWhitespace) == true { cells.removeLast() }
    return cells.map { $0.trimmingCharacters(in: .whitespaces) }
  }

  static func isDelimiter(_ line: String) -> Bool {
    guard line.contains("|"), line.contains("-") else { return false }
    let parts = cells(in: line)
    return !parts.isEmpty
      && parts.allSatisfy { part in
        let dashes = part.drop { $0 == ":" }
        let body = dashes.last == ":" ? dashes.dropLast() : dashes
        return !body.isEmpty && body.allSatisfy { $0 == "-" }
      }
  }

  private static func isRow(_ line: String) -> Bool {
    line.contains("|") && !line.trimmingCharacters(in: .whitespaces).isEmpty
  }

  /// The parser drops cells past the header's last column, and a table whose header and
  /// rule differ in length is no table to it at all, so every row gets the same length.
  private static func repairTables(_ lines: [String]) -> [String] {
    let inside = fenced(lines).inside
    var result: [String] = []
    var index = 0
    while index < lines.count {
      guard !inside[index], isRow(lines[index]) else {
        result.append(lines[index])
        index += 1
        continue
      }
      var end = index
      while end < lines.count, !inside[end], isRow(lines[end]) { end += 1 }
      let block = Array(lines[index..<end])
      if let rule = block.firstIndex(where: isDelimiter), rule > 0 {
        result += block[..<(rule - 1)]
        result += squared(Array(block[(rule - 1)...]))
      } else if isBrokenTable(block, before: index > 0 ? lines[index - 1] : "") {
        result += ["", "```\(brokenTableInfo)"] + block + ["```", ""]
      } else {
        result += block
      }
      index = end
    }
    return result
  }

  private static func squared(_ rows: [String]) -> [String] {
    let width = cells(in: rows[0]).count
    // A bar inside code splits the cell in two unless it is escaped, and is rarely meant to.
    let rows = rows.map { row in
      guard cells(in: row).count > width else { return row }
      let escaped = escapingBarsInCode(row)
      return cells(in: escaped).count == width ? escaped : row
    }
    let split = rows.map(cells)
    let columns = split.map(\.count).max() ?? 0
    guard split.contains(where: { $0.count != columns }) else { return rows }
    let indent = String(rows[0].prefix { $0 == " " })
    return split.enumerated().map { index, cells in
      let filler = index == 1 ? "---" : ""
      let padded = cells + Array(repeating: filler, count: columns - cells.count)
      return indent + "| " + padded.joined(separator: " | ") + " |"
    }
  }

  private static func escapingBarsInCode(_ row: String) -> String {
    var isCode = false
    var result = ""
    for character in row {
      if character == "`" { isCode.toggle() }
      if character == "|", isCode, result.last != "\\" { result.append("\\") }
      result.append(character)
    }
    return result
  }

  /// Rows with no header. A sentence with one bar in it is not that.
  private static func isBrokenTable(_ block: [String], before: String) -> Bool {
    guard block.count >= 2, before.trimmingCharacters(in: .whitespaces).isEmpty else {
      return false
    }
    return block.allSatisfy { line in
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      let isListed = isBlockStart(trimmed) && !trimmed.hasPrefix("|")
      return !isListed && (trimmed.hasPrefix("|") || line.contains(" | "))
        && !trimmed.contains("||")
    }
  }

  // MARK: Typed messages

  /// A new line in a typed message is one the person wanted.
  private static func hardBreaks(_ lines: [String]) -> [String] {
    let inside = fenced(lines).inside
    return lines.enumerated().map { index, line in
      let next = index + 1 < lines.count ? lines[index + 1] : ""
      guard !inside[index], !line.isEmpty, !next.isEmpty, !isRow(line) else { return line }
      return line + "  "
    }
  }

  // MARK: A reply still arriving

  /// Ends the text at its last whole word and closes or holds back what is unfinished, so
  /// no Markdown sign is ever on screen. Code is shown to its last letter.
  private static func settled(_ lines: [String]) -> [String] {
    var lines = lines
    let fences = fenced(lines)
    if let openedAt = fences.openedAt {
      // The language is not known to be whole until its line is.
      if openedAt == lines.count - 1 {
        lines.removeLast()
        return lines
      }
      let last = (lines.last ?? "").trimmingCharacters(in: .whitespaces)
      if !last.isEmpty, last.allSatisfy({ $0 == "`" || $0 == "~" }) { lines[lines.count - 1] = "" }
      return lines
    }
    if fences.inside.last == true { return lines }

    if holdTableHeader(&lines) { return lines }
    if let last = lines.last, !last.isEmpty { lines[lines.count - 1] = wholeWords(last) }
    if let last = lines.last, isOnlyMarks(last) { lines[lines.count - 1] = "" }

    var start = lines.count - 1
    while start > 0, !isBlockStart(lines[start]), !lines[start - 1].isEmpty { start -= 1 }
    guard start >= 0 else { return lines }
    let tail = closingInline(lines[start...].joined(separator: "\n"))
    lines.replaceSubrange(start..., with: tail.components(separatedBy: "\n"))
    return lines
  }

  private static func wholeWords(_ line: String) -> String {
    guard let last = line.last, !last.isWhitespace else { return line }
    guard let space = line.lastIndex(where: \.isWhitespace) else {
      return line.count > 24 ? line : ""
    }
    let word = line[line.index(after: space)...]
    // Some languages write no spaces, and an address can be very long.
    return word.count > 24 ? line : String(line[...space])
  }

  /// Until its rule has arrived, a table's header is only a line with bars in it.
  private static func holdTableHeader(_ lines: inout [String]) -> Bool {
    let end = lines.last?.isEmpty == true ? lines.count - 1 : lines.count
    var start = end
    while start > 0, lines[start - 1].trimmingCharacters(in: .whitespaces).hasPrefix("|") {
      start -= 1
    }
    guard start < end else { return false }
    // A rule is whole once the line after it has begun.
    let settled = end == lines.count ? lines[start..<(end - 1)] : lines[start..<end]
    guard !settled.dropFirst().contains(where: isDelimiter) else { return false }
    guard end - start <= 2 else { return false }
    lines.removeSubrange(start...)
    return true
  }

  private static func isOnlyMarks(_ line: String) -> Bool {
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    guard !trimmed.isEmpty else { return false }
    if trimmed.allSatisfy({ "-=*_`#>+~![".contains($0) }) { return true }
    return trimmed.range(
      of: #"^([-*+]|\d+[.)]?)(\s+\[[ xX]?\]?)?$"#, options: .regularExpression) != nil
  }

  static func isBlockStart(_ line: String) -> Bool {
    let trimmed = line.drop { $0 == " " || $0 == "\t" }
    guard let first = trimmed.first else { return true }
    if first == "#" || first == ">" || first == "|" { return true }
    if "-*+".contains(first), trimmed.dropFirst().first == " " { return true }
    let digits = trimmed.prefix(while: \.isNumber)
    return !digits.isEmpty && digits.count < 10
      && [".", ")"].contains(trimmed.dropFirst(digits.count).prefix(1))
  }

  static func closingInline(_ text: String) -> String {
    var closer = NodInlineCloser(text)
    return closer.closed()
  }
}
