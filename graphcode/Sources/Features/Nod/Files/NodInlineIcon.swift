import AppKit

/// An icon in a line of text. Its room is a character that a copy leaves out.
enum NodInlineIcon: String {
  case code = "doc"
  case document = "doc.text"
  case folder = "folder"
  case image = "photo"
  case outside = "lock"
  case missing = "questionmark.folder"
  case pullRequest = "arrow.triangle.pull"
  case loop = "bubble.left"
  case warning = "exclamationmark.triangle"

  init(_ file: NodFoundFile) {
    switch (file.place, file.kind) {
    case (.outside, _): self = .outside
    case (.missing, _): self = .missing
    case (_, .code): self = .code
    case (_, .document): self = .document
    case (_, .image): self = .image
    case (_, .folder): self = .folder
    }
  }

  func room(
    _ attributes: [NSAttributedString.Key: Any], colour: NSColor, size: CGFloat, gap: CGFloat = 4
  ) -> NSAttributedString {
    let space = "\u{2003}"
    var attributes = attributes
    let width = (space as NSString).size(withAttributes: [.font: attributes[.font] as Any]).width
    attributes[.kern] = size + gap - width
    attributes[.nodIcon] = rawValue
    attributes[.foregroundColor] = colour
    attributes[.nodCopyAs] = attributes[.nodCopyAs] ?? ""
    return NSAttributedString(string: space, attributes: attributes)
  }

  @MainActor private static var drawn: [String: NSImage] = [:]

  @MainActor
  static func image(_ symbol: String, size: CGFloat, colour: NSColor) -> NSImage? {
    let key = "\(symbol) \(size) \(colour.hashValue)"
    if let image = drawn[key] { return image }
    let look = NSImage.SymbolConfiguration(pointSize: size, weight: .regular)
      .applying(.init(paletteColors: [colour]))
    let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
      .withSymbolConfiguration(look)
    drawn[key] = image
    return image
  }
}

extension NSAttributedString {
  /// A chip for a file: icon, name, lines, and a word when there is something to say.
  static func nodFileChip(
    _ file: NodFoundFile, text: String, project: String, base: [Key: Any], size: CGFloat,
    isBold: Bool
  ) -> NSAttributedString {
    var attributes = base
    let codeSize = max(
      NodTokens.Typography.smallest, size * NodTokens.Typography.inlineCodeScale)
    attributes[.font] = NSFont.monospacedSystemFont(
      ofSize: codeSize, weight: isBold ? .semibold : .regular)
    attributes[.foregroundColor] = file.place == .missing ? NodInk.secondary : NodInk.strong
    attributes[.nodChip] = text
    attributes[.nodFile] = file.address
    attributes[.nodCopyAs] = text
    attributes[.cursor] = NSCursor.pointingHand
    attributes[.strikethroughStyle] = nil

    let result = NSMutableAttributedString()
    result.append(NodMarkdownBuilder.chipPadding(attributes, copiedAs: text))
    result.append(
      NodInlineIcon(file).room(attributes, colour: NodInk.secondary, size: codeSize - 1))
    var name = attributes
    if file.place == .missing {
      name[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
    }
    result.append(
      NSAttributedString(string: Self.shortened(file.shown, limit: 40), attributes: name))
    var quiet = attributes
    quiet[.foregroundColor] = NodInk.secondary
    if let lines = NodFileReference(path: file.path, lines: file.lines).lineLabel {
      result.append(NSAttributedString(string: lines, attributes: quiet))
    }
    if let note = file.note(project: project) {
      quiet[.font] = NSFont.systemFont(ofSize: max(12, codeSize - 1))
      result.append(NSAttributedString(string: "\u{00A0}\u{00A0}" + note, attributes: quiet))
    }
    result.append(NodMarkdownBuilder.chipPadding(attributes, copiedAs: text))
    return result
  }

  /// `LoopWorkspace…NodLayer.swift`: a long name keeps both of its ends.
  static func shortened(_ name: String, limit: Int) -> String {
    guard name.count > limit else { return name }
    let half = (limit - 1) / 2
    return name.prefix(limit - 1 - half) + "…" + name.suffix(half)
  }
}
