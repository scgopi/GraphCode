import Foundation

extension HostSettings {
  static let maxResolvedMinutes = 7 * 24 * 60

  public init(_ settings: GraphcodeSettings, namesSessions: Bool, hasNod: Bool = false) {
    self.init()
    claudePermissionMode = settings.claudePermissionMode.rawValue
    copilotPermissions = settings.copilotPermissions.rawValue
    codexApprovals = settings.codexApprovals.rawValue
    openCodePermissions = settings.openCodePermissions.rawValue
    piProjectTrust = settings.piProjectTrust.rawValue
    antigravityPermissions = settings.antigravityPermissions.rawValue
    copilotPreferredVersion = settings.normalizedCopilotPreferredVersion ?? ""
    defaultBackend =
      settings.defaultBackend == .nod && !hasNod ? nil : settings.defaultBackend.rawValue
    nod = hasNod ? HostNodSettings(settings.nod) : nil
    autoSelectsModel = settings.autoSelectsModel
    briefsSessionsAboutTheGraph = settings.briefsSessionsAboutTheGraph
    endsResolvedSessionsAfterMinutes = min(
      settings.endsResolvedSessionsAfterMinutes, Self.maxResolvedMinutes)
    daemonHeartbeatEnabled = settings.daemonHeartbeatEnabled
    mailroomEnabled = settings.mailroomEnabled
    summarisesLoops = settings.summarisesLoops
    summaryUsesModel = settings.summaryUsesModel
    visualisesSummaries = settings.visualisesSummaries
    self.namesSessions = namesSessions
  }

  struct Applied {
    var settings: GraphcodeSettings
    /// Settings that arrived with a value this version cannot use.
    var unusable: [String] = []
    /// Backends that ask before everything because nobody's choice for them is known.
    var strict: Set<CLISessionBackendKind> = []
  }

  /// `own` with these settings over it. A setting that is missing or unusable leaves `own` as
  /// it is, except a permission: there the strictest mode counts, since the machine's own
  /// value, often just the default, may allow what the person had forbidden.
  func applied(to own: GraphcodeSettings) -> Applied {
    var result = Applied(settings: own)

    func permission<Mode: RawRepresentable<String>>(
      _ key: CodingKeys, _ value: String?, for backend: CLISessionBackendKind, strictest: Mode
    ) -> Mode {
      if let mode = value.flatMap(Mode.init(rawValue:)) { return mode }
      if value != nil { result.unusable.append(key.rawValue) }
      result.strict.insert(backend)
      return strictest
    }
    result.settings.claudePermissionMode = permission(
      .claudePermissionMode, claudePermissionMode, for: .claudeCode, strictest: .manual)
    result.settings.copilotPermissions = permission(
      .copilotPermissions, copilotPermissions, for: .copilotCLI, strictest: .ask)
    result.settings.codexApprovals = permission(
      .codexApprovals, codexApprovals, for: .codex, strictest: .ask)
    result.settings.openCodePermissions = permission(
      .openCodePermissions, openCodePermissions, for: .openCode, strictest: .ask)
    result.settings.piProjectTrust = permission(
      .piProjectTrust, piProjectTrust, for: .pi, strictest: .ask)
    result.settings.antigravityPermissions = permission(
      .antigravityPermissions, antigravityPermissions, for: .antigravity, strictest: .ask)

    func take<Value>(
      _ key: CodingKeys, _ value: Value?, into path: WritableKeyPath<GraphcodeSettings, Value>,
      if isUsable: (Value) -> Bool = { _ in true }
    ) {
      guard let value else { return }
      guard isUsable(value) else { return result.unusable.append(key.rawValue) }
      result.settings[keyPath: path] = value
    }
    if let defaultBackend {
      if let backend = CLISessionBackendKind(rawValue: defaultBackend),
        backend != .nod || nod != nil
      {
        result.settings.defaultBackend = backend
      } else {
        result.unusable.append(CodingKeys.defaultBackend.rawValue)
      }
    }
    take(
      .copilotPreferredVersion, copilotPreferredVersion, into: \.copilotPreferredVersion,
      if: Self.isVersion)
    take(
      .endsResolvedSessionsAfterMinutes, endsResolvedSessionsAfterMinutes,
      into: \.endsResolvedSessionsAfterMinutes, if: (0...Self.maxResolvedMinutes).contains)
    take(.autoSelectsModel, autoSelectsModel, into: \.autoSelectsModel)
    take(
      .briefsSessionsAboutTheGraph, briefsSessionsAboutTheGraph,
      into: \.briefsSessionsAboutTheGraph)
    take(.daemonHeartbeatEnabled, daemonHeartbeatEnabled, into: \.daemonHeartbeatEnabled)
    take(.mailroomEnabled, mailroomEnabled, into: \.mailroomEnabled)
    take(.summarisesLoops, summarisesLoops, into: \.summarisesLoops)
    take(.summaryUsesModel, summaryUsesModel, into: \.summaryUsesModel)
    take(.visualisesSummaries, visualisesSummaries, into: \.visualisesSummaries)
    if let nod { result.settings.nod = nod.applied(to: own.nod) }
    return result
  }

