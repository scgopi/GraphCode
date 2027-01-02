import AppKit
import Testing

private var isScreenLocked: Bool {
  let session = CGSessionCopyCurrentDictionary() as? [String: Any]
  return session?["CGSSessionScreenIsLocked"] as? Bool == true
}

extension Trait where Self == ConditionTrait {
  static var needsUnlockedScreen: Self {
    .enabled(
      if: NSUserName() == "runner" || !isScreenLocked,
      "The screen is locked: macOS then tells no program about its windows, so nothing is spoken.")
  }
}

extension SidebarBench {
  /// Everything VoiceOver could say of the window. A program may always ask about itself.
  @MainActor
  static func spoken(_ window: NSWindow) async throws -> [String] {
    window.title = "spoken-\(UUID().uuidString)"
    let app = AXUIElementCreateApplication(getpid())
    AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    for _ in 0..<5 {
      window.contentView?.layoutSubtreeIfNeeded()
      try await Task.sleep(for: .milliseconds(80))
    }
    func value(_ element: AXUIElement, _ name: String) -> AnyObject? {
      var value: AnyObject?
      AXUIElementCopyAttributeValue(element, name as CFString, &value)
      return value
    }
    func words(_ element: AXUIElement, _ depth: Int) -> [String] {
      guard depth < 60 else { return [] }
      let own = [
        kAXDescriptionAttribute, kAXTitleAttribute, kAXValueAttribute, kAXHelpAttribute,
        kAXPlaceholderValueAttribute,
      ].compactMap { value(element, $0) as? String }
      return own
        + (value(element, kAXChildrenAttribute) as? [AXUIElement] ?? [])
        .flatMap { words($0, depth + 1) }
    }
    let windows = value(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
    return words(
      try #require(windows.first { value($0, kAXTitleAttribute) as? String == window.title }), 0)
  }

  /// Presses what VoiceOver finds under these words, as it does for a person.
  @MainActor
  static func pressSpoken(_ words: String, in window: NSWindow) throws -> Bool {
    func value(_ element: AXUIElement, _ name: String) -> AnyObject? {
      var value: AnyObject?
      AXUIElementCopyAttributeValue(element, name as CFString, &value)
      return value
    }
    func find(_ element: AXUIElement, _ depth: Int) -> AXUIElement? {
      guard depth < 60 else { return nil }
      if value(element, kAXRoleAttribute) as? String == kAXButtonRole,
        [kAXDescriptionAttribute, kAXTitleAttribute].contains(where: {
          value(element, $0) as? String == words
        })
      {
        return element
      }
      let children = value(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
      return children.lazy.compactMap { find($0, depth + 1) }.first
    }
    let app = AXUIElementCreateApplication(getpid())
    let windows = value(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
    let own = try #require(
      windows.first { value($0, kAXTitleAttribute) as? String == window.title })
    guard let button = find(own, 0) else { return false }
    return AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
  }
}
