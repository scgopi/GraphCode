import Foundation

/// One call of a handover from the Mac to the host. It travels over ssh to a process made for
/// it: a line of JSON and then a bundle on stdin, and the same on stdout.
///
/// The two machines may run different versions, so what is sent is this and not the Mac's whole
/// `HandoverRecord`.
struct HandoverCall: Codable, Equatable, Sendable {
  enum Name: String, Codable, Sendable {
    case freeze, thaw, bundle, stage, manifest, install, putBack, discard, start, letGo, close
    /// The Mac has handed on every message it held.
    case delivered
    /// Belongs to no handover: it changes nothing, and answers with `HostInspection`.
    case inspect
  }

  /// Goes up when a host that does not know the change would do the wrong thing.
  static let currentFormat = 1
  static let mostHeaderBytes = 64 * 1_024
  static let mostBodyBytes = HandoverBundle.mostBytes + 8 * 1_024 * 1_024

  var format = Self.currentFormat
  var name: Name
  var id: UUID
  var position: HandoverRecord.Position
  /// The project's real path on the host.
  var project: String
  /// What the Mac calls it.
  var macName: String?
  /// Seconds for the effect on the host, shorter than the Mac waits.
  var limit: TimeInterval

  func encoded(body: Data = Data()) throws -> Data {
    var data = try JSONEncoder().encode(self)
    data.append(UInt8(ascii: "\n"))
    data.append(body)
    return data
  }
}

/// What GraphCode on the host knows that its setup script does not.
struct HostInspection: Codable, Equatable, Sendable {
  static let mostProjects = 1_000

  /// The projects its daemon runs, apart from the one that was asked about.
  var otherProjects: [String] = []
  /// What is already there for the folder although no Mac has ever handed it over.
  var foreignGraph: String?
}

struct HandoverAnswer: Codable, Equatable, Sendable {
  enum Refusal: String, Codable, Sendable {
    /// The Mac has gone on since it made this call.
    case over
    /// The host works on the project again, by itself.
    case thawed
    /// It is not certain that it was done, and it may be asked again.
    case busy
    /// One of the two machines has to be updated first.
    case version
    case failed
  }

  var refusal: Refusal?
  var reason: String?
  var manifest: String?
  /// How many bytes of a bundle follow.
  var bytes = 0

  static let longestReason = 500

  /// What a login shell prints of its own comes before this.
  static let mark = Data("\ngraphcode-handover-answer:".utf8)

  func encoded(body: Data = Data()) throws -> Data {
    var answer = self
    answer.bytes = body.count
    var data = Self.mark
    data.append(try JSONEncoder().encode(answer))
    data.append(UInt8(ascii: "\n"))
    data.append(body)
    return data
  }

  /// Nil when the host's process ended before it had answered, or the answer was cut short.
  static func read(_ output: Data) -> (answer: HandoverAnswer, body: Data)? {
    guard let mark = output.range(of: mark),
      let end = output[mark.upperBound...].prefix(HandoverCall.mostHeaderBytes)
        .firstIndex(of: UInt8(ascii: "\n")),
      var answer = try? JSONDecoder().decode(
        HandoverAnswer.self, from: output[mark.upperBound..<end])
    else { return nil }
    let body = output[(end + 1)...]
    guard answer.bytes >= 0, body.count == answer.bytes else { return nil }
    answer.reason = answer.reason.map(readable)
    return (answer, Data(body))
  }
}

extension HandoverAnswer {
  /// It comes from another machine, and a person reads it as it is.
  private static func readable(_ text: String) -> String {
    let safe = text.unicodeScalars.map {
      CharacterSet.controlCharacters.contains($0) ? " " : Character($0)
    }
    return String(String(safe).prefix(longestReason))
  }
}

