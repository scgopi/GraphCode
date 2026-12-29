import AppKit
import SwiftUI

/// Brings a window that became larger than its screens back into them. One the person sized
/// themselves keeps its size, and so does one that lies across two screens.
enum WindowFit {
  struct Screen {
    var frame: NSRect
    var visible: NSRect

    /// The Dock may cover the end of a window, as it does for one dragged under it.
    fileprivate var room: NSRect {
      NSRect(
        x: frame.minX, y: frame.minY, width: frame.width, height: visible.maxY - frame.minY)
    }
  }

  /// `nil` when the window stays as it is.
  static func fitted(_ window: NSRect, on screens: [Screen], chosen: NSSize?, least: NSSize = .zero)
    -> NSRect?
  {
    let under = screens.filter { $0.frame.intersects(window) }
    let touched = under.isEmpty ? Array(screens.prefix(1)) : under
    guard let first = touched.first, window.size != chosen else { return nil }
    let room = touched.dropFirst().reduce(first.room) { $0.union($1.room) }
    guard window.width > room.width || window.height > room.height else { return nil }
    let free = touched.dropFirst().reduce(first.visible) { $0.union($1.visible) }
    var size = window.size
    if size.width > room.width { size.width = max(free.width, least.width) }
    if size.height > room.height { size.height = max(free.height, least.height) }
    guard size.width < window.width || size.height < window.height else { return nil }
    let x = max(min(window.minX, free.maxX - size.width), free.minX)
    let top = min(max(window.maxY, free.minY + size.height), free.maxY)
    return NSRect(x: x, y: top - size.height, width: size.width, height: size.height)
  }
}

/// Looks at the window when it appears, when another loop opens and when it was resized by
/// something other than the person's hand.
struct WindowFitter: NSViewRepresentable {
  let loop: UUID?

  func makeNSView(context: Context) -> WindowFitView { WindowFitView() }

  func updateNSView(_ view: WindowFitView, context: Context) {
    view.loop = loop
  }
}

final class WindowFitView: NSView {
  static let chosenKey = "windowSizeChosenByHand"

  var loop: UUID? {
    didSet {
      guard loop != oldValue else { return }
      refused = nil
      fitSoon()
    }
  }
  var defaults = UserDefaults.standard
  var screens: () -> [WindowFit.Screen] = {
    NSScreen.screens.map { WindowFit.Screen(frame: $0.frame, visible: $0.visibleFrame) }
  }

  /// A size the window went back to on its own. Asking again would never end.
  private var refused: NSSize?
  private var isWaiting = false

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    let center = NotificationCenter.default
    center.removeObserver(self)
    guard let window else { return }
    center.addObserver(
      self, selector: #selector(resized), name: NSWindow.didResizeNotification, object: window)
    center.addObserver(
      self, selector: #selector(resizedByHand), name: NSWindow.didEndLiveResizeNotification,
      object: window)
    fitSoon()
  }

  @objc private func resized() {
    if window?.inLiveResize == false { fitSoon() }
  }

  @objc private func resizedByHand() {
    guard let window else { return }
    defaults.set(NSStringFromSize(window.frame.size), forKey: Self.chosenKey)
  }

  func fitSoon() {
    guard !isWaiting else { return }
    isWaiting = true
    // After the layout that is under way, which may still change the size.
    DispatchQueue.main.async { [weak self] in
      self?.isWaiting = false
      self?.fit()
    }
  }

  func fit() {
    guard let window, !window.inLiveResize, !window.styleMask.contains(.fullScreen),
      window.frame.size != refused
    else { return }
    let least = window.frameRect(
      forContentRect: NSRect(origin: .zero, size: window.contentMinSize)
    ).size
    guard
      let frame = WindowFit.fitted(
        window.frame, on: screens(),
        chosen: defaults.string(forKey: Self.chosenKey).map(NSSizeFromString), least: least)
    else { return }
    refused = window.frame.size
    window.setFrame(frame, display: true)
  }
}
