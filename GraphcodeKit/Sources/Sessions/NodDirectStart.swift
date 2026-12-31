import Foundation

/// Starts Nod without a login shell before it. A shell that reads slow start-up files, or hangs
/// in one, then no longer holds up a chat: the person's variables come from memory
/// (`NodLoginVariables`), or Nod asks the shell itself beside its start.
public enum NodDirectStart {
  /// Tells Nod that no login shell ran before it.
  public static let directVariable = "NOD_DIRECT"

  /// For the task of one test: whether the `zmx` here can start a program itself.
  @TaskLocal static var isPossibleHere: Bool?

  /// Whether this `zmx` knows `run -d --exec`. An older one would type the option into a shell.
  static func isPossible(zmxPath: String = ZmxLocator.binaryURL.path) -> Bool {
    if let isPossibleHere { return isPossibleHere }
    #if os(Windows)
      return false
    #else
      guard !NodRuntimeLocator.isTestHost else { return false }
      return ZmxAbility.shared.canExec(zmxPath)
    #endif
  }

  /// What stands after `zmx run <name> -d`.
  static func zmxInvocation(
    of binary: String, arguments: [String], environment: [String: String]
  ) -> [String] {
    [option, "/usr/bin/env", "\(directVariable)=1"]
      + environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
      + [binary] + arguments
  }

  /// Whether this `zmx` command starts its program without a shell.
  static func isDirect(_ command: [String]) -> Bool {
    command.count > 3 && command[0] == "run" && command[3] == option
  }

  /// Nothing is typed, so a terminal's line length does not count. Linux takes at most 128 KB in
  /// one word, and the whole command is one word of the script that runs it.
  static let mostBytes = 60_000

  static let option = "--exec"
  /// As `zmx help` prints it.
  static let optionInHelp = "-d --exec <path>"
}

/// Looks for the option in the program file: asking the program would hold up a launch.
final class ZmxAbility: @unchecked Sendable {
  static let shared = ZmxAbility()

  private struct Stamp: Equatable {
    var path: String
    var size: Int
    var changed: Date
  }
  private let lock = NSLock()
  private var known: (stamp: Stamp, canExec: Bool)?

  func canExec(_ path: String) -> Bool {
    let file = URL(fileURLWithPath: path).resolvingSymlinksInPath()
    guard
      let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
      let size = values.fileSize, let changed = values.contentModificationDate
    else { return false }
    let stamp = Stamp(path: file.path, size: size, changed: changed)
    return lock.withLock {
      if let known, known.stamp == stamp { return known.canExec }
      guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return false }
      let canExec = data.range(of: Data(NodDirectStart.optionInHelp.utf8)) != nil
      known = (stamp, canExec)
      return canExec
    }
  }
}

/// What the person's login shell sets, read once at the start and renewed beside later launches.
/// It holds keys and tokens, so it stays in memory; Nod keeps a copy without them on the disk.
public final class NodLoginVariables: @unchecked Sendable {
  public static let shared = NodLoginVariables { await NodLoginVariables.askNod() }

  static let variable = "NOD_VARIABLES"
  /// Nod waits for the shell with its first message unless this is minutes ago.
  static let timeVariable = "NOD_VARIABLES_AT"
  /// Linux takes at most 128 KB in one variable.
  static let mostBytes = 100_000
  static let renewAfter: TimeInterval = 600

  private let ask: @Sendable () async -> Data?
  private let lock = NSLock()
  private var packed: String?
  private var readAt = Date.distantPast
  private var isReading = false

  init(ask: @escaping @Sendable () async -> Data?) { self.ask = ask }

  /// Never waits. A shell that fails or says nothing leaves what was known.
  public func renew(now: Date = Date()) {
    let mayRead = lock.withLock {
      guard !isReading, now.timeIntervalSince(readAt) >= Self.renewAfter else { return false }
      isReading = true
      return true
    }
    guard mayRead else { return }
    Task.detached(priority: .utility) { await self.read() }
  }

  /// At the daemon's start. An older `zmx` starts Nod from a login shell, which needs none of this.
  public static func warmForSessions() {
    if NodRuntimeLocator.binaryURL() != nil, NodDirectStart.isPossible() { shared.renew() }
  }

  func read() async {
    let found = await ask().flatMap(Self.packed)
    lock.withLock {
      isReading = false
      guard let found else { return }
      packed = found
      readAt = Date()
    }
  }

  /// What a start hands to Nod, which asks the shell once more: empty until the shell answered.
  public var environment: [String: String] {
    lock.withLock {
      packed.map {
        [Self.variable: $0, Self.timeVariable: String(Int(readAt.timeIntervalSince1970))]
      } ?? [:]
    }
  }

  static func packed(_ output: Data) -> String? {
    guard let line = output.split(separator: UInt8(ascii: "\n")).last,
      let variables = try? JSONDecoder().decode([String: String].self, from: Data(line)),
      variables["PATH"]?.isEmpty == false
    else { return nil }
    let packed = Data(line).base64EncodedString()
    return packed.utf8.count <= mostBytes ? packed : nil
  }

  private static func askNod() async -> Data? {
    #if os(Windows)
      return nil
    #else
      guard !NodRuntimeLocator.isTestHost, let binary = NodRuntimeLocator.binaryURL() else {
        return nil
      }
      return await output(of: binary, ["--login-variables"], limit: .seconds(200))
    #endif
  }

  #if !os(Windows)
    static func output(of binary: URL, _ arguments: [String], limit: Duration) async -> Data? {
      let process = Process()
      process.executableURL = binary
      process.arguments = arguments
      let pipe = Pipe()
      process.standardInput = FileHandle.nullDevice
      process.standardOutput = pipe
      process.standardError = FileHandle.nullDevice
      let collected = CollectedOutput()
      let reader = DescriptorReader(copying: pipe.fileHandleForReading)
      let (ends, end) = AsyncStream<Int32>.makeStream()
      process.terminationHandler = {
        end.yield($0.terminationStatus)
        end.finish()
      }
      do { try process.runWithOpenSignals() } catch {
        process.terminationHandler = nil
        reader.stop()
        return nil
      }
      try? pipe.fileHandleForWriting.close()
      reader.start { collected.append($0) }
      let status = await withDeadline(limit) { await ends.first { _ in true } } ?? nil
      guard let status else {
        process.terminate()
        reader.stop()
        return nil
      }
      reader.finish()
      return status == 0 ? collected.data : nil
    }

    private final class CollectedOutput: @unchecked Sendable {
      private let lock = NSLock()
      private var held = Data()
      func append(_ data: Data) { lock.withLock { held.append(data) } }
      var data: Data { lock.withLock { held } }
    }
  #endif
}
