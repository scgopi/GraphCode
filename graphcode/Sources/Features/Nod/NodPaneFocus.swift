import AppKit
import SwiftUI

/// Whether the keyboard belongs to this chat, and how it says that a person moved there.
struct NodPaneFocus {
  var isActive = false
  /// Beside another chat. The one without the keyboard shows a one-line message box.
  var isSplit = false
  /// The message box takes the keyboard when this changes while the pane is active.
  var request = 0
  var onFocused: () -> Void = {}
}

private struct NodPaneFocusKey: EnvironmentKey {
  static let defaultValue = NodPaneFocus()
}

extension EnvironmentValues {
  var nodPaneFocus: NodPaneFocus {
    get { self[NodPaneFocusKey.self] }
    set { self[NodPaneFocusKey.self] = newValue }
  }
}

/// Reports a click anywhere in the pane, also on text and tables that keep the click.
struct NodPaneClicks: NSViewRepresentable {
  let onClick: () -> Void

  func makeNSView(context: Context) -> ClickView { ClickView() }

  func updateNSView(_ view: ClickView, context: Context) { view.onClick = onClick }

  final class ClickView: NSView {
    var onClick: () -> Void = {}
    private nonisolated(unsafe) var monitor: Any?

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if let monitor { NSEvent.removeMonitor(monitor) }
      monitor = nil
      guard window != nil else { return }
      monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
        guard let self, event.window === window, !isHiddenOrHasHiddenAncestor,
          bounds.contains(convert(event.locationInWindow, from: nil)), isReachable(event)
        else { return event }
        onClick()
        return event
      }
    }

    /// Another tab of the workspace lies in the same place, with no opacity.
    private func isReachable(_ event: NSEvent) -> Bool {
      var view: NSView? = self
      while let current = view {
        if current.alphaValue == 0 || current.layer?.opacity == 0 { return false }
        view = current.superview
      }
      return true
    }

    deinit {
      if let monitor { NSEvent.removeMonitor(monitor) }
    }
  }
}
