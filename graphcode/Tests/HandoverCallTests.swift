import Foundation
import Testing

@testable import GraphcodeKit

@Suite(.timeLimit(.minutes(1)))
struct HandoverCallTests {
  private final class Daemon: HandoverCallRunner.Daemon, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String] = []
    private let freezes: HandoverFreezes
    var refusal: String?

    init(_ support: URL) { freezes = HandoverFreezes(supportDirectory: support) }

    var calls: [String] { lock.withLock { log } }

    private func note(_ name: String, _ project: String, _ limit: TimeInterval) throws {
      let state = freezes.isFrozen(project) ? "held" : "free"
      lock.withLock { log.append("\(name) \(state) \(Int(limit.rounded(.up)))") }
      if let refusal { throw HandoverFailure.refused(refusal) }
    }

    func freeze(_ project: String, limit: TimeInterval) throws {
      try note("freeze", project, limit)
    }
    func thaw(_ project: String, limit: TimeInterval) throws { try note("thaw", project, limit) }
    func start(_ project: String, limit: TimeInterval) throws { try note("start", project, limit) }
    func letGo(_ project: String, limit: TimeInterval) throws { try note("letGo", project, limit) }
    func delivered(_ project: String, limit: TimeInterval) throws {
      try note("delivered", project, limit)
    }
  }

  private struct Host {
    let support = URL(fileURLWithPath: "/tmp/gc-call-\(UUID().uuidString.prefix(8))")
    let project = ProjectRegistry.canonicalize("/srv/app")
    let id = UUID()
    let daemon: Daemon

    init() throws {
      try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
      daemon = Daemon(support)
    }

    func call(_ name: HandoverCall.Name, _ step: Int, id: UUID? = nil) -> HandoverCall {
      HandoverCall(
        name: name, id: id ?? self.id, position: .init(round: 0, step: step), project: project,
        limit: 240)
    }

    func run(
      _ call: HandoverCall, body: Data = Data(), started: Date = Date()
    ) throws -> (answer: HandoverAnswer, body: Data) {
      try send(call.encoded(body: body), started: started)
    }

    func send(_ input: Data, started: Date = Date()) throws -> (answer: HandoverAnswer, body: Data)
    {
      let runner = HandoverCallRunner(
        supportDirectory: support, daemon: daemon, expire: { Issue.record("a call hung") })
      let output = Data("Welcome to box\n".utf8) + runner.answer(input, started: started)
      return try #require(HandoverAnswer.read(output))
    }

    func save(_ title: String) {
      ProjectPersistence(baseDirectory: support).saveGraph(
        LoopGraph(
          project: ProjectRef(path: project, name: "app"),
          nodes: [LoopNode(title: title, loopType: .turnBased, checkDescription: "?")]))
    }

    var title: String? {
      ProjectPersistence(baseDirectory: support).loadGraph(path: project)?.nodes.first?.title
    }

    var isFrozen: Bool { HandoverFreezes(supportDirectory: support).isFrozen(project) }

    func remove() { try? FileManager.default.removeItem(at: support) }
  }

  private func withHost(_ body: (Host) throws -> Void) throws {
    let host = try Host()
    defer { host.remove() }
    try body(host)
  }

  @Test
  func aProjectTravelsWholeAndCanBePutBack() throws {
    try withHost { mac in
      try withHost { host in
        mac.save("From the Mac")
        host.save("Was here")
        let bundle = try HandoverFiles(
          supportDirectory: mac.support, project: mac.project, id: mac.id
        ).bundle()
        #expect(try host.run(host.call(.manifest, 0)).answer == HandoverAnswer())
        let staged = try host.run(host.call(.stage, 1), body: try bundle.encoded())
        #expect(staged.answer == HandoverAnswer())
        #expect(host.title == "Was here")
        #expect(try host.run(host.call(.manifest, 2)).answer.manifest == bundle.manifest)
        for _ in 0..<2 { _ = try host.run(host.call(.install, 3)) }
        #expect(host.title == "From the Mac")
        #expect(try host.run(host.call(.putBack, 4)).answer.refusal == nil)
        #expect(host.title == "Was here")
        #expect(try host.run(host.call(.discard, 5)).answer.refusal == nil)
        #expect(try host.run(host.call(.manifest, 6)).answer.manifest == nil)
      }
    }
  }

  @Test
  func theFreezeIsOnTheDiskBeforeTheDaemonHearsOfItAndGoneBeforeItWorksAgain() throws {
    try withHost { host in
      host.save("Here")
      #expect(try host.run(host.call(.freeze, 1)).answer.refusal == nil)
      let copy = try host.run(host.call(.bundle, 2))
      #expect(try HandoverBundle(encoded: copy.body).manifest == copy.answer.manifest)
      #expect(host.isFrozen)
      #expect(try host.run(host.call(.thaw, 3)).answer.refusal == nil)
      #expect(try host.run(host.call(.freeze, 4)).answer.refusal == nil)
      #expect(try host.run(host.call(.letGo, 5)).answer.refusal == nil)
      #expect(!host.isFrozen)
      #expect(
        host.daemon.calls == [
          "freeze held 210", "thaw free 210", "freeze held 210", "letGo held 210",
        ])
    }
  }

  @Test
  func aHostThatThawedByItselfGivesNoCopy() throws {
    try withHost { host in
      host.save("Here")
      _ = try host.run(host.call(.freeze, 1))
      let freezes = HandoverFreezes(supportDirectory: host.support)
      try freezes.thawItself(host.project, sign: try #require(freezes.sign(of: host.project)))
      let copy = try host.run(host.call(.bundle, 2))
      #expect(copy.answer.refusal == .thawed)
      #expect(copy.body.isEmpty)
      #expect(!host.isFrozen)
    }
  }

  @Test
  func aLateCallChangesNothing() throws {
    try withHost { host in
      _ = try host.run(host.call(.thaw, 5))
      #expect(try host.run(host.call(.freeze, 4)).answer.refusal == .over)
      let old = Date(timeIntervalSinceNow: -HandoverMarks.callsLast - 1)
      #expect(try host.run(host.call(.freeze, 6), started: old).answer.refusal == .over)
      _ = try host.run(host.call(.close, 7))
      #expect(try host.run(host.call(.freeze, 8)).answer.refusal == .over)
      #expect(try host.run(host.call(.close, 9)).answer.refusal == nil)
      #expect(!host.isFrozen)
      #expect(host.daemon.calls == ["thaw free 210"])
    }
  }

  @Test
  func whatTheDaemonSaysReachesTheMac() throws {
    try withHost { host in
      host.daemon.refusal = "a goal check still running"
      let answer = try host.run(host.call(.freeze, 1)).answer
      #expect(answer == HandoverAnswer(refusal: .failed, reason: "a goal check still running"))
      let other = try host.run(host.call(.freeze, 1, id: UUID())).answer
      #expect(other.reason == "Another Mac is taking the project back.")
    }
  }

  @Test
  func anotherVersionIsToldWhichSideToUpdate() throws {
    try withHost { host in
      var call = host.call(.freeze, 1)
      call.format = 2
      let newer = try host.run(call).answer
      #expect(newer.refusal == .version)
      #expect(newer.reason?.contains("Update GraphCode on This Host") == true)
      let future = Data(#"{"format":2,"name":"somethingNew"}"#.utf8) + Data("\n".utf8)
      #expect(try host.send(future).answer.refusal == .version)
      #expect(host.daemon.calls.isEmpty)
      #expect(!host.isFrozen)
    }
  }

  @Test
  func whatDidNotArriveWholeIsRefused() throws {
    try withHost { host in
      host.save("Here")
      let bundle = try HandoverFiles(
        supportDirectory: host.support, project: host.project, id: host.id
      ).bundle().encoded()
      for body in [bundle.dropLast(), bundle + Data([0]), Data()] {
        #expect(try host.run(host.call(.stage, 1), body: Data(body)).answer.refusal == .failed)
      }
      for input in ["", "{}", "{}\n", "hello\n"] {
        #expect(try host.send(Data(input.utf8)).answer.refusal == .failed)
      }
      for (project, limit) in [("srv/app", 240.0), ("/srv/app", 10), ("/srv/app", 1e9)] {
        var call = host.call(.freeze, 2)
        (call.project, call.limit) = (project, limit)
        #expect(try host.run(call).answer.refusal == .failed)
      }
      #expect(host.daemon.calls.isEmpty)
      #expect(try host.run(host.call(.manifest, 3)).answer.manifest == nil)
    }
  }

  /// One that hangs in the first must not keep the second waiting without an end.
  @Test
  func aSecondCallWaitsForTheFirstOrSaysThatItCouldNot() async throws {
    let host = try Host()
    defer { host.remove() }
    _ = try host.run(host.call(.thaw, 1))
    let marks = HandoverMarks(supportDirectory: host.support)
    let isHolding = DispatchSemaphore(value: 0)
    let holding = Task.detached {
      try marks.perform(
        UUID(), at: .init(round: 0, step: 0), started: Date(), limit: 60, expire: {}
      ) {
        isHolding.signal()
        Thread.sleep(forTimeInterval: 3.5)
      }
    }
    await Task.detached { isHolding.wait() }.value
    var call = host.call(.freeze, 2)
    call.limit = 31
    let answer = try host.run(call).answer
    #expect(answer.refusal == .busy)
    #expect(answer.reason?.contains("Another handover") == true)
    #expect(!host.isFrozen)
    #expect(try host.run(host.call(.freeze, 2)).answer.refusal == nil)
    try await holding.value
    let last = try #require(host.daemon.calls.last?.split(separator: " ").last.map(String.init))
    #expect(try #require(Int(last)) < 210)
  }

  @Test
  func whatTheHostSaysIsMadeSafeToShow() throws {
    let long = "a\u{1B}[31mred\r\n\u{0}" + String(repeating: "x", count: 5_000)
    let read = HandoverAnswer.read(try HandoverAnswer(refusal: .failed, reason: long).encoded())
    let reason = try #require(read?.answer.reason)
    #expect(reason.hasPrefix("a [31mred"))
    #expect(reason.count <= HandoverAnswer.longestReason)
    #expect(!reason.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains))
    let header = Data(repeating: UInt8(ascii: " "), count: HandoverCall.mostHeaderBytes)
    #expect(HandoverAnswer.read(HandoverAnswer.mark + header + Data("{\"bytes\":0}\n".utf8)) == nil)
  }

  @Test
  func anAnswerThatWasCutShortIsNoAnswer() throws {
    let whole = try HandoverAnswer(manifest: "m").encoded(body: Data("body".utf8))
    #expect(HandoverAnswer.read(whole)?.body == Data("body".utf8))
    for count in 0..<whole.count { #expect(HandoverAnswer.read(whole.prefix(count)) == nil) }
    #expect(HandoverAnswer.read(whole + Data([0])) == nil)
  }

  @Test
  func anInspectionNamesWhatIsThereAndChangesNothing() throws {
    let host = try Host()
    defer { try? FileManager.default.removeItem(at: host.support) }
    func inspect() throws -> HostInspection {
      let (answer, body) = try host.run(host.call(.inspect, 0, id: UUID()))
      #expect(answer.refusal == nil)
      return try JSONDecoder().decode(HostInspection.self, from: body)
    }
    #expect(try inspect() == HostInspection())
    #expect(try FileManager.default.contentsOfDirectory(atPath: host.support.path).isEmpty)

    let persistence = ProjectPersistence(baseDirectory: host.support)
    persistence.saveOpenProjects([host.project, "/srv/b", "graphcode://global", "/srv/a"])
    persistence.saveGraph(LoopGraph(project: ProjectRef(path: host.project, name: "app")))
    #expect(try inspect() == HostInspection(otherProjects: ["/srv/a", "/srv/b"]))

    host.save("Somebody's")
    #expect(try inspect().foreignGraph == "a graph with 1 loop")
    #expect(host.daemon.calls.isEmpty)
  }
}
