import AppKit

/// One block of code as the chat draws it, coloured and laid out ahead of time.
struct NodCodeBlock: Equatable {
  var language: String?
  /// A file name written beside the language, or found in a diff's own header.
  var file: String?
  /// Exactly what a copy takes.
  var source: String
  var text: NSAttributedString
  /// Still arriving, so it cannot be copied yet.
  var isOpen = false
  var isBrokenTable = false

  /// `swift`, or `diff, NodStyle.swift`.
  var title: String {
    if isBrokenTable { return "text, could not be read as a table" }
    return [language ?? "text", file].compactMap(\.self).joined(separator: ", ")
  }

  var longestLine: Int {
    source.split(separator: "\n").map(\.count).max() ?? 0
  }

  init(info: String?, source: String, style: NodMarkdownStyle, isOpen: Bool = false) {
    let words = (info ?? "").split(whereSeparator: \.isWhitespace).map(String.init)
    isBrokenTable = info == NodMarkdownSource.brokenTableInfo
    language = isBrokenTable ? nil : words.first
    file = isBrokenTable ? nil : words.dropFirst().first { $0.contains(".") || $0.contains("/") }
    self.source = source
    self.isOpen = isOpen
    if language == "diff" || language == "patch" {
      let diff = NodDiffLines(source)
      file = file ?? diff.file
      text = diff.attributed(style: style)
    } else {
      let result = NSMutableAttributedString(
        string: source, attributes: Self.attributes(style, colour: NodInk.body))
      NodCodeColours.colour(result, language: language)
      text = result
    }
    if isOpen { text = text.withCaret(in: style.code) }
  }

  static func attributes(_ style: NodMarkdownStyle, colour: NSColor)
    -> [NSAttributedString.Key: Any]
  {
    [
      .font: style.code.nsFont, .foregroundColor: colour,
      .paragraphStyle: NSAttributedString.nodParagraph(style.code),
    ]
  }
}

extension NSAttributedString {
  /// The block that marks where text is still arriving.
  func withCaret(in style: NodTokens.TextStyle) -> NSAttributedString {
    let result = NSMutableAttributedString(attributedString: self)
    var attributes = length > 0 ? self.attributes(at: length - 1, effectiveRange: nil) : [:]
    for key in [
      NSAttributedString.Key.nodChip, .link, .nodFile, .nodIcon, .cursor, .kern, .underlineStyle,
      .strikethroughStyle,
    ] {
      attributes[key] = nil
    }
    attributes[.font] = attributes[.font] ?? style.nsFont
    attributes[.paragraphStyle] = attributes[.paragraphStyle] ?? Self.nodParagraph(style)
    attributes[.nodCaret] = true
    attributes[.nodCopyAs] = ""
    result.append(NSAttributedString(string: "\u{2007}", attributes: attributes))
    return result
  }
}

/// A diff's lines with the numbers its range headers give them.
struct NodDiffLines: Equatable {
  enum Kind { case added, removed, context, header }

  struct Line: Equatable {
    var kind: Kind
    var number: Int?
    var text: String
  }

  private(set) var lines: [Line] = []
  private(set) var file: String?

  init(_ source: String) {
    var old: Int?
    var new: Int?
    for line in source.components(separatedBy: "\n") {
      if line.hasPrefix("+++ ") || line.hasPrefix("--- ") {
        let path = line.dropFirst(4).split(separator: "\t").first.map(String.init) ?? ""
        if path != "/dev/null" { file = (path as NSString).lastPathComponent }
      } else if line.hasPrefix("diff --git") || line.hasPrefix("index ") {
        continue
      } else if line.hasPrefix("@@") {
        let starts = line.split(separator: " ").dropFirst().prefix(2).map {
          Int($0.dropFirst().prefix(while: \.isNumber))
        }
        old = starts.first ?? nil
        new = starts.last ?? nil
        if !lines.isEmpty { lines.append(Line(kind: .header, number: nil, text: "⋯")) }
      } else if line.hasPrefix("+") {
        lines.append(Line(kind: .added, number: new, text: String(line.dropFirst())))
        new = new.map { $0 + 1 }
      } else if line.hasPrefix("-") {
        lines.append(Line(kind: .removed, number: old, text: String(line.dropFirst())))
        old = old.map { $0 + 1 }
      } else {
        let text = line.hasPrefix(" ") ? String(line.dropFirst()) : line
        lines.append(Line(kind: .context, number: new, text: text))
        old = old.map { $0 + 1 }
        new = new.map { $0 + 1 }
      }
    }
  }

  func attributed(style: NodMarkdownStyle, colours: Bool = true) -> NSAttributedString {
    let result = NSMutableAttributedString()
    let hasNumbers = lines.contains { $0.number != nil }
    let digits = max(lines.compactMap(\.number).max().map { String($0).count } ?? 0, 2)
    for (index, line) in lines.enumerated() {
      let ink: NSColor
      var fill: NSColor?
      let sign: String
      switch line.kind {
      case .added: (ink, fill, sign) = (NodInk.added, NodInk.addedFill, "+")
      case .removed: (ink, fill, sign) = (NodInk.removed, NodInk.removedFill, "−")
      case .context, .header: (ink, fill, sign) = (NodInk.secondary, nil, " ")
      }
      var attributes = NodCodeBlock.attributes(style, colour: ink)
      if let fill { attributes[.nodLineFill] = fill }
      var gutter = attributes
      gutter[.nodCopyAs] = line.kind == .added ? "+" : line.kind == .removed ? "-" : " "
      if fill == nil { gutter[.foregroundColor] = NodInk.quiet }
      let number = line.number.map(String.init) ?? ""
      let column =
        hasNumbers
        ? String(repeating: " ", count: digits - number.count) + number + "  " : ""
      result.append(NSAttributedString(string: "\(column)\(sign)  ", attributes: gutter))
      let ending = index < lines.count - 1 ? "\n" : ""
      result.append(NSAttributedString(string: line.text + ending, attributes: attributes))
    }
    return result
  }
}
