import AppKit

/// Gives up what it shows when it is closed. macOS lets go of a closed window only when the app's
/// next event ends, which never comes in a test run. Until then `CanvasClock` draws all of them
/// again every 30 seconds, and a hundred take longer than a test may.
class ReleasingWindow: NSWindow {
  override func close() {
    super.close()
    contentViewController = nil
    toolbar = nil
  }
}
