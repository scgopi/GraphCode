import AppKit

/// Colours for code: words the language owns, text in quotes, and the names of types and
/// functions. It reads no grammar, so it stays quick while a reply arrives and is never far
/// wrong in a language it does not know.
enum NodCodeColours {
  private static let keywords: Set<String> = [
    "actor", "and", "as", "async", "await", "break", "case", "catch", "class", "const",
    "continue", "def", "default", "defer", "do", "done", "echo", "elif", "else", "enum", "esac",
    "except", "export", "extends", "extension", "false", "fi", "final", "finally", "fn", "for",
    "from", "func", "function", "guard", "if", "impl", "import", "in", "init", "interface", "is",
    "lambda", "let", "match", "mut", "new", "nil", "none", "None", "not", "null", "or",
    "package", "private", "protocol", "pub", "public", "raise", "return", "select", "self",
    "Self", "some", "static", "struct", "super", "switch", "then", "this", "throw", "throws",
    "true", "True", "False", "try", "type", "typealias", "use", "var", "void", "where", "while",
    "with", "yield",
  ]
  private static let sqlKeywords: Set<String> = [
    "alter", "and", "as", "by", "create", "delete", "desc", "drop", "from", "group", "having",
    "in", "index", "insert", "into", "is", "join", "left", "limit", "not", "null", "on", "or",
    "order", "primary", "key", "select", "set", "table", "update", "values", "where", "with",
  ]
  private static let hashComments: Set<String> = [
    "sh", "bash", "zsh", "shell", "console", "python", "py", "ruby", "rb", "yaml", "yml", "toml",
    "make", "makefile", "dockerfile", "perl", "r",
  ]
  private static let uncoloured: Set<String> = [
    "text", "txt", "plain", "plaintext", "output", "log", "json", "jsonl", "csv", "markdown", "md",
  ]
  /// Past this a block is shown without colours rather than late.
  private static let limit = 60_000

  private static let slashTokens = pattern(comment: #"//[^\n]*|/\*[\s\S]*?(?:\*/|\z)"#)
  private static let hashTokens = pattern(comment: #"(?<![^\s])#[^\n]*"#)
  private static let sqlTokens = pattern(comment: #"--[^\n]*|/\*[\s\S]*?(?:\*/|\z)"#)

  private static func pattern(comment: String) -> NSRegularExpression? {
    try? NSRegularExpression(
      pattern: "(\(comment))"
        + #"|("(?:\\.|[^"\\\n])*"?|'(?:\\.|[^'\\\n])*'|`(?:\\.|[^`\\])*`)"#
        + #"|(\b[A-Za-z_]\w*\b)(\()?"#)
  }

  static func colour(_ result: NSMutableAttributedString, language: String?) {
    // A block that names no language is most often output, where a coloured word means nothing.
    guard let language = language?.lowercased(), !uncoloured.contains(language),
      result.length < limit
    else { return }
    let text = result.string as NSString
    let isSQL = language == "sql"
    let expression =
      isSQL ? sqlTokens : hashComments.contains(language) ? hashTokens : slashTokens
    expression?.enumerateMatches(
      in: result.string, range: NSRange(location: 0, length: text.length)
    ) { match, _, _ in
      guard let match else { return }
      func paint(_ colour: NSColor, _ range: NSRange) {
        result.addAttribute(.foregroundColor, value: colour, range: range)
      }
      if match.range(at: 1).location != NSNotFound {
        paint(NodInk.quiet, match.range(at: 1))
      } else if match.range(at: 2).location != NSNotFound {
        paint(NodInk.string, match.range(at: 2))
      } else {
        let range = match.range(at: 3)
        let word = text.substring(with: range)
        let isCall = match.range(at: 4).location != NSNotFound
        if isSQL ? sqlKeywords.contains(word.lowercased()) : keywords.contains(word) {
          paint(NodInk.keyword, range)
        } else if isCall
          || (word.first?.isUppercase == true && word.contains(where: \.isLowercase))
        {
          paint(NodInk.type, range)
        }
      }
    }
  }
}
