import AppKit
import SwiftUI

/// Takes the click for a button in the title row. With a loop open macOS 26 builds the sidebar's
/// item anew when its window comes to the front, and a SwiftUI button that is pressed just then
/// loses the click. This follows the mouse to the end, also when it is replaced meanwhile.
struct TitleRowPress: NSViewRepresentable {
  let action: () -> Void

  static let isOff = ProcessInfo.processInfo.environment["TITLE_ROW_PRESS"] == "off"

  func makeNSView(context: Context) -> PressView { PressView() }

  func updateNSView(_ view: PressView, context: Context) { view.action = action }

  final class PressView: NSView {
    var action: () -> Void = {}

    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
      guard let window else { return }
      let area = convert(bounds, to: nil)
      let pressed = action
      while let next = window.nextEvent(matching: [.leftMouseUp, .leftMouseDragged]) {
        guard next.type == .leftMouseUp else { continue }
        if area.contains(next.locationInWindow) { pressed() }
        return
      }
    }
  }
}
