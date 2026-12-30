import Foundation

#if canImport(Darwin)
  import Darwin
#endif

/// The name the installed Nod gives itself, asked once for each file.
public actor NodInstalledProgram {
  public static let shared = NodInstalledProgram()

  private var known: (file: String, name: String)?

  /// `nil` also from a Nod that is older than the question.
  public func name(of binary: URL? = NodRuntimeLocator.daemonBinaryURL()) async -> String? {
    guard let binary,
      let facts = try? FileManager.default.attributesOfItem(atPath: binary.path)
    else { return nil }
    let file = [FileAttributeKey.systemFileNumber, .size, .modificationDate]
      .map { "\(facts[$0] ?? "")" }.joined(separator: " ")
    if let known, known.file == file { return known.name }
    let request = ProcessRequest(executable: binary, arguments: ["--program"])
    guard let result = try? await DefaultProcessRunner().run(request, timeout: .seconds(20)),
      result.exitCode == 0, let words = String(bytes: result.standardOutput, encoding: .utf8)
    else { return nil }
    let name = words.trimmingCharacters(in: .whitespacesAndNewlines)
    guard name.count == 16, name.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else {
      return nil
    }
    known = (file, name)
    return name
  }
}

/// Puts a chat that was open during an update on the installed Nod, once nothing is lost by it.
/// graphcoded proves who asks for the person's plan by the file a program was started from, and
/// an update replaces that file: an earlier Nod is refused from then on.
public actor NodRenewal {
  public static let shared = NodRenewal()

  public enum Reason: String, Sendable {
    case update
    /// A turn begins now, so neither an old failure nor words in the box are a reason to wait.
    case message
  }

  struct Chat: Sendable {
    var fold: NodSessionFold
    var isWriting = false
  }

  /// Set by tests, which have no installed Nod.
  struct Hands: Sendable {
    var installed: @Sendable () async -> String? = { await NodInstalledProgram.shared.name() }
    var chat: @Sendable (UUID) -> Chat = { nodeID in
      Chat(
        fold: NodSessionLog.fold(forNodeID: nodeID),
        isWriting: NodRenewal.isWriting(in: NodRuntimeLocator.stateDirectory(forNodeID: nodeID)))
    }
    var process: @Sendable (UUID) -> Int32? = {
      NodRenewal.process(behind: NodRuntimeLocator.controlSocket(forNodeID: $0).path)
    }
    var runsCommand: @Sendable (Int32, NodSessionFold) -> Bool = {
      NodRenewal.runsCommand(below: $0, $1)
    }
    var isShortOfMemory: @Sendable () -> Bool = { NodRenewal.isShortOfMemory }
    var sayNotBack: @Sendable (UUID) -> Void = {
      NodRenewal.sayNotBack(in: NodRuntimeLocator.eventsFile(forNodeID: $0))
    }
    var pause: Duration = .seconds(1)
  }

  private let hands: Hands
  /// What was tried, by the program that was to come. A chat that did not come back is left
  /// alone until the next update.
  private var tried: [UUID: String] = [:]
  private var underWay: [UUID: Task<Bool, Never>] = [:]

  init(hands: Hands = Hands()) { self.hands = hands }

  public func isRenewing(_ nodeID: UUID) -> Bool { underWay[nodeID] != nil }

  /// Whether the chat was put on the installed Nod, and answers. `restart` says whether the
  /// earlier one is gone.
  public func renew(
    _ node: LoopNode, projectPath: String?, because reason: Reason,
    restart: @escaping @Sendable () async -> Bool
  ) async -> Bool {
    if let already = underWay[node.id] { return await already.value }
    guard node.backend == .nod, !node.isResolved, !NodSessionLog.isRemote(projectPath) else {
      return false
    }
    let task = Task { await self.attempt(node.id, reason, restart) }
    underWay[node.id] = task
    defer { underWay[node.id] = nil }
    return await task.value
  }

  private func attempt(
    _ nodeID: UUID, _ reason: Reason, _ restart: @Sendable () async -> Bool
  ) async -> Bool {
    guard let installed = await hands.installed(), tried[nodeID] != installed,
      isDue(nodeID, installed, reason), !hands.isShortOfMemory(),
      let earlier = hands.process(nodeID), !hands.runsCommand(earlier, hands.chat(nodeID).fold),
      // A turn may have begun since.
      isDue(nodeID, installed, reason)
    else { return false }
    tried[nodeID] = installed
    let isGone = await restart()
    var isBack = false
    // A message holds up the commands of its project.
    let patience = reason == .message ? 20 : 45
    for _ in 0..<(isGone ? patience : 0) where !isBack {
      try? await Task.sleep(for: hands.pause)
      isBack = hands.process(nodeID).map { $0 != earlier } ?? false
    }
    if isGone, !isBack, reason == .update { hands.sayNotBack(nodeID) }
    DaemonLog.shared.record(
      "nod-renewal",
      [
        ("node", nodeID.uuidString), ("because", reason.rawValue),
        ("outcome", isBack ? "renewed" : isGone ? "not-back" : "would-not-end"),
      ])
    return isBack
  }

  private func isDue(_ nodeID: UUID, _ installed: String, _ reason: Reason) -> Bool {
    let chat = hands.chat(nodeID)
    guard let session = chat.fold.session, session.program != installed, chat.fold.isAtRest else {
      return false
    }
    return reason == .message || (chat.fold.presence == .idle && !chat.isWriting)
  }
}

