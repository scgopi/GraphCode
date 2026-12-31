import Foundation

/// Finds `graphcode-nod` and the directory a node's runtime keeps its state in.
///
/// Never a PATH lookup. Nod ships inside the app, so the binary a session runs is the one
/// that matches the app's protocol version — a `graphcode-nod` someone put on their PATH
/// could be any version at all.
public enum NodRuntimeLocator {
  /// Wins over everything below. A `var` only so tests can launch against a fixture
  /// without touching the process environment the rest of the suite reads.
  static var binaryOverride: URL?

  /// Wins over `rampFlag`, for tests only.
  static var rampOverride: Bool?

  /// Wins over both overrides, for the task of one test: suites run side by side.
  @TaskLocal static var rampHere: Bool?
  /// For a test that turns Nod off and on under running work.
  @TaskLocal static var switchHere: (@Sendable () -> Bool)?
  @TaskLocal static var binaryHere: URL?

  /// Present while `FeatureRamps.nod` is on for this install. The app mirrors the ramp
  /// here because `graphcoded` and the CLI have no ramps of their own; deleting
  /// docs/ramps.json's entry is the kill switch for both, from the app's next launch.
  public static var rampFlag: URL {
    SupportDirectory.url.appendingPathComponent("nod", isDirectory: true)
      .appendingPathComponent("ramp.on")
  }

  /// Present while an installed engine's own switch is on. The runtime looks for it before
  /// it starts the program.
  public static func engineFlag(_ engine: NodEngine) -> URL {
    if engine == .codex { return planFlag }
    return SupportDirectory.url.appendingPathComponent("nod", isDirectory: true)
      .appendingPathComponent("\(engine.rawValue).on")
  }

  /// Present while Codex may use the person's ChatGPT plan. Not `codex.on`: 0.1.94-beta3 would
  /// take that as leave to use the sign-in of the person's own Codex.
  public static var planFlag: URL {
    SupportDirectory.url.appendingPathComponent("nod/codex-plan.on")
  }

  /// The test host shares ~/.graphcode with whatever Nod this Mac has installed; its
  /// answers must come from the overrides above, never from that install.
  static let isTestHost = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

  /// Whether Nod may be created or launched at all on this install. A host does as its Mac said
  /// last.
  public static var isRampedOn: Bool {
    if let isOn = switchHere?() ?? rampHere ?? rampOverride { return isOn }
    guard !isTestHost else { return false }
    return HostSettingsFile().hasNod ?? FileManager.default.fileExists(atPath: rampFlag.path)
  }

  /// The runtime's directory inside the app bundle — `graphcode-nod` with what it loads
  /// beside it (NodRuntime/scripts/package.sh).
  public static let bundledDirectory = "Contents/Helpers/nod"
  /// Where `DaemonBootstrap` copies that directory, under the support directory's `bin`.
  public static let installedDirectory = "nod"

  /// Tried in order: the development override, the running app's bundle, then the copy
  /// `DaemonBootstrap` installs under the support directory's `bin` — the only one
  /// `graphcoded` can see, since it runs from there with no bundle of its own.
  public static func binaryURL(bundle: Bundle = .main) -> URL? {
    guard isRampedOn else { return nil }
    if let binary = binaryHere ?? binaryOverride { return binary }
    if let path = NodRuntimeLocation.developmentOverride {
      return URL(fileURLWithPath: path)
    }
    let name = CLISessionBackendKind.nod.executableName ?? "graphcode-nod"
    // By the link and not by the version, so a loop that starts again after an update runs the
    // new one.
    if RemoteDaemons.isHost(directory: SupportDirectory.url) {
      return binaryOnHost(in: SupportDirectory.url)
    }
    let candidates = [
      bundle.bundleURL.appendingPathComponent("\(bundledDirectory)/\(name)"),
      SupportDirectory.binDirectory.appendingPathComponent("\(installedDirectory)/\(name)"),
    ]
    guard !isTestHost else { return nil }
    return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
  }

  /// The copy `graphcoded` starts chats with, which the app installs from its bundle.
  public static func daemonBinaryURL(in directory: URL = SupportDirectory.url) -> URL? {
    guard isRampedOn else { return nil }
    if let binary = binaryHere ?? binaryOverride { return binary }
    if let path = NodRuntimeLocation.developmentOverride {
      return URL(fileURLWithPath: path)
    }
    if RemoteDaemons.isHost(directory: directory) { return binaryOnHost(in: directory) }
    guard !isTestHost else { return nil }
    let name = CLISessionBackendKind.nod.executableName ?? "graphcode-nod"
    let binary = SupportDirectory.binDirectory
      .appendingPathComponent("\(installedDirectory)/\(name)")
    return FileManager.default.isExecutableFile(atPath: binary.path) ? binary : nil
  }

