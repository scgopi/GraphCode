import Foundation

/// What somebody asked a new Nod loop to run on, as typed.
public struct NodWish: Codable, Equatable, Sendable {
  public var provider: String?
  /// An exact id, or a `ModelTier`.
  public var model: String?
  public var level: String?
  public var loopType: LoopType

  public init(
    provider: String? = nil, model: String? = nil, level: String? = nil, loopType: LoopType
  ) {
    self.provider = provider
    self.model = model
    self.level = level
    self.loopType = loopType
  }
}

/// The answer to `DaemonCommand.nodModels`. Strings where a newer daemon may know more.
public struct NodModelAnswer: Codable, Equatable, Sendable {
  public struct Provider: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    /// Runs the loops nobody chose a provider for.
    public var isDefault: Bool
    /// Why no loop can start on it now.
    public var problem: String?
    /// `nil` while nobody has looked.
    public var isSignedIn: Bool?
    public var models: [Model]
  }

  public struct Model: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    /// Empty when it has none, `nil` when nobody has said.
    public var levels: [String]?
  }

  public var providers: [Provider]
  /// What the wish comes to, always with a model.
  public var pick: NodPick?
  public var refusal: String?
  public var warnings: [String]
}

/// Which providers the app last found signed in: yes or no for each, and nothing about whom.
public enum NodSignIns {
  static func file(in directory: URL) -> URL {
    directory.appendingPathComponent("nod/sign-ins.json")
  }

  public static func read(in directory: URL = SupportDirectory.url) -> [NodEngine: Bool] {
    guard let data = try? Data(contentsOf: file(in: directory)),
      let found = try? JSONDecoder().decode([String: Bool].self, from: data)
    else { return [:] }
    return Dictionary(
      found.compactMap { entry in NodEngine(rawValue: entry.key).map { ($0, entry.value) } },
      uniquingKeysWith: { $1 })
  }

  /// Never in a test, whose sign-ins are made up.
  public static func noteFromApp(_ isSignedIn: Bool, _ engine: NodEngine) {
    if !NodRuntimeLocator.isTestHost { note(isSignedIn, engine, in: SupportDirectory.url) }
  }

  static func note(_ isSignedIn: Bool, _ engine: NodEngine, in directory: URL) {
    var known = read(in: directory)
    guard known[engine] != isSignedIn else { return }
    known[engine] = isSignedIn
    let file = file(in: directory)
    let named = Dictionary(uniqueKeysWithValues: known.map { ($0.key.rawValue, $0.value) })
    try? FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    guard let data = try? JSONEncoder().encode(named) else { return }
    try? FileManager.default.removeItem(at: file)
    FileManager.default.createFile(
      atPath: file.path, contents: data, attributes: [.posixPermissions: 0o600])
  }

  /// What `graphcode-nod --engines` last said of the programs a person installed.
  static func ofPrograms(from data: Data) -> [NodEngine: Bool] {
    struct Program: Decodable {
      var engine: String
      var isInstalled: Bool
      var isSignedIn: Bool
    }
    struct Listing: Decodable { var engines: [Program] }
    guard let listing = try? JSONDecoder().decode(Listing.self, from: data) else { return [:] }
    return Dictionary(
      listing.engines.compactMap { program in
        NodEngine(rawValue: program.engine).map { ($0, program.isInstalled && program.isSignedIn) }
      }, uniquingKeysWith: { $1 })
  }
}

/// Lists what a new Nod loop can run on, and turns a wish into one exact choice or a reason.
public struct NodModelDesk {
  var settings: NodSettings
  var engines: [NodEngine]
  var signIns: [NodEngine: Bool]

  public init(settings: NodSettings, engines: [NodEngine], signIns: [NodEngine: Bool]) {
    self.settings = settings
    self.engines = engines
    self.signIns = signIns
  }

  /// As this machine is now.
  public static func here(directory: URL = SupportDirectory.url) -> NodModelDesk {
    NodRuntimeLocator.loadModelLists()
    let settings = GraphcodeSettingsStore.load().nod
    if NodAvailability.isHost {
      return NodModelDesk(
        settings: HostNodSettings(settings).onAHost, engines: [.copilotSDK], signIns: [:])
    }
    let programs =
      (try? Data(contentsOf: NodRuntimeLocator.programsFile)).map(NodSignIns.ofPrograms) ?? [:]
    return NodModelDesk(
      settings: settings,
      engines: NodEngine.allCases.filter { $0 != .openCode || NodModelCatalog.isOn($0) },
      signIns: NodSignIns.read(in: directory).merging(programs) { $1 })
  }

  struct Refusal: Error { var reason: String }

