import AppKit
import GraphcodeKit
import SwiftUI

/// Fills of a control in the model menu. A ring says where the keyboard is.
struct NodPickerFill: ButtonStyle {
  var normal = Color.clear
  var hover = NodTokens.Palette.surfaceControl
  var pressed = NodTokens.Palette.surfacePressed
  var radius: CGFloat = 7
  var hasRing = false

  func makeBody(configuration: Configuration) -> some View {
    NodPickerFillBody(configuration: configuration, style: self)
  }
}

extension NodPickerFill {
  /// One of a strip, such as the thinking levels.
  static func segment(isOn: Bool, isEnabled: Bool, hasRing: Bool) -> NodPickerFill {
    NodPickerFill(
      normal: !isOn
        ? .clear
        : isEnabled ? NodTokens.Palette.surfaceTinted : NodTokens.Palette.surfaceControl,
      hover: isOn ? NodTokens.Palette.surfaceTinted : NodTokens.Palette.surfaceControl,
      radius: 6, hasRing: hasRing && isOn)
  }
}

private struct NodPickerFillBody: View {
  let configuration: ButtonStyle.Configuration
  let style: NodPickerFill

  @Environment(\.isEnabled) private var isEnabled
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var isHovering = false

  private var fill: Color {
    guard isEnabled else { return style.normal }
    return configuration.isPressed ? style.pressed : isHovering ? style.hover : style.normal
  }

  var body: some View {
    configuration.label
      .background(RoundedRectangle(cornerRadius: style.radius).fill(fill))
      .animation(reduceMotion ? nil : .easeOut(duration: 0.08), value: fill)
      .nodRing(style.hasRing, radius: style.radius)
      .contentShape(Rectangle())
      .onHover { isHovering = $0 }
  }
}

extension View {
  /// `isTyping` for the search, where a caret says the rest.
  func nodRing(
    _ isOn: Bool, radius: CGFloat, outside: CGFloat = 0, isTyping: Bool = false
  ) -> some View {
    overlay {
      if isOn {
        RoundedRectangle(cornerRadius: radius + outside)
          .strokeBorder(isTyping ? NodStyle.typing : NodStyle.focus, lineWidth: isTyping ? 1 : 2)
          .padding(-outside)
      }
    }
  }
}

/// The menu's buttons: light for the one thing to do, quiet beside it.
struct NodPickerButton: View {
  let title: String
  var isMain = false
  var opensPage = false
  var hasRing = false
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      HStack(spacing: 6) {
        Text(title)
        if opensPage { NodOpensPage() }
      }
      .font(.nod(size: 12.5, weight: isMain ? .semibold : .medium))
      .foregroundStyle(isMain ? NodTokens.Palette.actionOnFill : NodStyle.ink)
      .padding(.horizontal, isMain ? 12 : 11)
      .frame(minHeight: 28)
    }
    .buttonStyle(style)
    .nodRing(hasRing && isMain, radius: 6, outside: 3)
    .fixedSize()
  }

  private var style: NodPickerFill {
    isMain
      ? NodPickerFill(
        normal: NodTokens.Palette.actionFill, hover: NodTokens.Palette.actionFillHover,
        pressed: NodTokens.Palette.actionFillPressed, radius: 6)
      : NodPickerFill(
        normal: NodTokens.Palette.surfaceTinted, hover: NodTokens.Palette.surfaceQuietHover,
        radius: 6, hasRing: hasRing)
  }
}

/// Says that a page opens in the browser.
private struct NodOpensPage: View {
  var body: some View {
    Path { path in
      path.move(to: CGPoint(x: 4.5, y: 2.5))
      path.addLine(to: CGPoint(x: 1.5, y: 2.5))
      path.addLine(to: CGPoint(x: 1.5, y: 10.5))
      path.addLine(to: CGPoint(x: 9.5, y: 10.5))
      path.addLine(to: CGPoint(x: 9.5, y: 7.5))
      path.move(to: CGPoint(x: 6.5, y: 1.5))
      path.addLine(to: CGPoint(x: 10.5, y: 1.5))
      path.addLine(to: CGPoint(x: 10.5, y: 5.5))
      path.move(to: CGPoint(x: 10.5, y: 1.5))
      path.addLine(to: CGPoint(x: 5.5, y: 6.5))
    }
    .stroke(style: StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round))
    .frame(width: 12, height: 12)
    .accessibilityHidden(true)
  }
}

