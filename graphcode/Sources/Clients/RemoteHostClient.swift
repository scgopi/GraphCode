import ComposableArchitecture
import GraphcodeKit

/// Gives up this app's own connection to a remote host. The app and the daemon each keep
/// a `RemoteSocketForwarder`, and removing a project through the daemon stops only the
/// daemon's.
struct RemoteHostClient: Sendable {
  var release: @Sendable (RemoteProjectLocation) async -> Void
}

extension RemoteHostClient: DependencyKey {
  static let liveValue = RemoteHostClient(release: {
    await RemoteSocketForwarder.shared.release($0)
  })

  static let testValue = RemoteHostClient(release: { _ in })
}

extension DependencyValues {
  var remoteHostClient: RemoteHostClient {
    get { self[RemoteHostClient.self] }
    set { self[RemoteHostClient.self] = newValue }
  }
}

extension AppFeature {
  /// The host a removed project was on, or `nil` when it was local or another project in
  /// the sidebar is still on it.
  func hostToRelease(_ state: State, removing path: String) -> RemoteProjectLocation? {
    guard let location = RemoteProjectLocation.parse(projectPath: path) else { return nil }
    let isStillUsed = state.projects.contains {
      $0.id != path
        && RemoteProjectLocation.parse(projectPath: $0.id)?.authority == location.authority
    }
    return isStillUsed ? nil : location
  }
}
