import Foundation

/// Machines that can never run a project themselves, in `<support directory>/unfit-hosts.json`.
/// The daemon writes down what a machine answered, the app reads it to offer no move there.
struct UnfitHosts: Codable, Equatable, Sendable {
  static let fileName = "unfit-hosts.json"
  private static let lock = NSLock()

  /// By host, for a person.
  var reasons: [String: String] = [:]

  static func read(in directory: URL) -> UnfitHosts {
    (try? Data(contentsOf: directory.appendingPathComponent(fileName)))
      .flatMap { try? JSONDecoder().decode(UnfitHosts.self, from: $0) } ?? UnfitHosts()
  }

  /// Nothing is written while Nod is off, which is all this is for.
  static func note(_ refusal: HostRefusal?, of location: RemoteProjectLocation, in directory: URL) {
    guard NodRuntimeLocator.isRampedOn else { return }
    let reason = refusal.flatMap { $0.isForGood ? $0.explanation : nil }
    lock.withLock {
      var all = read(in: directory)
      let host = DelegatedProjects.host(of: location)
      guard all.reasons[host] != reason else { return }
      all.reasons[host] = reason
      do {
        try JSONEncoder().encode(all)
          .write(to: directory.appendingPathComponent(fileName), options: .atomic)
      } catch {
        DaemonLog.shared.record("unfit_hosts", [("not_saved", "\(error)")])
      }
    }
  }
}
