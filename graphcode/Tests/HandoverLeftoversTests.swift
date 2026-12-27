import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit

/// The two verbs of `HostSetupScript` for the outbox of a removed daemon. The script itself is
/// tested on Linux.
struct LeftOutbox {
  let file: URL

  init(_ support: URL) {
    file = support.appendingPathComponent(
      "relay/outbox-\(GraphcodeSHA256.hex(Data(HubRelay.peer.utf8))).log")
  }

  func answer(_ words: [String]) throws -> ProcessResult {
    let data = try? Data(contentsOf: file)
    let sha = data.map(GraphcodeSHA256.hex)
    guard words[0] == "outbox-taken" else {
      let bytes = data.map { "gcdata:\($0.base64EncodedString())\n" } ?? ""
      return result("hello from .zshrc\n\(bytes)gc:outbox=\(sha ?? "none")\ngc:done=yes\n")
    }
    let taken = URL(fileURLWithPath: file.path + ".taken-" + words[1])
    if data == nil {
      let isThere = FileManager.default.fileExists(atPath: taken.path)
      return isThere ? result("gc:done=yes\n") : result("gc:error=no-outbox\n", 1)
    }
    guard sha == words[1] else { return result("gc:error=changed\n", 1) }
    try FileManager.default.moveItem(at: file, to: taken)
    return result("gc:done=yes\n")
  }

  func result(_ text: String, _ code: Int32 = 0) -> ProcessResult {
    ProcessResult(exitCode: code, standardOutput: Data(text.utf8), standardError: Data())
  }

  var isTaken: Bool {
    let names = try? FileManager.default.contentsOfDirectory(
      atPath: file.deletingLastPathComponent().path)
    return names?.contains { $0.contains(".log.taken-") } == true
      && !FileManager.default.fileExists(atPath: file.path)
  }
}

@Suite(.timeLimit(.minutes(1)))
struct HandoverLeftoversTests: HostArrivalTesting {
  private typealias Host = HostHandoverTests.Host

  /// A host whose daemon is gone, or refuses to go.
  private final class Machine: ProcessRunner, @unchecked Sendable {
    let outbox: LeftOutbox
    let calls = LockIsolated<[String]>([])
    let trouble = LockIsolated<[String: String]>([:])
    /// Only the first line of the file comes over, with the checksum of all of it.
    let isCutShort = LockIsolated(false)

    init(_ folder: URL) { outbox = LeftOutbox(folder) }

    func run(_ request: ProcessRequest, timeout: Duration?) async throws -> ProcessResult {
      let command = request.arguments.last?.components(separatedBy: " graphcode-host-setup ").last
      let words = (command ?? "").split(separator: " ").map {
        $0.replacingOccurrences(of: "'", with: "")
      }
      calls.withValue { $0.append(words[0]) }
      if let trouble = trouble.value[words[0]] {
        return trouble.isEmpty
          ? ProcessResult(exitCode: 255, standardOutput: Data(), standardError: Data("gone".utf8))
          : outbox.result("gc:error=\(trouble)\n", 1)
      }
      if words[0] == "outbox", isCutShort.value {
        let data = try Data(contentsOf: outbox.file)
        let first = data.prefix { $0 != UInt8(ascii: "\n") } + Data("\n".utf8)
        return outbox.result(
          "gcdata:\(first.base64EncodedString())\ngc:outbox=\(GraphcodeSHA256.hex(data))\n"
            + "gc:done=yes\n")
      }
      return words[0] == "remove"
        ? outbox.result("gc:removed=yes\ngc:done=yes\n") : try outbox.answer(words)
    }
  }

  /// The Mac, with a project of its own, and the machine that is left.
  private struct Rig {
    let mac: Host
    let machine: Machine
    let location: RemoteProjectLocation
    var notes: URL { HandoverLeftovers.directory(in: mac.support) }
    var isWaiting: Bool { RemoteDaemons.hasLeftovers(directory: mac.support) }

