import Foundation

/// The settings a person chose on one machine, for the loops another machine's daemon runs.
///
/// A list of its own rather than the settings file: a setting added there stays on its machine
/// until somebody adds it here, and nothing that could hold a secret may be added. Values are
/// plain, so one that the receiver cannot use costs that value and not the rest.
public struct HostSettings: Codable, Equatable, Sendable {
  public static let maxBytes = 16 * 1024

  public var claudePermissionMode: String?
  public var copilotPermissions: String?
  public var codexApprovals: String?
  public var openCodePermissions: String?
  public var piProjectTrust: String?
  public var antigravityPermissions: String?
  public var copilotPreferredVersion: String?
  public var defaultBackend: String?
  public var autoSelectsModel: Bool?
  public var briefsSessionsAboutTheGraph: Bool?
  public var endsResolvedSessionsAfterMinutes: Int?
  public var daemonHeartbeatEnabled: Bool?
  public var mailroomEnabled: Bool?
  public var summarisesLoops: Bool?
  public var summaryUsesModel: Bool?
  public var visualisesSummaries: Bool?
  public var namesSessions: Bool?

  /// Settings that arrived as another type than expected, and so are missing above.
  public private(set) var misread: [String] = []

  public enum CodingKeys: String, CodingKey, CaseIterable, Sendable {
    case claudePermissionMode, copilotPermissions, codexApprovals, openCodePermissions
    case piProjectTrust, antigravityPermissions, copilotPreferredVersion, defaultBackend
    case autoSelectsModel, briefsSessionsAboutTheGraph, endsResolvedSessionsAfterMinutes
    case daemonHeartbeatEnabled, mailroomEnabled, summarisesLoops, summaryUsesModel
    case visualisesSummaries, namesSessions
  }

  public init() {}

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    var misread: [String] = []
    func read<Value: Decodable>(_ key: CodingKeys) -> Value? {
      do {
        return try container.decodeIfPresent(Value.self, forKey: key)
      } catch {
        misread.append(key.rawValue)
        return nil
      }
    }
    claudePermissionMode = read(.claudePermissionMode)
    copilotPermissions = read(.copilotPermissions)
    codexApprovals = read(.codexApprovals)
    openCodePermissions = read(.openCodePermissions)
    piProjectTrust = read(.piProjectTrust)
    antigravityPermissions = read(.antigravityPermissions)
    copilotPreferredVersion = read(.copilotPreferredVersion)
    defaultBackend = read(.defaultBackend)
    autoSelectsModel = read(.autoSelectsModel)
    briefsSessionsAboutTheGraph = read(.briefsSessionsAboutTheGraph)
    daemonHeartbeatEnabled = read(.daemonHeartbeatEnabled)
    mailroomEnabled = read(.mailroomEnabled)
    summarisesLoops = read(.summarisesLoops)
    summaryUsesModel = read(.summaryUsesModel)
    visualisesSummaries = read(.visualisesSummaries)
    namesSessions = read(.namesSessions)
    endsResolvedSessionsAfterMinutes = read(.endsResolvedSessionsAfterMinutes)
    self.misread = misread
  }
}
