import AppKit

@testable import GraphcodeKit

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

/// A connection a test gave to a store or a registry, which goes on holding it.
struct HeldConnection {
  let id: UUID
  let descriptor: Int32

  /// `close(2)` alone leaves the store's writer behind, and what it still sends goes to
  /// whichever file gets the number next. So the writer ends first.
  func end() {
    OutboundChannels.close(connectionID: id)
    OutboundChannels.close(descriptor)
  }

  /// Takes every write, and nobody reads it.
  static func toNowhere(from store: GraphStore) async -> HeldConnection {
    let connection = HeldConnection(id: UUID(), descriptor: open("/dev/null", O_WRONLY))
    await store.addConnection(id: connection.id, fileDescriptor: connection.descriptor)
    return connection
  }
}
