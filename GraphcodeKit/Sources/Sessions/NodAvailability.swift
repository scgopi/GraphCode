import Foundation

/// The one answer to "can Nod run for this project?", asked by the new-loop form, the CLI,
/// the store that creates loops and everything that would launch or show one.
public enum NodAvailability {
  public enum Refusal: Equatable, Sendable {
    /// `FeatureRamps.nod` is off for this install.
    case notEnabled
    /// The project's loops run on another machine than the person's Mac.
    case remoteMachine
    /// This Mac runs the project over ssh. Its machine could run it instead.
    case overSSH
    /// Its machine cannot run it instead. Why, as sentences without the last end.
    case notMovable(String)
    /// What is missing on the machine that owns the project, as one sentence without its end.
    case missingThere(String)

    /// Beside a greyed menu row.
    public var note: String {
      switch self {
      case .notEnabled: return "not available yet"
      case .remoteMachine: return "not on remote machines yet"
      case .overSSH: return "not over ssh"
      case .notMovable: return "not on that machine"
      case .missingThere: return "not on that machine yet"
      }
    }

    public var sentence: String {
      let name = CLISessionBackendKind.nod.fullName
      switch self {
      case .notEnabled: return "\(name) is not enabled on this install yet"
      case .remoteMachine: return "\(name) can't run on remote machines yet"
      case .overSSH: return "\(name) can't run while this Mac runs the project over ssh"
      case .notMovable(let sentence), .missingThere(let sentence): return sentence
      }
    }
  }

  /// Wins over the host's mark, for tests only.
  @TaskLocal static var hostOverride: Bool?

  private static var isHost: Bool {
    hostOverride ?? RemoteDaemons.isHost(directory: SupportDirectory.url)
  }

  /// `nil` when a Nod loop of this project may be created and launched.
  public static func refusal(forProjectAt path: String?) -> Refusal? {
    if let refusal = placeRefusal(forProjectAt: path) { return refusal }
    return NodRuntimeLocator.isRampedOn ? nil : .notEnabled
  }

  /// The part of `refusal` that is about where the project's loops run.
  public static func placeRefusal(forProjectAt path: String?) -> Refusal? {
    if isHost { return refusalOnHost }
    guard let path, let location = RemoteProjectLocation.parse(projectPath: path) else {
      return nil
    }
    return refusal(at: location, projectPath: path)
  }

  /// A host has neither an app nor a ramp of its own: its Mac says whether Nod is on, and puts
  /// the files there.
  private static var refusalOnHost: Refusal? {
    guard NodRuntimeLocator.isRampedOn else { return .notEnabled }
    return NodRuntimeLocator.binaryURL() == nil
      ? .missingThere("\(CLISessionBackendKind.nod.fullName) has not arrived on this machine yet")
      : nil
  }

  /// By what this Mac's daemon wrote down about the host that owns the project.
  static func refusal(
    at location: RemoteProjectLocation, projectPath: String,
    in directory: URL = SupportDirectory.url
  ) -> Refusal? {
    guard DelegatedProjects(directory: directory).isRunByHost(projectPath) == true else {
      return NodRuntimeLocator.isRampedOn ? whileTheMacRunsIt(location, directory) : .remoteMachine
    }
    guard NodRuntimeLocator.isRampedOn else { return .notEnabled }
    let host = DelegatedProjects.host(of: location)
    let problem: String?
    if let tooOld = HostSupplyProblems.read(in: directory).hosts[host]?.nod {
      problem = tooOld
    } else if let note = HostNodNotes.read(in: directory).hosts[host] {
      problem = note.problem
    } else {
      problem = "\(CLISessionBackendKind.nod.fullName) has not arrived on \(location.host) yet"
    }
    return problem.map { .missingThere($0.hasSuffix(".") ? String($0.dropLast()) : $0) }
  }

  private static func whileTheMacRunsIt(
    _ location: RemoteProjectLocation, _ directory: URL
  ) -> Refusal {
    let name = CLISessionBackendKind.nod.fullName
    guard !location.isCodespace else { return .notMovable("\(name) can't run in a codespace") }
    let host = DelegatedProjects.host(of: location)
    guard let reason = UnfitHosts.read(in: directory).reasons[host] else { return .overSSH }
    return .notMovable(
      "\(name) can't run on \(location.host). "
        + (reason.hasSuffix(".") ? String(reason.dropLast()) : reason))
  }

  /// Why `backend` cannot run for the project. Every other backend can, as far as this knows.
  public static func placeRefusal(
    of backend: CLISessionBackendKind, forProjectAt path: String?
  ) -> Refusal? {
    backend == .nod ? placeRefusal(forProjectAt: path) : nil
  }

  /// Why the project cannot take these loops, or loops inside them.
  public static func placeRefusal(of graph: LoopGraph?, forProjectAt path: String?) -> Refusal? {
    guard graph?.nodesAtAnyDepth.contains(where: { $0.backend == .nod }) == true else {
      return nil
    }
    return placeRefusal(forProjectAt: path)
  }

  /// The ramp counts only for the draft itself: a composite made while Nod was on keeps its
  /// Nod loops when it is switched off.
  public static func refusal(of draft: NodeDraft, forProjectAt path: String?) -> Refusal? {
    draft.effectiveBackend == .nod
      ? refusal(forProjectAt: path) : placeRefusal(of: draft.subGraph, forProjectAt: path)
  }
}
