import AppKit
import GraphcodeKit
import SwiftUI

/// Holds the open menu in a window of its own: it needs the keyboard, which a view inside the
/// workspace could not take off a terminal, and it must win ⌘1 to ⌘9 from the tabs.
@MainActor
@Observable
final class NodPickerPanel {
  enum Side { case above, below }

  private(set) var model: NodPickerModel?

  /// The message box, or the field of the form, that the menu stands beside.
  @ObservationIgnored weak var anchor: NSView?
  @ObservationIgnored private var window: Window?
  @ObservationIgnored private var onClose: (_ byKey: Bool) -> Void = { _ in }
  @ObservationIgnored private var closingClick: Int?
  @ObservationIgnored private let reducesMotion: () -> Bool

  init(
    reducesMotion: @escaping () -> Bool = {
      NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }
  ) {
    self.reducesMotion = reducesMotion
  }

  var isOpen: Bool { model != nil }

  /// The click on the button that closed the menu must not open it again.
  func isClosingClick(_ event: NSEvent?) -> Bool {
    guard let event, [.leftMouseDown, .leftMouseUp].contains(event.type) else { return false }
    return event.eventNumber == closingClick
  }

  func open(
    _ model: NodPickerModel, side: Side, isNarrow: Bool,
    onClose: @escaping (_ byKey: Bool) -> Void
  ) {
    close(byKey: false)
    self.model = model
    self.onClose = onClose
    guard let anchor, let parent = anchor.window else { return }
    let place = parent.convertToScreen(anchor.convert(anchor.bounds, to: nil))
    // The form is a sheet low in its window, so its menu may reach past it.
    let bounds =
      side == .below
      ? parent.screen?.visibleFrame ?? parent.frame
      : parent.convertToScreen(parent.contentLayoutRect)
    let scale = max(NodTextSize.shared.scale, 1)
    let size = NodModelPickerView.size(isNarrow: isNarrow, scale: scale)
    let frame = Self.frame(size: size, beside: place, side: side, in: bounds)
    let window = Window(
      contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
      defer: false)
    window.isOpaque = false
    window.backgroundColor = .clear
    window.hasShadow = true
    window.isReleasedWhenClosed = false
    window.appearance = NSAppearance(named: .darkAqua)
    window.setAccessibilityRole(.popover)
    window.setAccessibilityLabel("Model")
    window.onCommand = { [weak model] number in _ = model?.press(.command(number)) }
    window.onResign = { [weak self] in
      let event = NSApp.currentEvent
      self?.closingClick = event?.type == .leftMouseDown ? event?.eventNumber : nil
      self?.close(byKey: false)
    }
    let host = NSHostingView(
      rootView: NodModelPickerView(model: model, isNarrow: isNarrow, height: frame.height)
        .environment(\.colorScheme, .dark))
    host.sizingOptions = []
    window.contentView = host
    self.window = window
    closingClick = nil
    parent.addChildWindow(window, ordered: .above)
    appear(window, at: frame)
    if parent.isVisible { window.makeKeyAndOrderFront(nil) }
  }

  func close(byKey: Bool = true) {
    guard model != nil else { return }
    model = nil
    let window = window
    self.window = nil
    window?.onResign = {}
    window?.onCommand = { _ in }
    let parent = window?.parent
    if let window { disappear(window, from: parent) }
    if byKey { parent?.makeKey() }
    let onClose = onClose
    self.onClose = { _ in }
    onClose(byKey)
  }

  /// On the other side of the anchor when only that has room; 8 pt from it and at least 16 from the window's edge; the height gives way first.
  static func frame(size: CGSize, beside anchor: CGRect, side: Side, in window: CGRect) -> CGRect {
    let gap: CGFloat = 8
    let edge: CGFloat = 16
    let above = window.maxY - edge - anchor.maxY - gap
    let below = anchor.minY - gap - window.minY - edge
    let (own, other) = side == .above ? (above, below) : (below, above)
    let flips = own < NodModelPickerView.minimumHeight && other > own
    let isAbove = (side == .above) != flips
    let height = min(size.height, max(flips ? other : own, NodModelPickerView.minimumHeight))
    let left = side == .above ? anchor.minX : anchor.maxX - size.width
    let x = max(min(left, window.maxX - edge - size.width), window.minX + edge)
    let y = isAbove ? anchor.maxY + gap : anchor.minY - gap - height
    return CGRect(x: x.rounded(), y: y.rounded(), width: size.width, height: height)
  }

  private func appear(_ window: NSWindow, at frame: CGRect) {
    guard !reducesMotion() else { return }
    window.alphaValue = 0
    window.setFrame(frame.offsetBy(dx: 0, dy: -4), display: false)
    NSAnimationContext.runAnimationGroup { context in
      context.duration = 0.15
      context.timingFunction = CAMediaTimingFunction(name: .easeOut)
      window.animator().alphaValue = 1
      window.animator().setFrame(frame, display: true)
    }
  }

  private func disappear(_ window: NSWindow, from parent: NSWindow?) {
    let end: @MainActor @Sendable () -> Void = {
      parent?.removeChildWindow(window)
      window.orderOut(nil)
    }
    guard !reducesMotion() else { return end() }
    window.ignoresMouseEvents = true
    NSAnimationContext.runAnimationGroup { context in
      context.duration = 0.1
      window.animator().alphaValue = 0
    } completionHandler: {
      MainActor.assumeIsolated { end() }
    }
  }

  final class Window: NSPanel {
    var onCommand: (Int) -> Void = { _ in }
    var onResign: () -> Void = {}

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
      let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
      if modifiers == .command, let words = event.charactersIgnoringModifiers,
        let number = Int(words), (1...9).contains(number)
      {
        onCommand(number)
        return true
      }
      return super.performKeyEquivalent(with: event)
    }

    override func resignKey() {
      super.resignKey()
      onResign()
    }
  }
}

/// Tells the panel where the view it is laid behind is.
struct NodPickerAnchor: NSViewRepresentable {
  let panel: NodPickerPanel

  func makeNSView(context: Context) -> NSView { NSView() }
  func updateNSView(_ view: NSView, context: Context) { panel.anchor = view }
}