  public func answer(_ wish: NodWish?) -> NodModelAnswer {
    let loopType = wish?.loopType ?? .sketch
    let main = settings.start(for: loopType).engine
    var answer = NodModelAnswer(
      providers: engines.map { engine in
        NodModelAnswer.Provider(
          id: engine.rawValue, name: engine.displayName, isDefault: engine == main,
          problem: problem(with: engine, for: loopType), isSignedIn: signIns[engine],
          models: NodModelCatalog.models(for: engine).map {
            .init(id: $0.id, name: $0.displayName, levels: $0.levels?.map(\.rawValue))
          })
      }, pick: nil, refusal: nil, warnings: [])
    guard let wish else { return answer }
    do {
      answer.pick = try pick(wish, else: main, warnings: &answer.warnings)
    } catch let refusal as Refusal {
      answer.refusal = refusal.reason
    } catch {
      answer.refusal = "\(error)"
    }
    return answer
  }

  private func problem(with engine: NodEngine, for loopType: LoopType) -> String? {
    let name = engine.displayName
    switch settings.obstacle(to: NodPick(engine: engine, model: nil), for: loopType) {
    case .off: return "\(name) is switched off for Nod"
    case .signedOut: return "\(name) is not signed in"
    case .needsAPerson: return "\(name) cannot run a \(loopType.nodArgument) loop"
    case .modelGone, nil: break
    }
    return signIns[engine] == false
      ? "\(name) was not signed in when GraphCode last looked (Settings › Agents)" : nil
  }

  private func pick(
    _ wish: NodWish, else main: NodEngine, warnings: inout [String]
  ) throws -> NodPick {
    var engine = main
    if let named = wish.provider {
      guard let found = engines.first(where: { $0.rawValue == named }) else {
        throw Refusal(
          reason: "there is no provider \(named) here. Possible: "
            + engines.map(\.rawValue).joined(separator: ", "))
      }
      engine = found
    }
    // Before the sign-in: where the model is may be the better answer.
    let model = try model(wish, on: engine, isNamed: wish.provider != nil)
    if let problem = problem(with: engine, for: wish.loopType) {
      let others = engines.filter { self.problem(with: $0, for: wish.loopType) == nil }
      throw Refusal(
        reason: problem
          + (others.isEmpty
            ? "" : ". Possible now: " + others.map(\.rawValue).joined(separator: ", ")))
    }
    if signIns[engine] == nil {
      warnings.append("whether \(engine.displayName) is signed in is not known here")
    }
    if engine == .copilotSDK,
      let account = NodModelCatalog.account(NodModelCatalog.discoveredCopilotModels),
      !account.contains(model.id), model.id != "auto"
    {
      warnings.append("your Copilot account did not list \(model.id) when it was last asked")
    }
    return NodPick(
      engine: engine, model: model.id, level: try level(wish.level, of: model, &warnings))
  }

  private func model(_ wish: NodWish, on engine: NodEngine, isNamed: Bool) throws -> NodModel {
    guard let id = wish.model else {
      let start = settings.start(for: wish.loopType)
      return start.engine == engine
        ? start.model
        : NodModelCatalog.model(of: NodPick(engine: engine, model: nil), for: wish.loopType)
    }
    if let tier = ModelTier(rawValue: id) {
      return NodModelCatalog.model(for: tier, engine: engine)
    }
    if let model = NodModelCatalog.model(id: id, engine: engine) { return model }
    let ids = NodModelCatalog.models(for: engine).map(\.id).joined(separator: ", ")
    var reason = "\(engine.displayName) has no model \(id) here. Possible: \(ids)"
    let owners = engines.filter { $0 != engine && NodModelCatalog.model(id: id, engine: $0) != nil }
    if !owners.isEmpty {
      let named = owners.map { "--provider \($0.rawValue)" }.joined(separator: " or ")
      reason =
        "\(id) is a model of \(owners.map(\.displayName).joined(separator: " and ")), and "
        + (isNamed ? "not of" : "this loop would run on")
        + " \(engine.displayName). Add \(named), or take one of: \(ids)"
    }
    throw Refusal(reason: reason)
  }

  private func level(
    _ named: String?, of model: NodModel, _ warnings: inout [String]
  ) throws -> NodEffort? {
    guard let named else { return nil }
    let known = (model.levels ?? NodEffort.allCases).map(\.rawValue)
    guard let level = NodEffort(rawValue: named), known.contains(named) else {
      throw Refusal(
        reason: known.isEmpty
          ? "\(model.id) has no levels, so leave out --level"
          : "\(model.id) has no level \(named). Possible: " + known.joined(separator: ", "))
    }
    if model.levels == nil {
      warnings.append(
        "which levels \(model.id) has is not known here; Nod takes the nearest lower one")
    }
    return level
  }
}
