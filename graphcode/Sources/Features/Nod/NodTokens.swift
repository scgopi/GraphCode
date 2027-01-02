import AppKit
import SwiftUI

/// Nod's design values, named by role. Dark theme only: a light theme gives each colour
/// a second value and changes nothing else.
enum NodTokens {
  enum Palette {
    /// The grays have no tint, so that orange, red and green are the only colours of the chat.
    static let textStrong = Color(nodHex: 0xF3F3F3)
    static let textBody = Color(nodHex: 0xE3E3E3)
    static let textSecondary = Color(nodHex: 0xA9A9A9)
    static let textQuiet = Color(nodHex: 0x9C9C9C)
    static let textLink = Color(nodHex: 0xF3F3F3)
    static let textNeedsYou = Color(nodHex: 0xFFBE5C)
    static let textAdded = Color(nodHex: 0xA6F0B8)
    static let textRemoved = Color(nodHex: 0xFFB3AE)
    /// On `surfaceSelected`, where `textRemoved` is too faint.
    static let textRemovedOnSelected = Color(nodHex: 0xFFD9D6)
    static let codeKeyword = Color(nodHex: 0xC3B4EA)
    static let codeString = Color(nodHex: 0xA9CFAE)
    static let codeType = Color(nodHex: 0xE0CD9E)
    static let surfaceGround = Color(nodHex: 0x0C0C0C)
    static let surfaceSidebar = Color(nodHex: 0x121212)
    /// Three steps up from the ground: what was said and code, a box to answer or type in, a menu.
    static let surfaceRaised = Color(nodHex: 0x1E1E1E)
    static let surfaceBox = Color(nodHex: 0x242424)
    static let surfaceMenu = Color(nodHex: 0x2C2C2C)
    static let surfaceControl = Color(nodHex: 0x333333)
    static let surfaceAdded = Color(nodHex: 0x1A3A26)
    static let surfaceRemoved = Color(nodHex: 0x4F2725)
    static let surfaceTinted = Color(nodHex: 0x464646)
    static let surfaceSelected = Color(nodHex: 0x5A5A5A)
    static let lineQuiet = Color(nodHex: 0x363636)
    static let lineStrong = Color(nodHex: 0x383838)
    /// Around a `surfaceBox` the person types in, or whose question their keys answer.
    static let lineBoxTyping = Color(nodHex: 0x616161)
    /// Around a field inside of a box or a menu while the person types in it.
    static let lineTyping = Color(nodHex: 0x7E7E7E)
    /// Around anything else that has the keyboard, and what is chosen among several.
    static let focusRing = Color(nodHex: 0xD9D9D9)
    static let actionFill = Color(nodHex: 0xF3F3F3)
    static let actionOnFill = Color(nodHex: 0x0C0C0C)
    static let actionFillHover = Color(nodHex: 0xFFFFFF)
    static let actionFillPressed = Color(nodHex: 0xD9D9D9)
    static let attentionFill = Color(nodHex: 0xFF9F0A)
    static let attentionOnFill = Color(nodHex: 0x241703)
    static let surfacePressed = Color(nodHex: 0x3E3E3E)
    static let surfaceQuietHover = Color(nodHex: 0x5A5A5A)
  }

  /// The sidebar on the right of a loop, and the quick search over the window.
  enum Sidebar {
    static let ground = Color(nodHex: 0x141414)
    static let field = Color(nodHex: 0x232323)
    static let fieldLine = Color(nodHex: 0x333333)
    static let divider = Color(nodHex: 0x2A2A2A)
    static let attentionRow = Color(nodHex: 0x2B2213)
    static let button = Color(nodHex: 0x373737)
    static let textRead = Color(nodHex: 0xB0B0B0)
    static let bar = Color(nodHex: 0x5C5C5C)
    static let emptyDot = Color(nodHex: 0x8A8A8A)
    static let mark = Color(nodHex: 0x424242)
    static let markChosen = Color(nodHex: 0x666666)
    static let over = Color(nodHex: 0x2C2C2C)
    static let overLine = Color(nodHex: 0x3E3E3E)
    static let overSecondary = Color(nodHex: 0xB0B0B0)
    static let overText = Color(nodHex: 0xC0C0C0)
  }

  /// The square in front of a loop or a chat, by its type.
  enum LoopTypes {
    static let main = Color(nodHex: 0xD3DAE3)
    static let goal = Color(nodHex: 0x25AE7E)
    static let timed = Color(nodHex: 0xD9930F)
    static let turn = Color(nodHex: 0xE0608F)
    static let composite = Color(nodHex: 0x9F95F0)
    static let chip = Color(nodHex: 0x1A1A1A)
    static let chipChosen = Color(nodHex: 0x3A3A3A)
  }

