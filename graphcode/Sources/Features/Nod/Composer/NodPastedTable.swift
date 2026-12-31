import AppKit

/// A table copied from a spreadsheet or a web page, as Markdown. ⌥⇧⌘V still pastes the text.
enum NodPastedTable {
  static let mostRows = 400

  static func markdown(_ pasteboard: NSPasteboard) -> String? {
    // Code is indented with tabs too, so the text alone does not say that it was a table.
    let isTable =
      pasteboard.string(forType: .html)?.range(of: "<table", options: .caseInsensitive) != nil
      || pasteboard.types?.contains(.tabularText) == true
    guard isTable,
      let text = pasteboard.string(forType: .string) ?? pasteboard.string(forType: .tabularText)
    else { return nil }
    return markdown(text)
  }

  static func markdown(_ text: String) -> String? {
    let rows = cells(text)
    guard rows.count >= 2, rows.count <= mostRows, let width = rows.map(\.count).max(), width >= 2,
      rows.allSatisfy({ $0.count == width }), !rows.allSatisfy({ $0[0].isEmpty })
    else { return nil }
    func line(_ cells: [String]) -> String { "| " + cells.joined(separator: " | ") + " |" }
    let rule = line(Array(repeating: "---", count: width))
    return ([line(rows[0]), rule] + rows.dropFirst().map(line)).joined(separator: "\n") + "\n"
  }

  /// Tab-separated values. A quoted cell may hold tabs, quotes and lines.
  private static func cells(_ text: String) -> [[String]] {
    var rows: [[String]] = [[]]
    var cell = ""
    var isQuoted = false
    let characters = Array(
      text.replacingOccurrences(of: "\r\n", with: "\n")
        .trimmingCharacters(in: CharacterSet(charactersIn: "\n\r")))
    func escaped(_ cell: String) -> String {
      cell.trimmingCharacters(in: .whitespacesAndNewlines)
        .replacingOccurrences(of: "|", with: "\\|").replacingOccurrences(of: "\n", with: "<br>")
    }
    var index = 0
    while index < characters.count {
      let character = characters[index]
      let next = index + 1 < characters.count ? characters[index + 1] : nil
      if isQuoted {
        if character == "\"", next == "\"" {
          cell.append(character)
          index += 1
        } else if character == "\"" {
          isQuoted = false
        } else {
          cell.append(character)
        }
      } else if character == "\"", cell.isEmpty {
        isQuoted = true
      } else if character == "\t" || character == "\n" {
        rows[rows.count - 1].append(escaped(cell))
        cell = ""
        if character == "\n" { rows.append([]) }
      } else {
        cell.append(character)
      }
      index += 1
    }
    rows[rows.count - 1].append(escaped(cell))
    return rows
  }
}
