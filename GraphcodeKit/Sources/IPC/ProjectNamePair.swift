import Foundation

/// One project of a host as both machines call it, as it crosses the wire. The Windows
/// contracts package builds this folder without `Remote`, so it lives here.
public struct ProjectNamePair: Codable, Equatable, Sendable {
  public var macName: String
  public var hostName: String

  public init(macName: String, hostName: String) {
    self.macName = macName
    self.hostName = hostName
  }
}