struct NodPickerLink: View {
  let title: String
  var opensPage = false
  var hasRing = false
  let action: () -> Void

  @State private var isHovering = false

  var body: some View {
    Button(action: action) {
      HStack(spacing: 4) {
        Text(title).underline(isHovering)
        if opensPage { NodOpensPage() }
      }
      .font(.nod(size: 12.5, weight: .medium))
      .foregroundStyle(NodStyle.actionInk)
    }
    .buttonStyle(.plain)
    .nodRing(hasRing, radius: 4, outside: 3)
    .onHover { isHovering = $0 }
  }
}

/// Shares out the free width evenly, so a wider word keeps a wider button.
struct NodSharedRow: Layout {
  var spacing: CGFloat = 2

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
    let ideal = sizes.map(\.width).reduce(spacing * CGFloat(max(subviews.count - 1, 0)), +)
    return CGSize(width: proposal.width ?? ideal, height: sizes.map(\.height).max() ?? 0)
  }

  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) {
    guard !subviews.isEmpty else { return }
    let widths = subviews.map { $0.sizeThatFits(.unspecified).width }
    let gaps = spacing * CGFloat(subviews.count - 1)
    let extra = (bounds.width - gaps - widths.reduce(0, +)) / CGFloat(subviews.count)
    var x = bounds.minX
    for (subview, ideal) in zip(subviews, widths) {
      let width = max(ideal + extra, 0)
      subview.place(
        at: CGPoint(x: x, y: bounds.minY), proposal: .init(width: width, height: bounds.height))
      x += width + spacing
    }
  }
}

/// AppKit's field, because SwiftUI's cannot take the keyboard off a Ghostty surface, and because
/// the arrows, Return and Tab arrive here as commands.
struct NodPickerSearchField: NSViewRepresentable {
  let text: String
  let onChange: (String) -> Void
  let onKey: (NodPickerModel.Key) -> Bool

  func makeCoordinator() -> Coordinator { Coordinator(self) }

  func makeNSView(context: Context) -> NSTextField {
    let field = Field()
    field.delegate = context.coordinator
    field.isBordered = false
    field.drawsBackground = false
    field.focusRingType = .none
    field.usesSingleLineMode = true
    field.cell?.isScrollable = true
    field.setAccessibilityLabel("Search all models")
    return field
  }

  func updateNSView(_ field: NSTextField, context: Context) {
    context.coordinator.parent = self
    let font = NSFont.systemFont(ofSize: NodTextSize.shared.scaled(13))
    field.font = font
    field.textColor = NSColor(NodStyle.ink)
    field.placeholderAttributedString = NSAttributedString(
      string: "Search all models",
      attributes: [.font: font, .foregroundColor: NSColor(NodStyle.secondary)])
    if field.stringValue != text { field.stringValue = text }
  }

  private final class Field: NSTextField {
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      window?.initialFirstResponder = self
      if window?.canBecomeKey == true { window?.makeFirstResponder(self) }
    }

    override func becomeFirstResponder() -> Bool {
      let became = super.becomeFirstResponder()
      (currentEditor() as? NSTextView)?.insertionPointColor = NSColor(NodStyle.action)
      return became
    }
  }

  final class Coordinator: NSObject, NSTextFieldDelegate {
    var parent: NodPickerSearchField

    init(_ parent: NodPickerSearchField) { self.parent = parent }

    func controlTextDidChange(_ notification: Notification) {
      guard let field = notification.object as? NSTextField else { return }
      parent.onChange(field.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector)
      -> Bool
    {
      // An input method that is composing keeps its keys.
      guard !textView.hasMarkedText(), let key = Self.key(selector) else { return false }
      return parent.onKey(key)
    }

    static func key(_ selector: Selector) -> NodPickerModel.Key? {
      switch selector {
      case #selector(NSResponder.moveUp): return .up
      case #selector(NSResponder.moveDown): return .down
      case #selector(NSResponder.moveLeft): return .left
      case #selector(NSResponder.moveRight): return .right
      case #selector(NSResponder.insertTab): return .tab
      case #selector(NSResponder.insertBacktab): return .backTab
      case #selector(NSResponder.insertNewline): return .enter
      case #selector(NSResponder.insertNewlineIgnoringFieldEditor): return .optionEnter
      case #selector(NSResponder.cancelOperation): return .escape
      default: return nil
      }
    }
  }
}
