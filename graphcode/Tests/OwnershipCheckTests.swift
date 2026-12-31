import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit

/// What a daemon does with a project that the ownership record gives to the other side.
@Suite(.timeLimit(.minutes(1)))
struct OwnershipCheckTests: HostLinkTesting {
  private let unattended = LoopNode(title: "Runs", loopType: .goalBased, state: .running)

  private struct Machine {
    let root: URL
    let support: URL
    let project: String
    let launches = Counter()

    init(isHost: Bool, kept: LoopNode) throws {
      root = URL(fileURLWithPath: "/tmp/gc-owner-\(UUID().uuidString.prefix(8))")
      support = root.appendingPathComponent("support")
      let folder = root.appendingPathComponent("app")
      for directory in [support, folder] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      }
      if isHost {
        try Data().write(to: RemoteDaemons.hostMark(in: support))
        project = ProjectRegistry.canonicalize(folder.path)
      } else {
        project = "ssh://box/srv/app"
      }
      let persistence = ProjectPersistence(baseDirectory: support)
      persistence.saveGraph(
        LoopGraph(project: ProjectRef(path: project, name: "app"), nodes: [kept]))
      persistence.recordOpened(ProjectRef(path: project, name: "app"))
      persistence.saveOpenProjects([project])
    }

    func record(_ owner: String, _ number: Int = 2) throws {
      let path = try #require(ProjectOwnership.realPath(project))
      try write(
        #"{"by":"0F0F0F0F-0000-4000-8000-000000000001","number":\#(number),"#
          + #""owner":"\#(owner)","path":"\#(path)"}"# + "\n")
    }

    func write(_ text: String) throws {
      let path = try #require(ProjectOwnership.realPath(project))
      let directory = ProjectOwnership.directory(in: support)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try Data(text.utf8).write(
        to: directory.appendingPathComponent(ProjectOwnership.fileName(forRealPath: path)))
    }

    func registry(asking ask: OwnershipCheck.Ask? = nil) async -> ProjectRegistry {
      let registry = ProjectRegistry(
        persistenceDirectory: support, ensureSession: { _, _ in launches.add() },
        restoreRebootedSessions: nil, terminateSession: { _, _ in launches.add() },
        restartSession: nil, evaluatePredicate: { _ in false }, checkPredicate: nil,
        deliverMessage: nil, awaitRenameWindow: nil, captureScript: nil, readUsage: nil,
        readGoalVerdict: nil, readActivity: nil, readSummary: nil, readSessionTitle: nil,
        readCurrentSessionTitle: nil, readPresence: nil, sessionAlive: nil, sessionLiveness: nil,
        composeBoard: nil, startQuickChat: { _, _ in .failure(.unavailable("test")) },
        terminateQuickChat: { _, _ in .success(()) }, quickChatExists: { _, _ in false },
        enumerateQuickChatSessions: { [] }, releaseRemoteHost: nil, admitRemoteHost: nil,
        askOwner: ask)
      await registry.setRecoveryHooks(recover: { _, _, _ in .settled }, observe: { _ in [:] })
      return registry
    }

    func nodes() -> [UUID]? {
      ProjectPersistence(baseDirectory: support).loadGraph(path: project)?.nodes.map(\.id)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
  }

  private func relay(_ machine: Machine) -> DaemonCommand {
    .relayedCommand(
      RelayedCommand(
        origin: "test", projectPath: machine.project,
        command: .messageNode(unattended.id, text: "hello", from: nil, followUp: true)))
  }

  private func connect(
    _ registry: ProjectRegistry, mode: DaemonProtocolMode = .v1
  ) async -> Window {
    let window = Window()
    await registry.addConnection(id: window.id, connection: window, mode: mode)
    return window
  }

  @Test(arguments: [true, false], ["mac", "damaged"])
  func aHostLeavesAProjectAloneThatIsNotItsOwn(ramp: Bool, record: String) async throws {
    let machine = try Machine(isHost: true, kept: unattended)
    defer { machine.remove() }
    if record == "mac" { try machine.record("mac") } else { try machine.write("{") }
    try await RemoteDaemons.$rampOverride.withValue(ramp) {
      try await RemoteDaemons.$servingOverride.withValue(true) {
        let registry = await machine.registry()
        await registry.recoverSessions()
        let client = await connect(registry, mode: .v2(version: 2))

        for command: DaemonCommand in [
          .openProject(path: machine.project), create(UUID(), in: machine.project),
          .deleteProjectGraph(path: machine.project),
        ] {
          let answer = await registry.apply(command, connectionID: client.id)
          #expect(answer?.error?.contains(machine.project) == true)
        }
        let answer = await registry.apply(relay(machine), connectionID: client.id)
        #expect(answer?.succeeded == false)
        #expect(answer?.errorCode == .requestFailed)

        registry.flushPersistence()
        #expect(machine.launches.value == 0)
        #expect(machine.nodes() == [unattended.id])
      }
    }
  }

  @Test
  func aHostGivesUpAnOpenProjectAndTakesItAgain() async throws {
    let machine = try Machine(isHost: true, kept: unattended)
    defer { machine.remove() }
    try await RemoteDaemons.$servingOverride.withValue(true) {
      try machine.record("host")
      let registry = await machine.registry()
      let client = await connect(registry, mode: .v2(version: 2))
      let opened = await registry.apply(
        .openProject(path: machine.project), connectionID: client.id)
      try #require(opened?.succeeded == true)
      try #require(await settles { machine.launches.value > 0 })
      let launched = machine.launches.value

      try machine.record("mac", 3)
      await registry.recoverSessions()
      let refused = await registry.apply(
        create(UUID(), in: machine.project), connectionID: client.id)
      #expect(refused?.succeeded == false)
      registry.flushPersistence()
      #expect(machine.nodes() == [unattended.id])
      #expect(machine.launches.value == launched)

      try machine.record("host", 4)
      await registry.recoverSessions()
      let made = UUID()
      #expect(
        await settles {
          await registry.apply(create(made, in: machine.project), connectionID: client.id)?
            .succeeded == true
        })
      registry.flushPersistence()
      #expect(machine.nodes() == [unattended.id, made])
    }
  }

