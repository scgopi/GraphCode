import AppKit
import SwiftUI
import Testing

@testable import graphcode

/// The colours of what a person can press or type in, and that the words on them can be read.
@MainActor
struct NodColorsTests {
  private typealias Palette = NodTokens.Palette

  private func parts(_ color: NSColor) throws -> [Double] {
    let color = try #require(color.usingColorSpace(.sRGB))
    return [color.redComponent, color.greenComponent, color.blueComponent].map(Double.init)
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
  func graysHaveNoTint() throws {
    let grays = [
      Palette.textStrong, Palette.textBody, Palette.textSecondary, Palette.textQuiet,
      Palette.surfaceGround, Palette.surfaceSidebar, Palette.surfaceRaised, Palette.surfaceMenu,
      Palette.surfaceBox, Palette.surfaceControl, Palette.surfacePressed, Palette.surfaceQuietHover,
      Palette.lineQuiet, Palette.lineStrong,
      Palette.actionFill, Palette.textLink, Palette.surfaceSelected, Palette.surfaceTinted,
      Palette.actionFillHover, Palette.actionFillPressed, Palette.actionOnFill,
      Palette.lineTyping, Palette.lineBoxTyping, Palette.focusRing,
    ]
    for gray in grays.map({ NSColor($0) }) + [NodMarks.hit] {
      let levels = try parts(gray)
      let highest = try #require(levels.max())
      let lowest = try #require(levels.min())
      #expect(highest - lowest < 0.002, "\(levels) has a tint")
    }
  }

  /// An answer is read for longer than anything else here, and bold words in it still stand out.
  @Test
  func answersAreBright() throws {
    let answer = try contrast(NSColor(Palette.textBody), NSColor(Palette.surfaceGround))
    let bold = try contrast(NSColor(Palette.textStrong), NSColor(Palette.surfaceGround))
    #expect(answer >= 15)
    #expect(bold >= answer + 2)
  }

  /// WCAG 2 asks 3 to 1 of a line that says where the keyboard is.
  @Test
  func theKeyboardCanBeFound() throws {
    for fill in [Palette.surfaceGround, Palette.surfaceBox, Palette.surfaceMenu] {
      #expect(try contrast(NSColor(Palette.lineTyping), NSColor(fill)) >= 3)
      #expect(try contrast(NSColor(Palette.focusRing), NSColor(fill)) >= 3)
    }
  }

  /// Each kind of surface is a step lighter than the one it sits on. No shadow says it.
  @Test
  func boxesAreLifted() throws {
    let ground = NSColor(Palette.surfaceGround)
    let steps = try [Palette.surfaceRaised, Palette.surfaceBox, Palette.surfaceMenu].map {
      try contrast(NSColor($0), ground)
    }
    #expect(steps == steps.sorted())
    #expect(steps[0] >= 1.15)
    #expect(steps[1] >= 1.25)
    #expect(steps[2] >= steps[1] * 1.1)
    #expect(try contrast(NSColor(Palette.lineBoxTyping), ground) >= 3)
  }

  /// A changed line must show against the card around it, and its number and words on it.
  @Test
  func changedLinesStandOut() throws {
    let pairs = [
      (Palette.surfaceAdded, Palette.textAdded), (Palette.surfaceRemoved, Palette.textRemoved),
    ]
    for (fill, words) in pairs {
      #expect(try contrast(NSColor(fill), NSColor(Palette.surfaceBox)) >= 1.2)
      #expect(try contrast(NSColor(words), NSColor(fill)) >= 4.5)
      #expect(try contrast(NSColor(Palette.textQuiet), NSColor(fill)) >= 4.5)
    }
  }

  @Test
  func wordsOnAFillCanBeRead() throws {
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
      ("link on a card", Palette.textLink, Palette.surfaceBox),
      ("quiet words on a menu", Palette.textQuiet, Palette.surfaceMenu),
      ("orange words on a card", Palette.textNeedsYou, Palette.surfaceBox),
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

    // A link has the colour of strong words, so only the system's blue can be told apart.
    #expect(try count(NSColor(Palette.textStrong), in: image) > 100)
    #expect(try count(.linkColor, in: image, under: view.effectiveAppearance) == 0)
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
