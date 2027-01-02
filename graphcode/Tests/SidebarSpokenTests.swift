import AppKit
import ComposableArchitecture
import GraphcodeKit
import SwiftUI
import Testing

@testable import graphcode

private var isScreenLocked: Bool {
  let session = CGSessionCopyCurrentDictionary() as? [String: Any]
  return session?["CGSSessionScreenIsLocked"] as? Bool == true
}

/// What VoiceOver gets from the real sidebar, and what a drag over an open message does.
@MainActor
@Suite(
  .serialized,
  .enabled(
    if: NSUserName() == "runner" || !isScreenLocked,
    "The screen is locked: macOS then tells no program about its windows, so nothing is spoken."))
struct SidebarSpokenTests {
  private struct Element {
    let label: String
    let role: String
    let hint: String
    let actions: [String]
    let isSelected: Bool
    /// From the top left corner of the window.
    let frame: CGRect
  }

  /// Asked for as VoiceOver does it. A program may always ask about itself.
  private func elements(_ window: NSWindow) async throws -> [Element] {
    window.title = "sidebar-\(UUID().uuidString)"
    let app = AXUIElementCreateApplication(getpid())
    AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    try await settle(window)
    func value(_ element: AXUIElement, _ name: String) -> AnyObject? {
      var value: AnyObject?
      AXUIElementCopyAttributeValue(element, name as CFString, &value)
      return value
    }
    func frame(_ element: AXUIElement) -> CGRect {
      var rect = CGRect.zero
      if let value = value(element, "AXFrame"), CFGetTypeID(value) == AXValueGetTypeID() {
        AXValueGetValue(unsafeDowncast(value, to: AXValue.self), .cgRect, &rect)
      }
      return rect
    }
    var found: [Element] = []
    var corner = CGPoint.zero
    func walk(_ element: AXUIElement, _ depth: Int) {
      guard depth < 60 else { return }
      var names: CFArray?
      AXUIElementCopyActionNames(element, &names)
      found.append(
        Element(
          label: value(element, kAXDescriptionAttribute) as? String
            ?? value(element, kAXTitleAttribute) as? String ?? "",
          role: value(element, kAXRoleAttribute) as? String ?? "",
          hint: value(element, kAXHelpAttribute) as? String ?? "",
          actions: names as? [String] ?? [],
          isSelected: value(element, kAXSelectedAttribute) as? Bool ?? false
            || value(element, kAXValueAttribute) as? Int == 1,
          frame: frame(element).offsetBy(dx: -corner.x, dy: -corner.y)))
      for child in value(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
        walk(child, depth + 1)
      }
    }
    let own = (value(app, kAXWindowsAttribute) as? [AXUIElement] ?? []).first {
      value($0, kAXTitleAttribute) as? String == window.title
    }
    let window = try #require(own)
    corner = frame(window).origin
    walk(window, 0)
    return found
  }

  private func settle(_ window: NSWindow) async throws {
    for _ in 0..<5 {
      window.contentView?.layoutSubtreeIfNeeded()
      try await Task.sleep(for: .milliseconds(60))
    }
  }

  private func window(_ change: (inout LoopWorkspaceFeature.State) -> Void = { _ in })
    -> (NSWindow, StoreOf<LoopWorkspaceFeature>)
  {
    var state = SidebarBench.state(SidebarBench.graph())
    change(&state)
    let store = SidebarBench.store(state)
    return (
      SidebarBench.window(
        SidebarBenchView(store: store, width: 420), CGSize(width: 420, height: 940)), store
    )
  }

  @Test
  func everyPartIsSpoken() async throws {
    let (window, store) = window()
    defer { window.close() }
    let all = try await elements(window)
    func element(_ label: String) throws -> Element {
      try #require(all.first { $0.label == label }, "nothing says \(label)")
    }
    for loop in SidebarLoops(node: store.node, graph: store.graph).rows.prefix(5) {
      #expect(loop.spoken.contains(loop.state))
      let row = try element(loop.spoken)
      #expect(row.role == kAXButtonRole && row.actions.contains(kAXPressAction))
      #expect(row.actions.contains { $0.contains("Show in graph") })
    }
    #expect(try element("Search loops and mail").role == kAXTextFieldRole)
    #expect(try element("Child loops, 9, 8 running").role == "AXHeading")
    #expect(try element("Mail, 5 new").role == "AXHeading")
    #expect(try element("Today").role == "AXHeading")
    #expect(try element("Leave a note for all loops").role == kAXButtonRole)
    #expect(all.contains { $0.label == "More for mail" })
    #expect(try element("All").isSelected)
    #expect(try !element("Notes").isSelected)

    let new = try #require(all.first { $0.label.hasPrefix("New. Release to this loop, 15:23. ") })
    #expect(
      new.label.hasSuffix("Until you decide, I build nothing."), "the whole text, not two lines")
    #expect(new.hint == "Opens the message")
    #expect(new.actions.contains { $0.contains("Open Release") })
    #expect(new.actions.contains { $0.contains("Copy") })
    #expect(all.contains { $0.label.hasPrefix("NodTidyTests to all loops, build, 14:40. ") })
  }

  @Test
  func anEarlierMessageThatWasFoundSaysItsDay() async throws {
    let (window, _) = window { $0.sidebar.search.text = "beta 14" }
    defer { window.close() }
    let all = try await elements(window)
    #expect(
      all.contains {
        $0.label.hasPrefix("Release to NodChatImprovements (2), Yesterday. ")
          || $0.label.hasPrefix("Release to this loop, Yesterday. ")
      })
  }

  @Test(arguments: ["", "relay"])
  func textOfAnOpenMessageIsSelectedAlsoWhileSearching(query: String) async throws {
    let (window, store) = window {
      $0.sidebar.openMessage = 10
      $0.sidebar.opened = [10]
      $0.sidebar.search.text = query
    }
    defer { window.close() }
    let message = try #require(
      try await elements(window).first { $0.label.hasSuffix("Until you decide, I build nothing.") })
    let root = try #require(window.contentView)
    let box = CGRect(
      x: message.frame.minX + 26, y: message.frame.minY + 29, width: message.frame.width - 35,
      height: 90)
    func picture() throws -> Data {
      let rep = try #require(root.bitmapImageRepForCachingDisplay(in: box))
      root.cacheDisplay(in: box, to: rep)
      return try #require(rep.tiffRepresentation)
    }
    func event(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
      let point = root.convert(CGPoint(x: box.minX + x, y: box.minY + y), to: nil)
      return try #require(
        NSEvent.mouseEvent(
          with: type, location: point, modifierFlags: [],
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
          context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }
    let before = try picture()
    for x in stride(from: CGFloat(20), through: 200, by: 20) {
      NSApp.postEvent(try event(.leftMouseDragged, x, 40), atStart: false)
    }
    NSApp.postEvent(try event(.leftMouseUp, 200, 40), atStart: false)
    window.sendEvent(try event(.leftMouseDown, 10, 8))
    for _ in 0..<20 {
      while let next = NSApp.nextEvent(
        matching: [.leftMouseDragged, .leftMouseUp], until: nil, inMode: .default, dequeue: true)
      {
        window.sendEvent(next)
      }
      try await Task.sleep(for: .milliseconds(20))
    }
    let after = try picture()
    #expect(after != before, "the marked text has a ground of its own")
    if after == before { Attachment.record(after, named: "nothing-selected.tiff") }
    #expect(store.sidebar.openMessage == 10, "a drag does not fold the message")
  }
}
