import Foundation
import GraphcodeKit

/// One bundle transfer the tray runs: what to call it, where its loops will land, and
/// the work itself. Built by `ProjectFeature.exportBundle`/`importLoops` — every Copy,
/// Paste, Export, Import, drag and move goes through those two — and run by
/// `TransferTrayFeature`, which owns the task so Cancel and Retry reach it from any
/// project.
///
/// `work` is re-run whole on Retry, so everything a retry should redo (reading the
/// pasteboard, fetching sessions) belongs inside it, and everything a retry must not
/// redo (asking for a file in a panel) happens before the job is built.
struct TransferJob: Equatable, Identifiable, Sendable {
  enum Verb: Equatable, Sendable {
    case copy
    case export
    case paste
    case importBundle
    case move
  }

  /// Where an incoming bundle's loops will appear — the canvas draws a placeholder card
  /// there while the transfer runs.
  struct Landing: Equatable, Sendable {
    var projectPath: String
    var parentID: UUID?
    var compositeID: UUID?
  }

  typealias Report = @Sendable (TransferEvent) -> Void
  typealias Work = @Sendable (_ report: @escaping Report) async throws -> TransferOutcome

  let id: UUID
  var verb: Verb
  /// The loop or folder being sent — "Lead" in "Copying “Lead”".
  var subject: String
  /// Where it is going — a parent loop's title, a folder, or `ssh://box`.
  var destination: String?
  var landing: Landing?
  let work: Work

  init(
    id: UUID = UUID(), verb: Verb, subject: String, destination: String? = nil,
    landing: Landing? = nil, work: @escaping Work
  ) {
    self.id = id
    self.verb = verb
    self.subject = subject
    self.destination = destination
    self.landing = landing
    self.work = work
  }

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.id == rhs.id && lhs.verb == rhs.verb && lhs.subject == rhs.subject
      && lhs.destination == rhs.destination && lhs.landing == rhs.landing
  }

  /// How a project reads as a destination: `ssh://box` or `codespace://name` for a remote
  /// folder, the folder's own name otherwise.
  static func placeName(forProjectPath path: String) -> String {
    if let remote = RemoteProjectLocation.parse(projectPath: path) {
      return (remote.isCodespace ? "codespace://" : "ssh://") + remote.host
    }
    let name = URL(fileURLWithPath: path).lastPathComponent
    return name.isEmpty ? path : name
  }
}

/// What a running job reports: a pipeline step, or — once a bundle is unpacked — how
/// many loops it holds, so "Pasting loops" can become "Pasting 3 loops".
enum TransferEvent: Equatable, Sendable {
  case step(TransferStep)
  case counted(loops: Int)
}

enum TransferOutcome: Equatable, Sendable {
  case copied
  case exported(URL)
  case landed(TransferLanded)
}

/// An import the daemon has taken. A move deletes its source from this once it lands:
/// `sourceNodeIDs` are the bundle's own (pre-import) ids in `sourceProject`.
struct TransferLanded: Equatable, Sendable {
  var projectPath: String
  /// The fresh top-level ids the daemon will broadcast.
  var nodeIDs: [UUID]
  var sourceProject: String?
  var sourceNodeIDs: [UUID] = []
}

/// Why a transfer stopped, in words the tray can show as they are.
struct TransferFailure: Error, Equatable, Sendable {
  var reason: String

  static let nothingToPaste = TransferFailure(
    reason: "Nothing to paste — copy a loop first, or copy a bundle .zip in Finder.")
  static let notABundle = TransferFailure(
    reason: "That file isn’t a GraphCode bundle.")
  static let nothingToExport = TransferFailure(reason: "There were no loops to export.")
  static let couldNotWrite = TransferFailure(reason: "The bundle couldn’t be written to disk.")

  static func unreachable(_ place: String) -> TransferFailure {
    TransferFailure(reason: "Couldn’t reach \(place) — no sessions could be installed there.")
  }

  static func daemonRefused(_ error: any Error) -> TransferFailure {
    TransferFailure(reason: "graphcoded didn’t take the import: \(error.localizedDescription)")
  }
}
