import AppKit
import Testing

@testable import graphcode

@MainActor
@Suite
struct WindowFitTests {
  private let main = WindowFit.Screen(
    frame: NSRect(x: 0, y: 0, width: 2560, height: 1440),
    visible: NSRect(x: 0, y: 70, width: 2560, height: 1345))
  private let right = WindowFit.Screen(
    frame: NSRect(x: 2560, y: 0, width: 1920, height: 1440),
    visible: NSRect(x: 2560, y: 0, width: 1920, height: 1415))

  @Test
  func aWindowThatGrewPastTheScreenComesBack() {
    let grown = NSRect(x: 0, y: -900, width: 2900, height: 2315)
    #expect(WindowFit.fitted(grown, on: [main], chosen: nil) == main.visible)
    let tall = NSRect(x: 300, y: -900, width: 1500, height: 2315)
    #expect(
      WindowFit.fitted(tall, on: [main], chosen: nil)
        == NSRect(x: 300, y: 70, width: 1500, height: 1345))
  }

  @Test
  func theOthersStayAsTheyAre() {
    for frame in [
      NSRect(x: 100, y: 100, width: 1500, height: 900),
      // Partly outside, or with its end under the Dock.
      NSRect(x: 2000, y: -400, width: 1500, height: 900),
      NSRect(x: 0, y: 0, width: 2560, height: 1415),
    ] { #expect(WindowFit.fitted(frame, on: [main], chosen: nil) == nil) }
    let both = NSRect(x: 100, y: 100, width: 4000, height: 1200)
    #expect(WindowFit.fitted(both, on: [main, right], chosen: nil) == nil)
    let own = NSRect(x: 0, y: -200, width: 2560, height: 1600)
    #expect(WindowFit.fitted(own, on: [main], chosen: own.size) == nil)
  }

  @Test
  func acrossTwoScreensOnlyWhatIsTooLargeChanges() {
    let tall = NSRect(x: 100, y: -900, width: 4000, height: 2315)
    #expect(
      WindowFit.fitted(tall, on: [main, right], chosen: nil)
        == NSRect(x: 100, y: 0, width: 4000, height: 1415))
  }

  @Test
  func aWindowSavedTooLargeComesBackAtTheStartAndWhenALoopOpens() async throws {
    let name = "window-fit-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let grown = NSRect(x: 0, y: -900, width: 2900, height: 2315)
    let window = NSWindow(
      contentRect: grown, styleMask: .borderless, backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    window.setFrame(grown, display: false)
    let view = WindowFitView()
    view.defaults = defaults
    view.screens = { [main] in [main] }
    window.contentView?.addSubview(view)
    #expect(await eventually { window.frame == main.visible }, "at the start")

    // The same size again, from nobody's hand, is not fought over until another loop opens.
    window.setFrame(grown, display: false)
    try await Task.sleep(for: .milliseconds(100))
    #expect(window.frame == grown)
    view.loop = UUID()
    #expect(await eventually { window.frame == main.visible }, "another loop")

    let own = NSRect(x: 0, y: -100, width: 2700, height: 1500)
    window.setFrame(own, display: false)
    NotificationCenter.default.post(name: NSWindow.didEndLiveResizeNotification, object: window)
    view.loop = UUID()
    try await Task.sleep(for: .milliseconds(100))
    #expect(window.frame == own, "a size the person chose")
    window.close()
  }
}
