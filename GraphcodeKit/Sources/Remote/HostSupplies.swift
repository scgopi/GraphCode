import Foundation

/// On a host: keeps what its Mac sent.
enum HostSupplies {
  /// Why it was not kept, or `nil`. On the disk when it returns.
  static func keep(_ command: DaemonCommand, in directory: URL) async -> String? {
    // Up to fifty files, each written through to the disk.
    await Task.detached { () -> String? in
      do {
        switch command {
        case .hostSettings(let settings): try HostSettingsFile(directory: directory).save(settings)
        case .followedTemplates(let templates):
          try HostTemplateStore(directory: directory).save(templates)
        default: return DaemonWireProtocol.unrecognizedCommandMessage
        }
        return nil
      } catch {
        return "this could not be kept: \(error.localizedDescription)"
      }
    }.value
  }
}

/// On the Mac: keeps one host supplied with the settings and the followed templates its loops
/// run by.
///
/// Nothing is queued. What a connection has confirmed is remembered with that connection, so
/// whatever was lost with one, or never answered, is sent again as it is by then.
actor HostSupplier {
  /// What to send. Either throws when it cannot be read: a host must never take that for
  /// defaults, or for templates that were deleted.
  struct Source: Sendable {
    var settings: @Sendable () throws -> HostSettings
    var templates: @Sendable (LoopGraph) throws -> FollowedTemplates

    static func files(in directory: URL) -> Source {
      let storage = TemplateStorage(
        homeDirectory: directory.appendingPathComponent("templates", isDirectory: true))
      return Source(
        settings: { try HostSettings(readFrom: directory) },
        templates: { try FollowedTemplates(followedIn: $0, storage: storage) })
    }
  }

  typealias Send = @Sendable (DaemonCommand) async throws -> Void

  private enum Item: Hashable {
    case settings
    case nod
    case templates(String)
  }

  static let retryRefused: Duration = .seconds(60)

  private let host: String
  private let source: Source
  private let onProblems: @Sendable (HostSupplyProblems.Host) -> Void
  private var connection = UUID()
  private var send: Send?
  private var understood: Set<String> = []
  private var confirmed: [Item: DaemonCommand] = [:]
  private var refused: [Item: (command: DaemonCommand, at: ContinuousClock.Instant)] = [:]
  private var underway: Set<Item> = []
  private var isRefreshing = false
  private var isAskedAgain = false
  private(set) var problems = HostSupplyProblems.Host()

  init(
    host: String, source: Source,
    onProblems: @escaping @Sendable (HostSupplyProblems.Host) -> Void = { _ in }
  ) {
    self.host = host
    self.source = source
    self.onProblems = onProblems
  }

  /// A connection to a daemon that listed `capabilities`. Sends the settings, and returns when
  /// they are answered: no project may be opened there before.
  func connected(capabilities: Set<String>, send: @escaping Send) async {
    connection = UUID()
    self.send = send
    understood = capabilities
    confirmed = [:]
    refused = [:]
    underway = []
    await supplySettings()
  }

  /// Sends whatever differs from what the host confirmed. `graphs` reads those of the projects
  /// the host has opened on this connection, under the Mac's names; `nil` when there is none.
  ///
  /// One at a time, so that no older set goes out after a newer one. However often it is asked
  /// for meanwhile, it runs once more, and reads the graphs again.
  func refresh(_ graphs: @Sendable () async -> [LoopGraph]?) async {
    guard send != nil else { return }
    guard !isRefreshing else {
      isAskedAgain = true
      return
    }
    isRefreshing = true
    defer { isRefreshing = false }
    repeat {
      isAskedAgain = false
      if let graphs = await graphs() { await supplyAll(graphs) }
    } while isAskedAgain
  }

  private func supplyAll(_ graphs: [LoopGraph]) async {
    let connection = connection
    await supplySettings()
    let paths = Set(graphs.map(\.project.path))
    for path in problems.templates.keys where !paths.contains(path) {
      note(nil, about: .templates(path))
    }
    for graph in graphs {
      // A new connection has not opened these yet, and asks for a refresh once it has.
      guard self.connection == connection else { return }
      await supplyTemplates(of: graph)
    }
  }

  func hasConfirmedSettings() -> Bool {
    guard let settings = try? settingsToSend() else { return false }
    return confirmed[.settings] == .hostSettings(settings)
  }

  private func settingsToSend() throws -> HostSettings {
    let settings = try source.settings()
    return understood.contains(ClientCapability.nodV1.rawValue) ? settings : settings.withoutNod
  }

  private func noteNod() {
    let isWanted = (try? source.settings().nod) != nil
    note(
      isWanted && !understood.contains(ClientCapability.nodChatV1.rawValue)
        ? Self.tooOldForNod(host) : nil, about: .nod)
  }

  static func tooOldForNod(_ host: String) -> String {
    "GraphCode on \(host) is too old for GraphCode Nod; update GraphCode there"
  }

  private func supplySettings() async {
    noteNod()
    guard understood.contains(ClientCapability.settingsV1.rawValue) else {
      return note(
        "\(host) runs its own graphcode settings; update graphcode there to use yours",
        about: .settings)
    }
    do {
      await supply(.hostSettings(try settingsToSend()), as: .settings)
    } catch {
      note(
        "Your settings were not sent to \(host): \(error.localizedDescription)", about: .settings)
    }
  }

  private func supplyTemplates(of graph: LoopGraph) async {
    let item = Item.templates(graph.project.path)
    guard understood.contains(ClientCapability.templatesV1.rawValue) else {
      let follows = graph.nodesAtAnyDepth.contains { $0.templateFollow != nil }
      return note(
        follows ? "\(host) cannot take templates yet; update graphcode there" : nil, about: item)
    }
    do {
      await supply(.followedTemplates(try source.templates(graph)), as: item)
    } catch {
      note(
        "Templates were not sent to \(host), which keeps those it has: "
          + error.localizedDescription, about: item)
    }
  }

  private func supply(_ command: DaemonCommand, as item: Item) async {
    guard let send, !underway.contains(item) else { return }
    guard confirmed[item] != command else { return note(nil, about: item) }
    if let last = refused[item], last.command == command,
      ContinuousClock.now - last.at < Self.retryRefused
    {
      return
    }
    let connection = connection
    underway.insert(item)
    let problem: String?
    var isRefusal = false
    do {
      try await send(command)
      problem = nil
    } catch let error as HostLink.LinkError {
      if case .refused = error { isRefusal = true }
      if case .refusedForGood = error { isRefusal = true }
      problem = "\(host) has not taken this yet: \(error)"
    } catch {
      problem = "\(host) has not taken this yet: \(error)"
    }
    guard self.connection == connection else { return }
    underway.remove(item)
    confirmed[item] = problem == nil ? command : nil
    refused[item] = isRefusal ? (command, .now) : nil
    note(problem, about: item)
  }

  private func note(_ problem: String?, about item: Item) {
    let before = problems
    switch item {
    case .settings: problems.settings = problem
    case .nod: problems.nod = problem
    case .templates(let path): problems.templates[path] = problem
    }
    guard problems != before else { return }
    if let problem { DaemonLog.shared.record("host-supplies", [("problem", problem)]) }
    onProblems(problems)
  }
}