// A Windows machine is never the host of a handover.
#if !os(Windows)
  /// Answers one `HandoverCall` on the host.
  public struct HandoverCallRunner: Sendable {
    /// What only the running daemon can do. Each has done all of its work when it returns.
    protocol Daemon: Sendable {
      func freeze(_ project: String, limit: TimeInterval) throws
      func thaw(_ project: String, limit: TimeInterval) throws
      func start(_ project: String, limit: TimeInterval) throws
      func letGo(_ project: String, limit: TimeInterval) throws
      func delivered(_ project: String, limit: TimeInterval) throws
    }

    /// The daemon gives up before this process does, so that its reason reaches the Mac.
    static let headStart: TimeInterval = 30
    static let longestLimit: TimeInterval = 1_700

    let supportDirectory: URL
    let daemon: any Daemon
    /// `_exit`, except in tests. See `HandoverMarks.perform`.
    let expire: @Sendable () -> Void

    /// `started` is when this process began, before it read `input`.
    func answer(_ input: Data, started: Date) -> Data {
      var result: (HandoverAnswer, Data)
      do {
        let (call, body) = try Self.read(input)
        result =
          call.name == .inspect
          ? (HandoverAnswer(), try JSONEncoder().encode(inspect(call)))
          : try perform(call, body, started: started)
      } catch {
        result = (Self.refusal(of: error), Data())
      }
      return (try? result.0.encoded(body: result.1)) ?? Data()
    }

    private struct Refused: Error {
      let refusal: HandoverAnswer.Refusal
      let reason: String
    }

    private struct Format: Codable { let format: Int }

    private static func read(_ input: Data) throws -> (HandoverCall, Data) {
      guard let end = input.prefix(HandoverCall.mostHeaderBytes).firstIndex(of: UInt8(ascii: "\n"))
      else { throw Refused(refusal: .failed, reason: "The request did not arrive whole.") }
      let header = input[input.startIndex..<end]
      if let format = try? JSONDecoder().decode(Format.self, from: header).format,
        format != HandoverCall.currentFormat
      {
        throw Refused(
          refusal: .version,
          reason: format > HandoverCall.currentFormat
            ? "GraphCode on the host is too old for this Mac. Choose Update GraphCode on This Host, "
              + "then try again."
            : "GraphCode on this Mac is too old for the host. Update this Mac, then try again.")
      }
      guard var call = try? JSONDecoder().decode(HandoverCall.self, from: header) else {
        throw Refused(refusal: .failed, reason: "The host did not understand the request.")
      }
      guard call.project.hasPrefix("/"), !call.project.contains("\0"),
        call.limit > headStart, call.limit <= longestLimit
      else { throw Refused(refusal: .failed, reason: "The host did not accept the request.") }
      // As the daemon spells it, or the two would mean different files.
      call.project = ProjectRegistry.canonicalize(call.project)
      return (call, Data(input[(end + 1)...]))
    }

    private func inspect(_ call: HandoverCall) -> HostInspection {
      // To make a `ProjectPersistence` creates this folder, and an inspection changes nothing.
      let hasProjects = FileManager.default.fileExists(
        atPath: supportDirectory.appendingPathComponent("projects").path)
      let open =
        hasProjects
        ? ProjectPersistence(baseDirectory: supportDirectory).loadOpenProjects()
          .filter { $0.hasPrefix("/") } : []
      let owned = ProjectOwnership.ownedByHost(in: supportDirectory).map(\.path)
      let others = Set((open + owned).map { ProjectRegistry.canonicalize($0) })
        .subtracting([call.project])
      return HostInspection(
        otherProjects: Array(others.sorted().prefix(HostInspection.mostProjects)),
        foreignGraph: foreignGraph(call))
    }

    /// A record of who owns the project says that a graph here came from a Mac.
    private func foreignGraph(_ call: HandoverCall) -> String? {
      do {
        guard try ProjectOwnership.read(path: call.project, in: supportDirectory) == nil
        else { return nil }
        let loops = try HandoverFiles(
          supportDirectory: supportDirectory, project: call.project, id: call.id
        ).loops()
        guard let loops, loops > 0 else { return nil }
        return "a graph with \(loops) \(loops == 1 ? "loop" : "loops")"
      } catch {
        return "a graph that cannot be read"
      }
    }

    private func perform(
      _ call: HandoverCall, _ body: Data, started: Date
    ) throws -> (HandoverAnswer, Data) {
      let end = ContinuousClock.now + .seconds(call.limit - Self.headStart)
      return try HandoverMarks(supportDirectory: supportDirectory).perform(
        call.id, at: call.position, started: started, closes: call.name == .close,
        limit: call.limit, least: Self.headStart, expire: expire
      ) {
        let files = HandoverFiles(
          supportDirectory: supportDirectory, project: call.project, id: call.id)
        let freezes = HandoverFreezes(supportDirectory: supportDirectory)
        let arrivals = HandoverArrivals(supportDirectory: supportDirectory)
        let limit = (end - ContinuousClock.now).inSeconds
        switch call.name {
        case .freeze:
          // First, so that a daemon that restarts from here on keeps the project still too.
          try freezes.freeze(call.project, attempt: call.id)
          try daemon.freeze(call.project, limit: limit)
        case .thaw:
          // First, so that a daemon that restarts from here on works on the project.
          try freezes.thaw(call.project, attempt: call.id)
          try daemon.thaw(call.project, limit: limit)
        case .bundle:
          guard try freezes.renew(call.project, attempt: call.id) else {
            throw Refused(refusal: .thawed, reason: "The host works on the project again.")
          }
          let bundle = try files.bundle()
          return (HandoverAnswer(manifest: bundle.manifest), try bundle.encoded())
        case .stage: try files.stage(HandoverBundle(encoded: body))
        case .manifest:
          return (HandoverAnswer(manifest: try files.stagedBundle()?.manifest), Data())
        case .install:
          try files.install()
          if let macName = call.macName { try arrivals.expect(call.project, macName: macName) }
        case .putBack:
          try arrivals.forget(call.project)
          try files.putBack()
        case .discard: try files.discard()
        case .start: try daemon.start(call.project, limit: limit)
        case .delivered: try daemon.delivered(call.project, limit: limit)
        case .letGo:
          try daemon.letGo(call.project, limit: limit)
          // Last: until the daemon has forgotten the project, it must not open it again.
          try freezes.thaw(call.project, attempt: call.id)
        case .close, .inspect: break
        }
        return (HandoverAnswer(), Data())
      }
    }

    private static func refusal(of error: any Error) -> HandoverAnswer {
      switch error {
      case let refused as Refused:
        return HandoverAnswer(refusal: refused.refusal, reason: refused.reason)
      case HandoverMarks.MarkError.over:
        return HandoverAnswer(refusal: .over, reason: "The handover has gone on without this call.")
      case HandoverMarks.MarkError.damaged:
        return HandoverAnswer(
          refusal: .failed, reason: "The host cannot read how far this handover is.")
      case HandoverMarks.MarkError.busy:
        return HandoverAnswer(
          refusal: .busy,
          reason: "Another handover on the host was still busy.")
      case HandoverFreezes.FreezeError.heldByAnother:
        return HandoverAnswer(refusal: .failed, reason: "Another Mac is taking the project back.")
      case HandoverFailure.unreachable(let reason):
        return HandoverAnswer(refusal: .busy, reason: reason)
      case HandoverFailure.refused(let reason):
        return HandoverAnswer(refusal: .failed, reason: reason)
      default: return HandoverAnswer(refusal: .failed, reason: "\(error)")
      }
    }
  }
#endif
