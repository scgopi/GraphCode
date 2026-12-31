import Foundation

/// Closes bold, italic, struck and code that is still open, and shows an unfinished link as
/// its words.
struct NodInlineCloser {
  private let characters: [Character]
  private var output: [Character] = []
  private var open: [(mark: String, at: Int)] = []
  private var index = 0

  init(_ text: String) { characters = Array(text) }

  mutating func closed() -> String {
    while index < characters.count {
      switch characters[index] {
      case "\\": escaped()
      case "`": code()
      case "[", "!": link()
      case "<": tag()
      case "*", "_", "~": mark(characters[index])
      default: plain()
      }
    }
    closeOpenMarks()
    return String(output)
  }

  private func run(at start: Int, of mark: Character) -> Int {
    characters[start...].prefix { $0 == mark }.count
  }

  private mutating func plain() {
    output.append(characters[index])
    index += 1
  }

  private mutating func escaped() {
    plain()
    if index < characters.count { plain() }
  }

  private mutating func code() {
    let length = run(at: index, of: "`")
    let ticks = Array(repeating: Character("`"), count: length)
    var end = index + length
    while end < characters.count {
      let next = run(at: end, of: "`")
      if next == length { break }
      end += max(next, 1)
    }
    if end < characters.count {
      output += characters[index..<(end + length)]
      index = end + length
      return
    }
    let rest = characters[(index + length)...]
    if rest.contains(where: { !$0.isWhitespace && $0 != "`" }) {
      output += ticks + Self.trimmedEnd(Array(rest)) + ticks
    }
    index = characters.count
  }

  private mutating func link() {
    let isImage = characters[index] == "!"
    guard !isImage || (index + 1 < characters.count && characters[index + 1] == "[") else {
      plain()
      return
    }
    switch LinkScan(characters, from: isImage ? index + 1 : index) {
    case .whole(let end):
      output += characters[index..<end]
      index = end
    case .words(let range):
      if !isImage { output += characters[range] }
      index = characters.count
    case .partial(let from):
      index = isImage ? characters.count : from
    }
  }

  private mutating func tag() {
    let next = index + 1 < characters.count ? characters[index + 1] : " "
    if characters[index...].contains(">") || !(next.isLetter || next == "/" || next == "!") {
      plain()
    } else {
      index = characters.count
    }
  }

  private mutating func mark(_ character: Character) {
    let length = run(at: index, of: character)
    let mark = String(repeating: character, count: length)
    let before = output.last ?? " "
    let after = index + length < characters.count ? characters[index + length] : " "
    let isUnderscore = character == "_"
    let canClose = !before.isWhitespace && !(isUnderscore && (after.isLetter || after.isNumber))
    let canOpen = !after.isWhitespace && !(isUnderscore && (before.isLetter || before.isNumber))
    if canClose, let match = open.lastIndex(where: { $0.mark == mark }) {
      open.removeSubrange(match...)
      output += Array(mark)
    } else if canOpen, character != "~" || length == 2 {
      open.append((mark, output.count))
      output += Array(mark)
    } else if index + length < characters.count {
      output += Array(mark)
    }
    index += length
  }

  private mutating func closeOpenMarks() {
    for item in open.reversed() {
      output = Self.trimmedEnd(output)
      if output.count <= item.at + item.mark.count {
        output.removeSubrange(min(item.at, output.count)...)
      } else {
        output += Array(item.mark)
      }
    }
  }

  private static func trimmedEnd(_ characters: [Character]) -> [Character] {
    var end = characters.count
    while end > 0, characters[end - 1].isWhitespace { end -= 1 }
    return Array(characters[..<end])
  }

  private enum LinkScan {
    case whole(end: Int)
    /// The words are whole and the address is not.
    case words(Range<Int>)
    /// Still inside the words: they are read on from here.
    case partial(from: Int)

    init(_ characters: [Character], from start: Int) {
      var depth = 0
      var close = start
      while close < characters.count {
        if characters[close] == "\\" {
          close += 2
          continue
        }
        if characters[close] == "[" { depth += 1 }
        if characters[close] == "]" {
          depth -= 1
          if depth == 0 { break }
        }
        close += 1
      }
      guard close < characters.count else {
        self = .partial(from: start + 1)
        return
      }
      guard close + 1 < characters.count else {
        self = .words((start + 1)..<close)
        return
      }
      guard characters[close + 1] == "(" else {
        self = .whole(end: close + 1)
        return
      }
      if let end = characters[(close + 1)...].firstIndex(of: ")") {
        self = .whole(end: end + 1)
      } else {
        self = .words((start + 1)..<close)
      }
    }
  }
}