extension HostSettings {
  struct Unreadable: LocalizedError {
    var errorDescription: String? { "settings.json cannot be read" }
  }

  /// The person's settings in `directory`. A file that is there and cannot be read is an
  /// error: the defaults allow more than the person may have chosen.
  init(readFrom directory: URL) throws {
    let url = directory.appendingPathComponent("settings.json")
    var settings = GraphcodeSettings()
    do {
      settings = try JSONDecoder().decode(GraphcodeSettings.self, from: Data(contentsOf: url))
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      // Nobody has changed a setting yet.
    } catch {
      throw Unreadable()
    }
    self.init(
      settings,
      namesSessions: FileManager.default.fileExists(
        atPath: directory.appendingPathComponent(SessionNaming.rampFlag.lastPathComponent).path),
      hasNod: NodRuntimeLocator.isRampedOn)
  }
}

/// What keeps the Mac's settings and templates from its hosts, in
/// `<support directory>/host-supplies.json`. The daemon writes it for the app to show; an event
/// for it would break older apps.
public struct HostSupplyProblems: Codable, Equatable, Sendable {
  public struct Host: Codable, Equatable, Sendable {
    public var settings: String?
    /// By the Mac's name of the project.
    public var templates: [String: String] = [:]
    public var isAway = false
    /// Why Nod cannot run there although it is on for the Mac.
    public var nod: String?
  }

  static let fileName = "host-supplies.json"

  public var hosts: [String: Host] = [:]

  static func read(in directory: URL) -> HostSupplyProblems {
    (try? Data(contentsOf: directory.appendingPathComponent(fileName)))
      .flatMap { try? JSONDecoder().decode(HostSupplyProblems.self, from: $0) }
      ?? HostSupplyProblems()
  }

  /// Lines about the project at `path`, for a person. Empty for a project on this machine.
  public static func lines(
    forProjectPath path: String, in directory: URL = SupportDirectory.url
  ) -> [String] {
    guard let location = RemoteProjectLocation.parse(projectPath: path),
      let host = read(in: directory).hosts[DelegatedProjects.host(of: location)]
    else { return [] }
    let away =
      host.isAway
      ? "Changes to your settings and templates arrive when \(location.host) can be reached." : nil
    return [host.settings, host.nod, host.templates[path], away].compactMap { $0 }
  }

  func save(in directory: URL) {
    let url = directory.appendingPathComponent(Self.fileName)
    do {
      if hosts.isEmpty {
        try? FileManager.default.removeItem(at: url)
      } else {
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
      }
    } catch {
      DaemonLog.shared.record("host-supplies", [("not-saved", "\(error)")])
    }
  }
}