  /// `HostSetupScript` puts Nod beside the daemon it belongs to.
  static func binaryOnHost(in directory: URL) -> URL? {
    let name = CLISessionBackendKind.nod.executableName ?? "graphcode-nod"
    let binary = directory.appendingPathComponent("current/nod/\(name)")
    return FileManager.default.isExecutableFile(atPath: binary.path) ? binary : nil
  }

  /// Makes `CLISessionBackendKind.nod.isSpiked` mean "this process could launch it": the
  /// ramp is on and a runtime is present. Called once by the app, the daemon and the CLI.
  public static func installAvailability() {
    NodRuntimeLocation.isAvailable = { binaryURL() != nil }
    NodModelCatalog.isOn = { engine in
      !engine.isInstalledProgram
        || FileManager.default.fileExists(atPath: engineFlag(engine).path)
    }
  }

  public static var copilotModelsFile: URL {
    SupportDirectory.url.appendingPathComponent("nod/copilot-models.json")
  }
  public static var claudeModelsFile: URL {
    SupportDirectory.url.appendingPathComponent("nod/claude-models.json")
  }
  public static var programsFile: URL {
    SupportDirectory.url.appendingPathComponent("nod/engines.json")
  }

  /// Takes up the models the app last found, so that `graphcoded` knows which are offered.
  public static func loadModelLists(
    copilot: URL = copilotModelsFile, programs: URL = programsFile,
    claude: URL = claudeModelsFile
  ) {
    if let data = try? Data(contentsOf: claude) {
      let models = NodModelCatalog.listedModels(from: data)
      if !models.isEmpty { NodModelCatalog.discoveredClaudeModels = models }
    }
    if let data = try? Data(contentsOf: copilot) { NodModelCatalog.takeUpCopilotModels(from: data) }
    if let models = (try? Data(contentsOf: programs)).flatMap(NodModelCatalog.programModels) {
      NodModelCatalog.discoveredProgramModels = models
    }
  }

  /// `$NOD_STATE` for a node — under the support directory, so a moved workspace keeps
  /// its Nod state with everything else it owns.
  public static func stateDirectory(forNodeID nodeID: UUID) -> URL {
    SupportDirectory.url.appendingPathComponent("nod", isDirectory: true)
      .appendingPathComponent(nodeID.uuidString, isDirectory: true)
  }

  public static func eventsFile(forNodeID nodeID: UUID) -> URL {
    stateDirectory(forNodeID: nodeID).appendingPathComponent(NodProtocol.eventsFileName)
  }

  public static func controlSocket(forNodeID nodeID: UUID) -> URL {
    stateDirectory(forNodeID: nodeID).appendingPathComponent(NodProtocol.controlSocketName)
  }

  /// The session's environment: its state directory, which node it is, and its project.
  public static func environment(
    forNodeID nodeID: UUID, projectPath: String? = nil, context: NodContext? = nil
  ) -> [String: String] {
    var environment = [
      NodProtocol.stateDirectoryVariable: stateDirectory(forNodeID: nodeID).path,
      NodProtocol.nodeIDVariable: nodeID.uuidString,
    ]
    environment[NodProtocol.projectPathVariable] = projectPath
    // Always set, or a loop started from inside another one would get that one's size.
    environment[NodProtocol.contextVariable] = context?.rawValue ?? ""
    return environment
  }

  /// Runs the runtime itself with what the login shell set, for a caller that starts it as its
  /// own child. Until the shell answered, Nod asks it and says in the chat that it waits.
  public static func directEnvironment(for environment: [String: String]) -> [String: String] {
    NodLoginVariables.shared.renew()
    return environment.merging(NodLoginVariables.shared.environment) { $1 }
      .merging([NodDirectStart.directVariable: "1"]) { $1 }
  }

  /// Runs the runtime under the person's login shell, as every session is, so it finds the
  /// same `git`, `node` and CLIs. `nil` when there is no runtime to run.
  public static func loginShellInvocation(arguments: [String]) -> [String]? {
    guard let binary = binaryURL()?.path else { return nil }
    return ZmxSessionLauncher.loginShellInvocation(of: binary, arguments: arguments)
  }

  /// Writes a goal loop's condition where `--goal-file` points, or `nil` for a node with
  /// no goal. Rewritten every launch, so a goal edited between passes is the one evaluated.
  public static func writeGoal(of node: LoopNode) -> URL? {
    guard node.loopType == .goalBased, let goal = node.goal else { return nil }
    let directory = stateDirectory(forNodeID: node.id)
    let file = directory.appendingPathComponent(NodProtocol.goalFileName)
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try Data(goal.summary.utf8).write(to: file, options: .atomic)
      return file
    } catch {
      return nil
    }
  }
}
