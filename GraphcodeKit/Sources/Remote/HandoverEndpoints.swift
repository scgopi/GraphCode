import Foundation

/// The host's ownership record as it was read. `owner` is nil when there is none.
struct HandoverOwner: Equatable, Sendable {
  var number: Int
  var owner: ProjectOwnership.Owner?
  /// The attempt that wrote it.
  var by: UUID?
}

/// What the check found on the host, which it did not change.
struct HandoverHostState: Equatable, Sendable {
  var path: String
  var owner: HandoverOwner
  var hasDaemon: Bool
  /// Whether its daemon lists `settings.v1`. True without a daemon: the one it gets does.
  var takesSettings: Bool
  /// The other projects its daemon runs.
  var otherProjects: [String]
  /// What GraphCode there already holds for the folder that no handover of this Mac put there.
  var foreignGraph: String?
  /// Why the host cannot run a daemon.
  var refusal: String?
  var startsAfterReboot = true
}

/// What a person has to be shown before a handover, and must confirm.
struct HandoverPreview: Equatable, Sendable {
  /// Why it would be refused.
  var refusal: String?
  /// This Mac's settings, permissions included, will apply to these too.
  var otherProjects: [String]
  var startsAfterReboot = true
}

enum HandoverFailure: Error, Equatable, CustomStringConvertible {
  /// No answer. What was asked may have been done, or may still be done.
  case unreachable(String)
  /// Not done, and asking again will not help.
  case refused(String)
  /// Not done: the number is not the one that was expected.
  case ownerChanged(HandoverOwner)

  var description: String {
    switch self {
    case .unreachable(let reason), .refused(let reason): return reason
    case .ownerChanged: return "the project's owner has changed"
    }
  }
}

/// The calls either machine answers. Each has its own time limit, can be repeated, and has
/// done all of its work when it returns.
///
/// The engine stops waiting at the limit, and the call can still get to its work after that.
/// So right before its effect, under the lock that guards it, every call that changes something
/// compares `record.position`: on the Mac with the saved record, on the host with the highest
/// one it has seen of `record.id`. It does nothing when it is behind, or the attempt is over.
/// Only the ownership record is guarded by its number instead.
protocol HandoverSide: Sendable {
  /// Stops everything that changes the project or starts its loops, waits for what is under
  /// way, and saves it. Lasts across a restart. Commands are held from here on.
  func freeze(_ record: HandoverRecord) async throws
  /// Lets this side work on the project again, what it held included.
  func thaw(_ record: HandoverRecord) async throws
  func bundle(_ record: HandoverRecord) async throws -> HandoverBundle
  /// Keeps the bundle apart from everything that is read.
  func stage(_ bundle: HandoverBundle, _ record: HandoverRecord) async throws
  /// The manifest of what is really staged, or nil without anything.
  func stagedManifest(_ record: HandoverRecord) async throws -> String?
  /// Puts the staged files where the daemon reads them. What was there is kept for `putBack`.
  func install(_ record: HandoverRecord) async throws
  func putBack(_ record: HandoverRecord) async throws
  /// Removes what was staged. What `install` replaced stays.
  func discard(_ record: HandoverRecord) async throws
  /// Opens the project and adopts its sessions.
  func start(_ record: HandoverRecord) async throws
}

protocol HandoverMac: HandoverSide {
  /// The size of the graph as v2 carries it.
  func graphBytes(_ record: HandoverRecord) async throws -> Int
  /// Another workspace on this Mac that uses the same host.
  func workspaceUsingHost(_ record: HandoverRecord) async throws -> String?
  /// Rollback: holds new commands and empties the outbox of this project's old ones.
  func hold(_ record: HandoverRecord) async throws
  /// Notes the number the Mac may act on, durably.
  func note(_ number: Int, _ record: HandoverRecord) async throws
  /// Puts the project on the delegated list or takes it off, and has the hub follow at once.
  func follow(_ owner: ProjectOwnership.Owner, _ record: HandoverRecord) async throws
  /// Hands what was held to the new owner, each with its id, then stops holding. False when
  /// some of it is still on its way.
  func deliver(_ record: HandoverRecord) async throws -> Bool
}

protocol HandoverHost: HandoverSide {
  func inspect(_ record: HandoverRecord) async throws -> HandoverHostState
  func owner(_ record: HandoverRecord) async throws -> HandoverOwner
  /// Writes the next number for `owner` if `number` is still the current one, and returns it.
  /// The same attempt again succeeds.
  func setOwner(
    _ owner: ProjectOwnership.Owner, expecting number: Int, attempt: UUID,
    _ record: HandoverRecord
  ) async throws -> Int
  /// The same for the owner that is already there. Works with the ramp off.
  func raiseNumber(
    expecting number: Int, attempt: UUID, _ record: HandoverRecord
  ) async throws -> Int
  /// Removes the ownership record if it is number 1 and `attempt` wrote it.
  func forgetOwner(attempt: UUID, _ record: HandoverRecord) async throws
  /// Installs GraphCode's files for the host without starting anything, and refuses unless
  /// they are exactly this Mac's version. An undo leaves them.
  func installFiles(_ record: HandoverRecord) async throws
  func startService(_ record: HandoverRecord) async throws
  /// Gives the host's daemon this Mac's settings and keeps the ones it had. It must have them
  /// before it owns the project, because from then on it may open it by itself.
  func sendSettings(_ record: HandoverRecord) async throws
  func restoreSettings(_ record: HandoverRecord) async throws
  /// Does nothing while the host owns any project.
  func removeService(_ record: HandoverRecord) async throws
  /// Every message this Mac held is there, so the host need not hold back newer ones.
  func delivered(_ record: HandoverRecord) async throws
  /// Forgets the project and every name of it, and checks that the Mac's name is refused.
  func letGo(_ record: HandoverRecord) async throws
  /// The attempt is over: no call of it has an effect any more, except this one again.
  func close(_ record: HandoverRecord) async throws
}