  /// The sidebar on the left of the window.
  enum LeftSidebar {
    static let ground = Color(nodHex: 0x1B1B1B)
    static let tabs = Color(nodHex: 0x282828)
    static let tabOpen = Color(nodHex: 0x424242)
    static let open = Color(nodHex: 0x353535)
    static let hover = Color(nodHex: 0x262626)
    static let divider = Color(nodHex: 0x2C2C2C)
    static let quiet = Color(nodHex: 0x8F8F8F)
  }

  struct TextStyle: Equatable {
    var size: CGFloat
    var lineHeight: CGFloat
    var weight: Font.Weight = .regular
    var design: Font.Design = .default

    var font: Font { .system(size: size, weight: weight, design: design) }

    var nsFont: NSFont {
      let nsWeight: NSFont.Weight =
        weight == .semibold ? .semibold : weight == .medium ? .medium : .regular
      return design == .monospaced
        ? .monospacedSystemFont(ofSize: size, weight: nsWeight)
        : .systemFont(ofSize: size, weight: nsWeight)
    }

    /// SwiftUI adds this between lines, so the font's own line height comes off first.
    var lineSpacing: CGFloat {
      let base = nsFont
      return max(0, lineHeight - (base.ascender - base.descender + base.leading))
    }
  }

  enum Typography {
    /// No words are drawn under this, however small the person sets the text.
    static let smallest: CGFloat = 12
    static let heading1 = TextStyle(size: 22, lineHeight: 28, weight: .semibold)
    static let heading2 = TextStyle(size: 18, lineHeight: 25, weight: .semibold)
    static let heading3 = TextStyle(size: 15, lineHeight: 23, weight: .semibold)
    static let body = TextStyle(size: 14, lineHeight: 22)
    static let cardQuestion = TextStyle(size: 14, lineHeight: 20, weight: .semibold)
    /// What a box holds is quieter than Nod's own answer.
    static let cardText = TextStyle(size: 13, lineHeight: 20)
    static let cardNote = TextStyle(size: 12.5, lineHeight: 18)
    static let tableCell = TextStyle(size: 13, lineHeight: 20)
    static let tableHeader = TextStyle(size: 12, lineHeight: 20, weight: .semibold)
    static let activity = TextStyle(size: 13, lineHeight: 20)
    static let hint = TextStyle(size: 12, lineHeight: 18)
    static let code = TextStyle(size: 12.5, lineHeight: 19, design: .monospaced)
    /// Inline code is this share of the text around it, and never under `smallest`.
    static let inlineCodeScale: CGFloat = 0.875
  }

  enum Width {
    static let block: CGFloat = 740
    static let paragraph = block
    static let minimumPane: CGFloat = 380
    static let rightPanel: CGFloat = 600
    static let sidebar: CGFloat = 248
    static let tabStripHeight: CGFloat = 40
    static let goalLineHeight: CGFloat = 34
    static let button: CGFloat = 26
    static let narrowPaneBelow: CGFloat = 700
    static let compactPaneBelow: CGFloat = 560

    /// The empty space at each side of a pane this wide.
    static func side(forPane width: CGFloat) -> CGFloat {
      if width >= narrowPaneBelow { return 40 }
      return width >= compactPaneBelow ? 28 : 16
    }

    /// The centred column of the chat: text, tables, code, cards and the message box.
    static func column(forPane width: CGFloat) -> CGFloat {
      max(min(block, width - 2 * side(forPane: width)), 120)
    }
  }

  enum Space {
    static let xs: CGFloat = 4
    static let s: CGFloat = 8
    static let m: CGFloat = 14
    static let l: CGFloat = 18
    static let xl: CGFloat = 28
    static let xxl: CGFloat = 36
    static let xxxl: CGFloat = 40
  }

  enum Radius {
    static let chip: CGFloat = 5
    static let button: CGFloat = 7
    static let panel: CGFloat = 10
    static let card: CGFloat = 12
    static let messageBox: CGFloat = 14
  }

  enum Motion {
    static let fold: Double = 0.18
    static let pane: Double = 0.22
    static let fade: Double = 0.15
    static let scroll: Double = 0.25
    static let nodPeriod: Double = 1.6
  }
}

extension Color {
  fileprivate init(nodHex hex: UInt32) {
    self.init(
      .sRGB,
      red: Double((hex >> 16) & 0xFF) / 255,
      green: Double((hex >> 8) & 0xFF) / 255,
      blue: Double(hex & 0xFF) / 255)
  }
}