  /// Answers the Mac's question with what the test put there last.
  private final class Host: @unchecked Sendable {
    private let lock = NSLock()
    private var answer: Bool?
    private var numbers: [Int?] = []
    init(_ answer: Bool?) { self.answer = answer }
    func say(_ answer: Bool?) { lock.withLock { self.answer = answer } }
    var asked: [Int?] { lock.withLock { numbers } }
    var ask: OwnershipCheck.Ask {
      { _, lastSeen in
        self.lock.withLock {
          self.numbers.append(lastSeen)
          return self.answer
        }
      }
    }
  }

  private enum Reason: CaseIterable { case serving, numberNoted, launchRefused }

  @Test(arguments: Reason.allCases)
  private func aMacStopsChangingACopyThatIsOutOfDate(reason: Reason) async throws {
    let machine = try Machine(isHost: false, kept: unattended)
    defer { machine.remove() }
    let seen = SeenOwnership(directory: machine.support)
    if reason == .numberNoted { try seen.record(3, forMacName: machine.project) }
    try await RemoteDaemons.$rampOverride.withValue(reason == .serving) {
      let host = Host(false)
      let registry = await machine.registry(asking: host.ask)
      let window = await connect(registry)
      await registry.handle(.restoreOpenProjects, connectionID: window.id)
      if reason == .launchRefused {
        #expect(host.asked.isEmpty)
        await registry.hostSaysOutdated(machine.project)
      }

      try #require(await settles { await window.errors.count == 1 })
      #expect(await window.errors.first?.contains("out of date") == true)
      let launched = machine.launches.value
      await registry.handle(create(UUID(), in: machine.project), connectionID: window.id)
      #expect(await window.errors.count == 2)
      let asked = host.asked.count
      for _ in 1...ProjectRegistry.ownerSweepTicks { await registry.sweepRemoteSessions() }
      #expect(await settles { host.asked.count > asked })
      registry.flushPersistence()
      #expect(machine.nodes() == [unattended.id])
      #expect(machine.launches.value == launched)

      // Taken back by this Mac, which notes the new number.
      host.say(true)
      try seen.record(5, forMacName: machine.project)
      await registry.followHosts()
      let made = UUID()
      #expect(
        await settles {
          await registry.apply(create(made, in: machine.project), connectionID: window.id)?
            .succeeded == true
        })
      #expect(await settles { await window.nodes(machine.project) == [unattended.id, made] })
      #expect(await settles { host.asked.last == 5 })
    }
  }

  @Test
  func aMacThatNeverHandedAnythingOverDialsNoHostForThis() async throws {
    let machine = try Machine(isHost: false, kept: unattended)
    defer { machine.remove() }
    try await RemoteDaemons.$rampOverride.withValue(false) {
      let host = Host(false)
      let registry = await machine.registry(asking: host.ask)
      let window = await connect(registry)
      await registry.handle(.restoreOpenProjects, connectionID: window.id)
      _ = await registry.apply(.openProject(path: machine.project), connectionID: window.id)
      for _ in 1...(3 * ProjectRegistry.ownerSweepTicks) { await registry.sweepRemoteSessions() }
      let made = UUID()
      let answer = await registry.apply(create(made, in: machine.project), connectionID: window.id)
      #expect(answer?.succeeded == true)
      try await Task.sleep(for: .milliseconds(300))
      #expect(host.asked.isEmpty)
      let check = OwnershipCheck(directory: machine.support, ask: host.ask)
      #expect(!check.isUnsettled(machine.project))
    }
  }

  @Test
  func thisMacsOwnHandoverIsNotJudged() async throws {
    let machine = try Machine(isHost: false, kept: unattended)
    defer { machine.remove() }
    let records = HandoverRecords(directory: machine.support)
    try await RemoteDaemons.$rampOverride.withValue(true) {
      let host = Host(true)
      let registry = await machine.registry(asking: host.ask)
      let window = await connect(registry)
      await registry.handle(.restoreOpenProjects, connectionID: window.id)
      try #require(await settles { host.asked.count == 1 })

      host.say(false)
      try records.save(HandoverRecord(direction: .toHost, macName: machine.project))
      for _ in 1...(2 * ProjectRegistry.ownerSweepTicks) { await registry.sweepRemoteSessions() }
      await registry.hostSaysOutdated(machine.project)
      try await Task.sleep(for: .milliseconds(300))
      #expect(host.asked.count == 1)
      #expect(await window.errors.isEmpty)
      let answer = await registry.apply(
        create(UUID(), in: machine.project), connectionID: window.id)
      #expect(answer?.succeeded == true)

      try records.remove(machine.project)
      await registry.followHosts()
      #expect(await settles { host.asked.count == 2 })
      #expect(await settles { await window.errors.count == 1 })
    }
  }

  @Test
  func anAnswerThatCrossesTheStartOfAHandoverIsNotUsed() async throws {
    let machine = try Machine(isHost: false, kept: unattended)
    defer { machine.remove() }
    let records = HandoverRecords(directory: machine.support)
    let project = machine.project
    await RemoteDaemons.$servingOverride.withValue(true) {
      let check = OwnershipCheck(directory: machine.support) { _, _ in
        try? records.save(HandoverRecord(direction: .toHost, macName: project))
        return false
      }
      await check.askHost(about: project)
      #expect(check.takePostponed().isEmpty)
      try? records.remove(project)
      #expect(check.refusal(project) == nil)
      #expect(check.takePostponed() == [project])
    }
  }

  @Test
  func aRefusedLaunchReachesTheDaemonUnderTheProjectsName() throws {
    let location = try #require(RemoteProjectLocation.parse(projectPath: "ssh://box/srv/app"))
    let heard = LockIsolated<[String]>([])
    let notices = OutdatedNotices()
    notices.onNotice { path in heard.withValue { $0.append(path) } }
    notices.read("welcome\r\n", from: location)
    #expect(heard.value.isEmpty)
    notices.read("welcome\r\n\r\ngraphcode-not-owner\r\n", from: location)
    #expect(heard.value == ["ssh://box/srv/app"])
  }

  @Test
  func aHostThatDoesNotAnswerStopsNothingButARelayedCommand() async throws {
    let machine = try Machine(isHost: false, kept: unattended)
    defer { machine.remove() }
    try await RemoteDaemons.$servingOverride.withValue(true) {
      let host = Host(nil)
      let registry = await machine.registry(asking: host.ask)
      let window = await connect(registry, mode: .v2(version: 2))
      await registry.handle(.restoreOpenProjects, connectionID: window.id)
      try #require(await settles { !host.asked.isEmpty })

      let made = UUID()
      let answer = await registry.apply(create(made, in: machine.project), connectionID: window.id)
      #expect(answer?.succeeded == true)
      let relayed = relay(machine)
      let waiting = await registry.apply(relayed, connectionID: window.id)
      #expect(waiting?.succeeded == false)
      #expect(waiting?.errorCode == .requestFailed)

      host.say(true)
      #expect(
        await settles {
          await registry.apply(relayed, connectionID: window.id)?.succeeded == true
        })
    }
  }

  @Test
  func aLateAnswerAboutAnOldNumberIsNotUsed() async throws {
    let machine = try Machine(isHost: false, kept: unattended)
    defer { machine.remove() }
    let seen = SeenOwnership(directory: machine.support)
    let project = machine.project
    let check = OwnershipCheck(directory: machine.support) { _, _ in
      try? seen.record(7, forMacName: project)
      return false
    }
    await RemoteDaemons.$servingOverride.withValue(true) {
      await check.askHost(about: project)
      #expect(check.refusal(project) == nil)
      #expect(check.isUnsettled(project))
      await check.askHost(about: project)
      #expect(check.refusal(project) != nil)
    }
  }

  @Test
  func aCodespaceIsNeverAsked() async throws {
    let machine = try Machine(isHost: false, kept: unattended)
    defer { machine.remove() }
    let host = Host(false)
    let check = OwnershipCheck(directory: machine.support, ask: host.ask)
    await RemoteDaemons.$servingOverride.withValue(true) {
      await check.askHost(about: "codespace://name/workspaces/app")
      #expect(host.asked.isEmpty)
      #expect(!check.isUnsettled("codespace://name/workspaces/app"))
    }
  }

  @Test
  func theHostsAnswerIsFoundInWhatItsShellPrints() throws {
    let shell = Process()
    let output = Pipe()
    shell.executableURL = URL(fileURLWithPath: "/bin/sh")
    shell.arguments = [
      "-c", "echo hello; " + ProjectOwnership.askScript(remotePath: "/srv/app", lastSeen: 0),
    ]
    shell.environment = ["HOME": "/tmp/gc-owner-none", "PATH": "/usr/bin:/bin"]
    shell.standardOutput = output
    try shell.run()
    let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    #expect(ProjectOwnership.answer(in: text) == true)
    #expect(ProjectOwnership.answer(in: "x\ngraphcode-owner:0\n") == false)
    #expect(ProjectOwnership.answer(in: "graphcode-owner:\n") == nil)
    #expect(ProjectOwnership.answer(in: "") == nil)
  }
}

