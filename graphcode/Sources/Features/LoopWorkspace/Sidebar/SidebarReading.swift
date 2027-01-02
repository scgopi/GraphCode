import AppKit
import SwiftUI

/// Keeps what is read where it is while new mail comes in above it. SwiftUI does so by itself on
/// macOS 27, and on macOS 26 it goes too far by a message.
@MainActor
final class SidebarReading {
  struct Place: Equatable {
    let top: CGFloat
    /// The newest message of the list this was measured in.
    let newest: Int?
  }

  weak var anchor: NSView?
  var isScrolling = false
  /// New mail is to be seen at once, so nothing is held.
  var followsNew = true
  /// Held before any other, as it is what the person reads.
  var openMessage: String?
  var bringBack: (String) -> Void = { _ in }

  private var places: [String: CGFloat] = [:]
  private var newest: Int??
  private var held: (id: String, top: CGFloat)?
  private var wasSeen = false
  private var release: Task<Void, Never>?

  func row(_ id: String, isAt place: Place) {
    if newest != .some(place.newest) {
      if newest != nil { mailCame() }
      newest = .some(place.newest)
    }
    places[id] = place.top
    guard let held, held.id == id else { return }
    let isPerson = isScrolling || hasWheelTurned
    let moved = place.top - held.top
    if abs(moved) > 0.5, !wasSeen || !isPerson { scroll(by: moved) }
    wasSeen = true
    if isPerson { letGo() }
  }

  func rowLeft(_ id: String) { places[id] = nil }

  /// The list goes somewhere else on purpose, so the next places are new ones.
  func startAnew() {
    letGo()
    places = [:]
    newest = nil
  }

  private func letGo() {
    held = nil
    release?.cancel()
  }

  /// The wheel of a plain mouse scrolls without a phase.
  private var hasWheelTurned: Bool {
    guard let event = NSApp.currentEvent, event.type == .scrollWheel else { return false }
    return ProcessInfo.processInfo.systemUptime - event.timestamp < 0.1
  }

  private func mailCame() {
    defer { places = [:] }
    guard !followsNew else { return letGo() }
    guard held == nil else { return hold() }
    let height = anchor?.enclosingScrollView?.contentView.bounds.height ?? .infinity
    let shown = places.filter { 0..<height ~= $0.value }
    let open = openMessage.flatMap { id in shown[id].map { (key: id, value: $0) } }
    guard let read = open ?? shown.min(by: { $0.value < $1.value }) else { return }
    held = (read.key, read.value)
    hold()
  }

  private func hold() {
    wasSeen = false
    release?.cancel()
    release = Task { [weak self] in
      await Task.yield()
      guard let self, !Task.isCancelled, let held = self.held else { return }
      // So much came that the row is no longer drawn.
      if !self.wasSeen { self.bringBack(held.id) }
      try? await Task.sleep(for: .milliseconds(250))
      if !Task.isCancelled { self.held = nil }
    }
  }

  private func scroll(by distance: CGFloat) {
    guard let list = anchor?.enclosingScrollView else { return }
    let clip = list.contentView
    clip.scroll(to: CGPoint(x: clip.bounds.minX, y: max(0, clip.bounds.minY + distance)))
    list.reflectScrolledClipView(clip)
  }
}

/// Stands in the list to find the scroll view around it.
struct SidebarReadingAnchor: NSViewRepresentable {
  let reading: SidebarReading

  func makeNSView(context: Context) -> NSView {
    let view = NSView()
    reading.anchor = view
    return view
  }

  func updateNSView(_ view: NSView, context: Context) { reading.anchor = view }
}
