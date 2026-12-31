import AppKit

/// Whether `holds` becomes true within ten seconds. A slow machine takes longer, not less.
@MainActor
func eventually(_ holds: () -> Bool) async -> Bool {
  let limit = ContinuousClock.now + .seconds(10)
  while !holds() {
    guard ContinuousClock.now < limit else { return false }
    try? await Task.sleep(for: .milliseconds(10))
  }
  return true
}