extension OwnershipCheckTests {
  @Test(arguments: ["damaged", "mac"])
  func aHostKeepsAFailedSaveOnlyWhileItCannotTellWhoRunsTheProject(record: String) async throws {
    let machine = try Machine(isHost: true, kept: unattended)
    defer { machine.remove() }
    try await RemoteDaemons.$servingOverride.withValue(true) {
      try machine.record("host")
      let registry = await machine.registry()
      let client = await connect(registry, mode: .v2(version: 2))
      let opened = await registry.apply(
        .openProject(path: machine.project), connectionID: client.id)
      try #require(opened?.succeeded == true)
      registry.flushPersistence()
      let projects = machine.support.appendingPathComponent("projects").path
      func mayWrite(_ may: Bool) throws {
        try FileManager.default.setAttributes(
          [.posixPermissions: may ? 0o700 : 0o500], ofItemAtPath: projects)
      }
      try mayWrite(false)
      defer { try? mayWrite(true) }
      let made = UUID()
      _ = await registry.apply(create(made, in: machine.project), connectionID: client.id)
      registry.flushPersistence()
      #expect(machine.nodes() == [unattended.id], "the save did not fail")

      if record == "mac" { try machine.record("mac", 3) } else { try machine.write("{") }
      await registry.recoverSessions()
      try mayWrite(true)
      registry.flushPersistence()
      #expect(machine.nodes() == [unattended.id])

      try machine.record("host", 4)
      await registry.recoverSessions()
      registry.flushPersistence()
      #expect(machine.nodes() == (record == "mac" ? [unattended.id] : [unattended.id, made]))
    }
  }
}
