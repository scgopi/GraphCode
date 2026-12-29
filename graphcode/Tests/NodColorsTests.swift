import AppKit
import SwiftUI
import Testing

@testable import graphcode

/// The blues, and that the words on them can be read.
@MainActor
struct NodColorsTests {
  private typealias Palette = NodTokens.Palette

  private func parts(_ color: NSColor) throws -> [Double] {
    let color = try #require(color.usingColorSpace(.sRGB))
    return [color.redComponent, color.greenComponent, color.blueComponent].map(Double.init)
  }

  private func hex(_ color: Color) throws -> String {
    try parts(NSColor(color)).map { String(format: "%02X", Int(($0 * 255).rounded())) }.joined()
  }

  /// WCAG 2.
  private func contrast(_ words: NSColor, _ fill: NSColor) throws -> Double {
    func light(_ color: NSColor) throws -> Double {
      let linear = try parts(color).map {
        $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4)
      }
      return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
    }
    let (one, two) = (try light(words), try light(fill))
    return (max(one, two) + 0.05) / (min(one, two) + 0.05)
  }

  @Test
  func theBluesAreTheDesigns() throws {
    let blues = [
      Palette.actionFill, Palette.textLink, Palette.surfaceSelected, Palette.surfaceTinted,
      Palette.actionFillHover, Palette.actionFillPressed,
    ]
    #expect(
      try blues.map(hex) == ["4DA6FF", "8FCBFF", "1F5FA6", "1A4068", "6FB8FF", "93CAFF"])
  }

  @Test
  func wordsOnBlueCanBeRead() throws {
    let pairs: [(String, Color, Color)] = [
      ("name on a marked row", Palette.textStrong, Palette.surfaceSelected),
      ("small words and the arrow on a marked row", Palette.textBody, Palette.surfaceSelected),
      ("lines added on a marked row", Palette.textAdded, Palette.surfaceSelected),
      ("lines removed on a marked row", Palette.textRemovedOnSelected, Palette.surfaceSelected),
      ("answer", Palette.textStrong, Palette.surfaceTinted),
      ("line number", Palette.textBody, Palette.surfaceTinted),
      ("link on a tinted button", Palette.textLink, Palette.surfaceTinted),
      ("keyword", Palette.codeKeyword, Palette.surfaceTinted),
      ("string", Palette.codeString, Palette.surfaceTinted),
      ("type", Palette.codeType, Palette.surfaceTinted),
      ("button", Palette.actionOnFill, Palette.actionFill),
      ("button under the pointer", Palette.actionOnFill, Palette.actionFillHover),
      ("button pressed", Palette.actionOnFill, Palette.actionFillPressed),
      ("link", Palette.textLink, Palette.surfaceGround),
      ("link on a card", Palette.textLink, Palette.surfaceRaised),
    ]
    for (name, words, fill) in pairs {
      let found = try contrast(NSColor(words), NSColor(fill))
      #expect(found >= 4.5, "\(name): \(found)")
    }
    for words in [NodInk.strong, NodInk.body, NodInk.link] {
      let found = try contrast(words, NodInk.selectedCell)
      #expect(found >= 4.5, "in a selected table cell: \(found)")
    }
  }

  /// A link keeps its own colour while it is selected, unless the selection has one.
  @Test
  func aSelectedLinkCanBeRead() throws {
    let text = NSMutableAttributedString(
      string: "IIIIIIIIII",
      attributes: [.font: NSFont.systemFont(ofSize: 40, weight: .black)])
    text.addAttribute(
      .link, value: "https://example.com", range: NSRange(location: 0, length: text.length))
    let view = NodTextView.make()
    view.frame = CGRect(x: 0, y: 0, width: 300, height: 60)
    view.set(text)
    let window = ActiveWindow(
      contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = view
    window.makeFirstResponder(view)
    view.setSelectedRange(NSRange(location: 0, length: text.length))
    let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
    view.cacheDisplay(in: view.bounds, to: image)

    let letters = try count(NSColor(Palette.textStrong), in: image)
    let links = try count(NSColor(Palette.textLink), in: image)
    #expect(letters > 100 && links == 0)
  }

  /// Also in one that is cut.
  @Test(arguments: [0, 1])
  func aLinkInATableCellHasTheLinkColour(lines: Int) throws {
    let text = NSMutableAttributedString(
      string: "IIIIIIIIII and more words than fit",
      attributes: [
        .font: NSFont.systemFont(ofSize: 40, weight: .black), .foregroundColor: NodInk.body,
      ])
    text.addAttributes(
      [.link: "https://example.com", .foregroundColor: NodInk.link],
      range: NSRange(location: 0, length: 10))
    let cell = NodTextLayout(text, width: 300, lines: lines)
    if lines > 0 { cell.cut() }
    #expect(cell.isCut == (lines > 0))
    #expect(cell.address(at: NSPoint(x: 20, y: 20)) == "https://example.com")

    let view = CellView(frame: CGRect(x: 0, y: 0, width: 300, height: 60))
    view.appearance = NSAppearance(named: .darkAqua)
    view.cell = cell
    let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
    view.cacheDisplay(in: view.bounds, to: image)
    #expect(try count(NodInk.link, in: image) > 100)
    #expect(try count(.linkColor, in: image, under: view.effectiveAppearance) == 0)
  }

  private func count(
    _ wanted: NSColor, in image: NSBitmapImageRep, under appearance: NSAppearance? = nil
  ) throws -> Int {
    var shown = wanted
    appearance?.performAsCurrentDrawingAppearance {
      shown = NSColor(cgColor: wanted.cgColor) ?? wanted
    }
    let wanted = try parts(shown)
    var found = 0
    for y in stride(from: 0, to: image.pixelsHigh, by: 4) {
      for x in 0..<image.pixelsWide {
        guard let color = image.colorAt(x: x, y: y), color.alphaComponent > 0.99 else { continue }
        if zip(try parts(color), wanted).allSatisfy({ abs($0 - $1) < 0.05 }) { found += 1 }
      }
    }
    return found
  }

  private final class CellView: NSView {
    var cell: NodTextLayout?
    override var isFlipped: Bool { true }
    override func draw(_ dirty: NSRect) { cell?.draw(at: .zero) }
  }

  /// Any other window draws the system's grey selection.
  private final class ActiveWindow: NSWindow {
    override var isKeyWindow: Bool { true }
  }
}