    func leftovers(
      _ registry: ProjectRegistry, retry: Duration = .milliseconds(50),
      apply: (@Sendable (RelayedCommand) async -> RelayReply)? = nil
    ) -> HandoverLeftovers {
      HandoverLeftovers(
        supportDirectory: mac.support, runner: machine, retry: retry,
        apply: apply ?? { await registry.applyLeftover($0) },
        onRefused: { await registry.tellSender(of: $0.command, $1) },
        onGivenUp: { await registry.leftoversGivenUp(on: $0) })
    }

    func remove(_ leftovers: HandoverLeftovers) async throws {
      try await leftovers.removing(location) {
        _ = try await HostSetup(location: location, runner: machine).remove()
      }
    }
  }

  private func withRig(_ body: (Rig, ProjectRegistry) async throws -> Void) async throws {
    let mac = try Host()
    defer { mac.remove() }
    // A Mac, not a host.
    try FileManager.default.removeItem(at: RemoteDaemons.hostMark(in: mac.support))
    try await RemoteDaemons.$servingOverride.withValue(true) {
      let registry = await mac.registry()
      let window = await client(registry, .v2(version: 2))
      _ = await registry.apply(.openProject(path: mac.project), connectionID: window.id)
      let rig = Rig(
        mac: mac, machine: Machine(mac.root.appendingPathComponent("host")),
        location: try #require(RemoteProjectLocation.parse(projectPath: macName)))
      try await body(rig, registry)
    }
  }

  private func message(
    _ text: String, in project: String, from sender: UUID? = nil, id: UUID = UUID()
  ) -> RelayedCommand {
    RelayedCommand(
      id: id, origin: "the host", projectPath: project,
      command: .mailroomPost(text: text, topic: nil, from: sender))
  }

  private func leave(_ messages: [RelayedCommand], on machine: Machine) async throws {
    let outbox = try RelayOutbox(
      host: HubRelay.peer, directory: machine.outbox.file.deletingLastPathComponent())
    for message in messages { try await outbox.save(message) }
  }

  /// One each: applied before, for the project here, for one that is not here, broken, cut off.
  @Test
  func everyMessageLeftOnTheHostIsAppliedOnceOrRefused() async throws {
    try await withRig { rig, registry in
      let sender = rig.mac.node.id
      let known = message("known", in: rig.mac.project)
      #expect(await registry.applyLeftover(known) == .applied)
      try await leave(
        [
          known, message("one", in: rig.mac.project),
          message("lost", in: "/nowhere/\(UUID())", from: sender),
          message("two", in: rig.mac.project),
        ], on: rig.machine)
      let file = rig.machine.outbox.file
      try (Data(contentsOf: file) + Data("a broken line\n0123456789abcdef {\"sav".utf8))
        .write(to: file)
      let lines = LockIsolated<[String]>([])
      let tap = DaemonLog.shared.tap { line in lines.withValue { $0.append(line) } }
      defer { DaemonLog.shared.untap(tap) }

      try await rig.remove(rig.leftovers(registry))
      #expect(await settles { rig.machine.outbox.isTaken && !rig.isWaiting })
      #expect(posts(rig.mac) == ["known", "one", "two"])
      let told = lines.value.filter { $0.contains("event=host-leftovers") }
      #expect(told.contains { $0.contains("applied=3 refused=1 unreadable=2") })
      let memory = try? String(
        contentsOf: NodeMemory.logURL(
          forProjectPath: rig.mac.project, nodeID: sender, baseURL: rig.mac.support),
        encoding: .utf8)
      #expect(memory?.contains("was not delivered") == true)
    }
  }

  /// An outbox never holds such lines, and a host's file is not to be trusted.
  @Test
  func onlyWhatAnOutboxSavesIsTakenFromTheFile() async throws {
    try await withRig { rig, registry in
      let lines = LockIsolated<[String]>([])
      let tap = DaemonLog.shared.tap { line in lines.withValue { $0.append(line) } }
      defer { DaemonLog.shared.untap(tap) }
      let delete = RelayedCommand(
        origin: "the host", projectPath: rig.mac.project, command: .deleteNode(rig.mac.node.id))
      let long = message(
        String(repeating: "x", count: RelayOutbox.maxCommandBytes), in: rig.mac.project)
      let last = message("last", in: rig.mac.project)
      let file = rig.machine.outbox.file
      try FileManager.default.createDirectory(
        at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      var data = Data()
      for command in [delete, long, last] { data += try RelayOutbox.line(saving: command) }
      try data.write(to: file)
      let applied = LockIsolated<[UUID]>([])
      try await rig.remove(
        rig.leftovers(registry) { command in
          applied.withValue { $0.append(command.id) }
          return await registry.applyLeftover(command)
        })
      #expect(await settles { rig.machine.outbox.isTaken && !rig.isWaiting })
      let graph = rig.mac.persistence.loadGraph(path: rig.mac.project)
      #expect(graph?.nodes[id: rig.mac.node.id] != nil)
      #expect(graph?.mailroom.map(\.body) == ["last"])
      #expect(applied.value == [last.id])
      for id in [delete.id, long.id] {
        #expect(lines.value.contains { $0.contains("refused=") && $0.contains(id.uuidString) })
      }
    }
  }

  @Test
  func aFileThatCameOverIncompleteIsNotUsed() async throws {
    try await withRig { rig, registry in
      try await leave(
        [message("one", in: rig.mac.project), message("two", in: rig.mac.project)],
        on: rig.machine)
      rig.machine.isCutShort.withValue { $0 = true }
      try await rig.remove(rig.leftovers(registry))
      #expect(await settles { rig.machine.calls.value.filter { $0 == "outbox" }.count > 1 })
      #expect(posts(rig.mac).isEmpty && rig.isWaiting)
      rig.machine.isCutShort.withValue { $0 = false }
      #expect(await settles { rig.machine.outbox.isTaken && !rig.isWaiting })
      #expect(posts(rig.mac) == ["one", "two"])
    }
  }

  /// The file is read again because of another message in it.
  @Test
  func aRefusedMessageIsToldOnce() async throws {
    try await withRig { rig, registry in
      let lost = message("lost", in: "/nowhere/\(UUID())", from: rig.mac.node.id)
      let late = message("late", in: rig.mac.project)
      try await leave([lost, late], on: rig.machine)
      let lines = LockIsolated<[String]>([])
      let tap = DaemonLog.shared.tap { line in lines.withValue { $0.append(line) } }
      defer { DaemonLog.shared.untap(tap) }
      let tries = LockIsolated(0)
      try await rig.remove(
        rig.leftovers(registry) { command in
          if command.id == late.id,
            tries.withValue({
              $0 += 1
              return $0
            }) < 3
          {
            return .retryLater("not yet")
          }
          return await registry.applyLeftover(command)
        })
      #expect(await settles { rig.machine.outbox.isTaken && !rig.isWaiting })
      let told = lines.value.filter {
        $0.contains("event=message-given-up") && $0.contains(rig.mac.node.id.uuidString)
      }
      #expect(told.count == 1)
      #expect(posts(rig.mac) == ["late"])
    }
  }

  /// It must not keep the Mac serving for ever.
  @Test
  func aNoteThatCannotBeReadIsPutAside() async throws {
    try await withRig { rig, registry in
      try FileManager.default.createDirectory(at: rig.notes, withIntermediateDirectories: true)
      try Data("{".utf8).write(to: rig.notes.appendingPathComponent("abc.json"))
      #expect(rig.isWaiting)
      await rig.leftovers(registry).follow()
      #expect(await settles { !rig.isWaiting })
      let left = try FileManager.default.contentsOfDirectory(atPath: rig.notes.path)
      #expect(left == ["abc.json.damaged"])
    }
  }

  /// It never sends the messages of GraphCode's own.
  @Test
  func anotherDaemonOnTheHostDoesNotEndTheWait() async throws {
    try await withRig { rig, registry in
      try await leave([message("one", in: rig.mac.project)], on: rig.machine)
      rig.machine.trouble.withValue { $0["outbox"] = "foreign-daemon" }
      try await rig.remove(rig.leftovers(registry))
      #expect(await settles { rig.machine.calls.value.filter { $0 == "outbox" }.count > 1 })
      #expect(rig.isWaiting)
      rig.machine.trouble.withValue { $0["outbox"] = nil }
      #expect(await settles { rig.machine.outbox.isTaken && !rig.isWaiting })
      #expect(posts(rig.mac) == ["one"])
    }
  }

  /// No loop can be told then, so the app says it, and the log always does.
  @Test
  func aPersonHearsOfAMessageThatIsGivenUp() async throws {
    try await withRig { rig, registry in
      let app = await client(registry, .v1)
      _ = await registry.apply(.restoreOpenProjects, connectionID: app.id)
      let lines = LockIsolated<[String]>([])
      let tap = DaemonLog.shared.tap { line in lines.withValue { $0.append(line) } }
      defer { DaemonLog.shared.untap(tap) }
      #expect("\(HandoverFailure.unreachable("in words"))" == "in words")
      let senders = [nil, UUID(), rig.mac.node.id]
      for sender in senders {
        await registry.tellSender(
          of: .mailroomPost(text: "x", topic: nil, from: sender), "the loop is gone \(rig.mac.root)"
        )
      }
      #expect(await settles { await app.errors.count >= 2 })
      let errors = await app.errors
      #expect(errors.count == 2 && errors.allSatisfy { $0.contains("the loop is gone") })
      let logged = lines.value.filter {
        $0.contains("event=message-given-up") && $0.contains(rig.mac.root.path)
      }
      #expect(logged.count == senders.count)
    }
  }

  @Test
  func aMacKilledInTheMiddleGoesOnWithIt() async throws {
    try await withRig { rig, registry in
      try await leave(
        ["one", "two", "three"].map { message($0, in: rig.mac.project) }, on: rig.machine)
      // It gets as far as the second one, and the note is on the disk before the removal.
      let count = LockIsolated(0)
      let first = rig.leftovers(registry, retry: .seconds(3_600)) { command in
        let isNext = count.withValue { value -> Bool in
          value += 1
          return value < 3
        }
        return isNext ? await registry.applyLeftover(command) : .unreachable
      }
      try await first.removing(rig.location) { #expect(rig.isWaiting) }
      #expect(await settles { count.value == 3 })
      #expect(rig.isWaiting && !rig.machine.outbox.isTaken)
      // A killed daemon writes nothing more. This one lives on in the test, and a late save of
      // it would go over what the next one saves.
      try await registry.freeze(rig.mac.project, because: "it was killed", within: .seconds(20))

      let second = await rig.mac.registry()
      let window = await client(second, .v2(version: 2))
      _ = await second.apply(.openProject(path: rig.mac.project), connectionID: window.id)
      await rig.leftovers(second).follow()
      #expect(await settles { rig.machine.outbox.isTaken && !rig.isWaiting })
      #expect(posts(rig.mac) == ["one", "two", "three"])
    }
  }

  /// A host that is away holds nothing up, and what cannot be applied yet keeps its place.
  @Test
  func itIsTriedAgainUntilItWorks() async throws {
    try await withRig { rig, registry in
      try await leave(
        ["one", "two"].map { message($0, in: rig.mac.project) }, on: rig.machine)
      rig.machine.trouble.setValue(["outbox": ""])
      let count = LockIsolated(0)
      let leftovers = rig.leftovers(registry) { command in
        let isFirst = count.withValue { value -> Bool in
          value += 1
          return value == 1
        }
        return isFirst ? .retryLater("not now") : await registry.applyLeftover(command)
      }
      try await rig.remove(leftovers)
      #expect(await settles { rig.machine.calls.value.filter { $0 == "outbox" }.count > 2 })
      #expect(rig.isWaiting && posts(rig.mac).isEmpty)
      rig.machine.trouble.setValue(["outbox-taken": "changed"])
      #expect(await settles { posts(rig.mac) == ["one", "two"] })
      #expect(rig.isWaiting)
      rig.machine.trouble.setValue([:])
      #expect(await settles { rig.machine.outbox.isTaken && !rig.isWaiting })
      #expect(posts(rig.mac) == ["one", "two"])
    }
  }

  @Test
  func aDaemonThatStaysSendsThemItself() async throws {
    try await withRig { rig, registry in
      try await leave([message("one", in: rig.mac.project)], on: rig.machine)
      rig.machine.trouble.setValue(["remove": "still-owns", "outbox": "daemon-runs"])
      await #expect(throws: HostSetupError.self) { try await rig.remove(rig.leftovers(registry)) }
      #expect(!rig.isWaiting)
      // Nobody knows whether the removal happened, and then the host is asked.
      rig.machine.trouble.setValue(["remove": "", "outbox": "daemon-runs"])
      await #expect(throws: HostSetupError.self) { try await rig.remove(rig.leftovers(registry)) }
      #expect(await settles { !rig.isWaiting })
      #expect(!rig.machine.outbox.isTaken && posts(rig.mac).isEmpty)
    }
  }

  @Test
  func anotherRemovalMeanwhileKeepsItsNote() async throws {
    try await withRig { rig, registry in
      let leftovers = rig.leftovers(registry, retry: .milliseconds(100))
      rig.machine.trouble.setValue(["outbox": "daemon-runs"])
      try await leftovers.removing(rig.location) {
        await leftovers.follow()
        try await Task.sleep(for: .milliseconds(300))
        #expect(rig.isWaiting)
      }
    }
  }

  @Test
  func afterAMonthNobodyAsksAnyMore() async throws {
    try await withRig { rig, registry in
      rig.machine.trouble.setValue(["outbox": ""])
      let app = await client(registry, .v1)
      _ = await registry.apply(.restoreOpenProjects, connectionID: app.id)
      let leftovers = rig.leftovers(registry, retry: .milliseconds(20))
      let first = rig.leftovers(registry, retry: .seconds(3_600))
      try await rig.remove(first)
      await leftovers.follow { Date(timeIntervalSinceNow: 29 * 24 * 3_600) }
      #expect(await settles { rig.machine.calls.value.count > 4 })
      #expect(rig.isWaiting)
      #expect(await app.errors.isEmpty)
      await rig.leftovers(registry).follow { Date(timeIntervalSinceNow: 31 * 24 * 3_600) }
      #expect(await settles { !rig.isWaiting })
      #expect(await settles { await app.errors.count == 1 })
      #expect(await app.errors.first?.contains("dev@box") == true)
    }
  }

  /// With the flag off and nothing handed over the Mac takes no relayed command, unless some
  /// are still to be fetched.
  @Test
  func theMacServesUntilTheLastOneIsFetched() throws {
    let host = try Host()
    defer { host.remove() }
    try FileManager.default.removeItem(at: RemoteDaemons.hostMark(in: host.support))
    let folder = HandoverLeftovers.directory(in: host.support)
    #expect(!RemoteDaemons.isServing(directory: host.support))
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    #expect(!RemoteDaemons.isServing(directory: host.support))
    let note = folder.appendingPathComponent("a.json")
    try Data("{}".utf8).write(to: note)
    #expect(RemoteDaemons.isServing(directory: host.support))
    try FileManager.default.removeItem(at: note)
    #expect(!RemoteDaemons.isServing(directory: host.support))
  }
}
