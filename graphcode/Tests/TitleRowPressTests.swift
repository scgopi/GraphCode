import AppKit
import Testing

@testable import graphcode

@MainActor
@Suite(.serialized)
struct TitleRowPressTests {
  private func press(
    at down: CGPoint, releasedAt up: CGPoint, meanwhile: (@MainActor (NSView) -> Void)? = nil
  ) throws -> Int {
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.borderless],
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.alphaValue = 0
    // A window that is not on the screen gets no clicks.
    window.orderBack(nil)
    defer { window.close() }
    let view = TitleRowPress.PressView(frame: NSRect(x: 50, y: 20, width: 40, height: 40))
    window.contentView?.addSubview(view)
    var presses = 0
    view.action = { presses += 1 }
    func event(_ kind: NSEvent.EventType, _ place: CGPoint) throws -> NSEvent {
      try #require(
        NSEvent.mouseEvent(
          with: kind, location: place, modifierFlags: [],
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
          context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
    }
    let release = try event(.leftMouseUp, up)
    if let meanwhile {
      RunLoop.main.perform(inModes: [.eventTracking, .default]) {
        MainActor.assumeIsolated {
          meanwhile(view)
          NSApp.postEvent(release, atStart: false)
        }
      }
    } else {
      NSApp.postEvent(release, atStart: false)
    }
    window.sendEvent(try event(.leftMouseDown, down))
    return presses
  }

  @Test func aClickPressesOnce() throws {
    #expect(try press(at: CGPoint(x: 60, y: 40), releasedAt: CGPoint(x: 80, y: 30)) == 1)
  }

  @Test func lettingGoElsewherePressesNothing() throws {
    #expect(try press(at: CGPoint(x: 60, y: 40), releasedAt: CGPoint(x: 120, y: 40)) == 0)
  }

  @Test func theClickArrivesThoughTheViewIsReplacedMeanwhile() throws {
    let presses = try press(at: CGPoint(x: 60, y: 40), releasedAt: CGPoint(x: 60, y: 40)) {
      $0.removeFromSuperview()
    }
    #expect(presses == 1)
  }

  @Test func theClickThatBringsTheWindowToTheFrontCounts() {
    #expect(TitleRowPress.PressView().acceptsFirstMouse(for: nil))
  }
}