extension NodRenewal {
  /// The chat's runtime, when a restart before a message costs nothing.
  public static func processToRenew(in stateDirectory: URL) async -> Int32? {
    let path = stateDirectory.appendingPathComponent(NodProtocol.controlSocketName).path
    let log = stateDirectory.appendingPathComponent(NodProtocol.eventsFileName)
    let fold = NodSessionLog.fold(ofLogAt: log)
    guard !isShortOfMemory, !fold.isSigningIn, let process = process(behind: path),
      !runsCommand(below: process, fold)
    else { return nil }
    return process
  }

  /// Nothing else writes to the log of a chat whose runtime is gone.
  static func sayNotBack(in log: URL) {
    guard let last = NodSessionLog.fold(ofLogAt: log).lastSeq,
      var line = try? NodProtocol.makeEncoder().encode(
        NodEventRecord(
          seq: last + 1, at: Date(),
          event: .failure(
            .init(
              kind: .engineUnavailable,
              message: "Nod has not started again after the update. Send a message to start it.")))),
      let file = try? FileHandle(forWritingTo: log)
    else { return }
    line.append(UInt8(ascii: "\n"))
    defer { try? file.close() }
    guard (try? file.seekToEnd()) != nil else { return }
    try? file.write(contentsOf: line)
  }

  public static func process(behind socketPath: String) -> Int32? {
    #if os(macOS)
      let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
      guard descriptor >= 0 else { return nil }
      defer { close(descriptor) }
      var address = sockaddr_un()
      address.sun_family = sa_family_t(AF_UNIX)
      let bytes = Array(socketPath.utf8)
      guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
      withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
      let isConnected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
        }
      }
      var process: Int32 = 0
      var size = socklen_t(MemoryLayout<Int32>.size)
      guard isConnected,
        getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERPID, &process, &size) == 0, process > 0
      else { return nil }
      return process
    #else
      return nil
    #endif
  }

  struct Running: Equatable, Sendable {
    var process: Int32
    var parent: Int32
    var begunAt: Date
  }

  /// The chat's log does not say that a command goes on after its turn. The engine is a child of
  /// the runtime and has its commands below it, and the chat's tool servers too. Those begin
  /// before the first tool of a turn.
  static func runsCommand(
    below process: Int32, _ fold: NodSessionFold, among all: [Running]? = running()
  ) -> Bool {
    guard let all else { return true }
    let children = Dictionary(grouping: all, by: \.parent)
    var left = (children[process] ?? []).flatMap { children[$0.process] ?? [] }
    var seen: Set<Int32> = []
    while let next = left.popLast() {
      guard seen.insert(next.process).inserted else { continue }
      if fold.mayBeCommand(begunAt: next.begunAt) { return true }
      left += children[next.process] ?? []
    }
    return false
  }

  static func running() -> [Running]? {
    #if os(macOS)
      var name = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
      var size = 0
      guard sysctl(&name, 3, nil, &size, nil, 0) == 0 else { return nil }
      // Some may start until the second call.
      size += 100 * MemoryLayout<kinfo_proc>.stride
      var list = [kinfo_proc](
        repeating: kinfo_proc(), count: size / MemoryLayout<kinfo_proc>.stride)
      size = list.count * MemoryLayout<kinfo_proc>.stride
      guard sysctl(&name, 3, &list, &size, nil, 0) == 0 else { return nil }
      return list.prefix(size / MemoryLayout<kinfo_proc>.stride).map {
        let begun = $0.kp_proc.p_un.__p_starttime
        return Running(
          process: $0.kp_proc.p_pid, parent: $0.kp_eproc.e_ppid,
          begunAt: Date(
            timeIntervalSince1970: Double(begun.tv_sec) + Double(begun.tv_usec) / 1_000_000))
      }
    #else
      return nil
    #endif
  }

  // MARK: Somebody writes

  private static func writingFile(in stateDirectory: URL) -> URL {
    stateDirectory.appendingPathComponent("writing")
  }

  /// The box of a chat is the app's own, so the app says when something is in it.
  public static func setWriting(_ isWriting: Bool, in stateDirectory: URL) {
    let file = writingFile(in: stateDirectory)
    if isWriting {
      try? Data("\(ProcessInfo.processInfo.processIdentifier)".utf8).write(to: file)
    } else {
      try? FileManager.default.removeItem(at: file)
    }
  }

  /// What an app that is gone left behind does not count.
  static func isWriting(in stateDirectory: URL) -> Bool {
    #if os(macOS)
      guard let words = try? String(contentsOf: writingFile(in: stateDirectory), encoding: .utf8),
        let app = Int32(words)
      else { return false }
      return kill(app, 0) == 0
    #else
      return false
    #endif
  }

  static var isShortOfMemory: Bool {
    #if os(macOS)
      var level: Int32 = 0
      var size = MemoryLayout<Int32>.size
      let isKnown = sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0
      return isKnown && level > 1
    #else
      return false
    #endif
  }
}
