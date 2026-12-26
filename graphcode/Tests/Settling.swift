import Clocks
import Foundation
import Testing

/// Waits for what a test expects next, however slow the machine is.
@MainActor
func settle(
  _ location: SourceLocation = #_sourceLocation, until condition: () async -> Bool
) async {
  let deadline = ContinuousClock.now + .seconds(20)
  while await !condition() {
    guard ContinuousClock.now < deadline else {
      Issue.record("this never came", sourceLocation: location)
      return
    }
    try? await Task.sleep(for: .milliseconds(5))
  }
}

extension TestClock {
  /// Whether something waits on this clock, so that moving it has an effect.
  func isAwaited() async -> Bool {
    do { try await checkSuspension() } catch { return true }
    return false
  }
}
