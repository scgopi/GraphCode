import AppKit
import SwiftUI

/// What the » menu of the title row offers for an item that had no room. SwiftUI gives an item of
/// several controls one entry there, without a name.
struct TitleRowMenuEntry: NSViewRepresentable {
  struct Choice {
    let title: String
    let action: () -> Void
  }

  let title: String
  let choices: [Choice]

  func makeNSView(context: Context) -> Marker { Marker() }

  func updateNSView(_ view: Marker, context: Context) {
    view.entry = self
    view.install()
  }

  /// Found by the item it is in, which has its view also while it has no room.
  final class Marker: NSView {
    fileprivate var entry: TitleRowMenuEntry?

    override func viewDidMoveToSuperview() {
      super.viewDidMoveToSuperview()
      install()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    fileprivate func install() {
      // After SwiftUI has put the item into the title row.
      DispatchQueue.main.async { [weak self] in
        guard let self, let entry else { return }
        let items = NSApp.windows.lazy.compactMap(\.toolbar).flatMap(\.items)
        guard let item = items.first(where: { $0.view.map(self.isDescendant(of:)) ?? false })
        else { return }
        let menu = NSMenu(title: entry.title)
        menu.autoenablesItems = false
        for (place, choice) in entry.choices.enumerated() {
          let line = NSMenuItem(
            title: choice.title, action: #selector(self.choose(_:)), keyEquivalent: "")
          (line.target, line.tag) = (self, place)
          menu.addItem(line)
        }
        let whole = NSMenuItem(title: entry.title, action: nil, keyEquivalent: "")
        whole.submenu = menu
        item.menuFormRepresentation = whole
      }
    }

    @objc private func choose(_ line: NSMenuItem) {
      guard let choices = entry?.choices, choices.indices.contains(line.tag) else { return }
      choices[line.tag].action()
    }
  }
}
