import Foundation
import GraphcodeKit

extension GhosttyTerminalView {
  /// Nod's half of `launchPrefix`: the runtime by absolute path, its state directory in
  /// the environment, and `nodArguments` on what its loop type starts with. `nil` for a
  /// remote project or a runtime that is not there, which leaves the pane a plain shell
  /// rather than a command that cannot run. The lineage brief rides a fresh launch only,
  /// as it does from `ZmxSessionLauncher.nodArguments`.
  func nodLaunchPrefix(settings: GraphcodeSettings, fresh: Bool = true) -> [String]? {
    guard remoteLocation == nil, let executable = NodRuntimeLocator.binaryURL()?.path,
      let nodeID = SurfaceRef.nodeID(fromZmxSessionName: sessionName)
    else { return nil }
    let goalFile = NodRuntimeLocator.stateDirectory(forNodeID: nodeID)
      .appendingPathComponent(NodProtocol.goalFileName).path
    let start = nodLoop.map(settings.nod.start(for:))
    let arguments = backend.nodArguments(
      nodeID: nodeID, loopType: loopType, settings: settings, start: start,
      missedPick: fresh
        ? nodLoop.flatMap { loop in
          start.flatMap { settings.nod.missedPick(of: loop, startingOn: $0) }
        } : nil,
      workingDirectory: effectiveWorkingDirectory,
      goalFile: loopType == .goalBased && FileManager.default.fileExists(atPath: goalFile)
        ? goalFile : nil,
      inheritFile: fresh ? lineage?.briefPath : nil,
      unattended: loopType == .timeBased || lineage?.kind == .compositeChild)
    let context = (start ?? settings.nod.start(for: loopType)).context
    let environment = NodRuntimeLocator.environment(
      forNodeID: nodeID, projectPath: projectPath, context: context
    )
    .merging([NodDirectStart.directVariable: "1"]) { $1 }
    .sorted { $0.key < $1.key }
    .map { "\($0.key)=\(PresenceHooks.singleQuoted($0.value))" }
    return ["exec", "env"] + environment + [PresenceHooks.singleQuoted(executable)]
      + arguments.map(PresenceHooks.singleQuoted)
  }

  /// `interactiveLoginShell` for every CLI. Nod needs none (`NodDirectStart`), only a shell that
  /// reads the quotes and the opening prompt's variable, and `zmx attach` starts that itself.
  func launchShell(_ parts: [String]) -> [String] {
    backend == .nod
      ? ["/bin/sh", "-c", parts.joined(separator: " ")] : Self.interactiveLoginShell(parts)
  }
}