  /// The same for a host that does not know Nod: what was sent before there was Nod for hosts.
  var withoutNod: HostSettings {
    var copy = self
    copy.nod = nil
    if copy.defaultBackend == CLISessionBackendKind.nod.rawValue { copy.defaultBackend = nil }
    return copy
  }

  /// It ends up in a command line.
  private static func isVersion(_ text: String) -> Bool {
    text.utf8.count <= 64 && !text.hasPrefix("-")
      && text.utf8.allSatisfy {
        switch $0 {
        case UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "a")...UInt8(ascii: "z"),
          UInt8(ascii: "A")...UInt8(ascii: "Z"):
          return true
        default: return ".-+_".utf8.contains($0)
        }
      }
  }
}

/// What a host keeps of the settings its Mac sent: `<support directory>/settings-from-mac.json`.
///
/// Counts only where host setup left its mark, and never touches the machine's own
/// `settings.json`.
public struct HostSettingsFile: Sendable {
  public enum SaveError: Error, Equatable {
    case tooLarge
  }

  public static let fileName = "settings-from-mac.json"

  private let directory: URL
  var url: URL { directory.appendingPathComponent(Self.fileName) }

  public init(directory: URL = SupportDirectory.url) {
    self.directory = directory
  }

  /// On the disk when it returns.
  public func save(_ settings: HostSettings) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try encoder.encode(settings)
    guard data.count <= HostSettings.maxBytes else { throw SaveError.tooLarge }
    try DurableFile.replace(url, with: data)
    let unusable = settings.misread + settings.applied(to: GraphcodeSettings()).unusable
    if !unusable.isEmpty {
      DaemonLog.shared.record(
        "settings-from-mac", [("unusable", unusable.joined(separator: ","))])
    }
  }

  /// `nil` on a machine that is no host. On one that is, nothing arrived yet and a file that
  /// cannot be read are the same: no choice is known.
  private var sent: HostSettings? {
    guard FileManager.default.fileExists(atPath: RemoteDaemons.hostMark(in: directory).path)
    else { return nil }
    return Self.decoded.value(at: url) ?? HostSettings()
  }

  private static let decoded = DecodedFileCache<HostSettings> {
    guard $0.count <= HostSettings.maxBytes else { return nil }
    return try? JSONDecoder().decode(HostSettings.self, from: $0)
  }

  func applied(to own: GraphcodeSettings) -> GraphcodeSettings {
    sent?.applied(to: own).settings ?? own
  }

  /// Whether agent sessions are named after their loops, when the Mac has said.
  var namesSessions: Bool? { sent?.namesSessions }

  /// Whether the Mac has Nod on, or `nil` on a machine that is no host.
  var hasNod: Bool? { sent.map { $0.nod != nil } }

  /// Why a loop of `backend` asks before everything here although nobody chose that, or `nil`.
  public func strictReason(for backend: CLISessionBackendKind) -> String? {
    guard let sent, sent.applied(to: GraphcodeSettings()).strict.contains(backend)
    else { return nil }
    return "This loop asks before it acts: the permission setting for \(backend.displayName) "
      + "hasn't reached this machine from the Mac, or this graphcode doesn't know it."
  }
}
