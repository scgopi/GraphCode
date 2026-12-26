import Foundation
import Testing

@testable import GraphcodeKit

/// The wire between the app and the daemon for handing a project over, with a fake engine.
@Suite
struct HandoverDeskTests {
  private static let project = "ssh://dev@box.example/srv/app"
  private static let v1 = [ClientCapability.nodesChanged.rawValue]
  private static let v2 = v1 + [ClientCapability.handoverV1.rawValue]

  private actor Engine: HandoverService {
    struct Failure: LocalizedError {
      let errorDescription: String?
    }

    let report: HandoverDesk.Report
    private(set) var calls: [HandoverRequest] = []
    private let interrupted: [HandoverProgress]
    private let failure: Failure?
    private let delay: Duration
    private let whileAsked: HandoverProgress?

    init(
      _ report: @escaping HandoverDesk.Report, interrupted: [HandoverProgress] = [],
      failure: String? = nil, delay: Duration = .zero, whileAsked: HandoverProgress? = nil
    ) {
      self.report = report
      self.interrupted = interrupted
      self.failure = failure.map { Failure(errorDescription: $0) }
      self.delay = delay
      self.whileAsked = whileAsked
    }

    func underWay() async -> [HandoverProgress] {
      if let whileAsked { await report(whileAsked) }
      return interrupted
    }

    func offer(_ path: String) async throws -> HandoverOffer {
      try await take(.preview(projectPath: path))
      return HandoverOffer(projectPath: path, otherProjects: ["/srv/other"])
    }

    func handOver(_ path: String, confirmedProjects: [String]) async throws {
      try await take(.handOver(projectPath: path, confirmedProjects: confirmedProjects))
    }

    func takeBack(_ path: String) async throws { try await take(.takeBack(projectPath: path)) }
    func cancel(_ path: String) async throws { try await take(.cancel(projectPath: path)) }
    func removeFromHost(_ path: String) async throws {
      try await take(.removeFromHost(projectPath: path))
    }
    func updateHost(_ path: String) async throws {
      try await take(.updateHost(projectPath: path))
    }

    private func take(_ request: HandoverRequest) async throws {
      calls.append(request)
      if delay > .zero { try await Task.sleep(for: delay) }
      if let failure { throw failure }
    }
  }

  private final class Made: @unchecked Sendable {
    private let lock = NSLock()
    private var made: Engine?
    var engine: Engine? {
      get { lock.withLock { made } }
      set { lock.withLock { made = newValue } }
    }
  }

  private static func progress(
    _ phase: HandoverProgress.Phase, outcome: HandoverProgress.Outcome? = nil
  ) -> HandoverProgress {
    HandoverProgress(
      projectPath: project, direction: .toHost, phase: phase, explanation: "words",
      mayCancel: true, outcome: outcome)
  }

  private func withRegistry(
    engine: (@Sendable (@escaping HandoverDesk.Report) -> Engine)? = { Engine($0) },
    _ body: (ProjectRegistry, Made) async throws -> Void
  ) async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("gc-desk-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let registry = ProjectRegistry(
      persistenceDirectory: directory, ensureSession: { _, _ in }, terminateSession: { _, _ in },
      evaluatePredicate: { _ in false })
    let made = Made()
    if let engine {
      await registry.connectHandover { report in
        let service = engine(report)
        made.engine = service
        return service
      }
    }
    try await body(registry, made)
  }

  private func window(_ registry: ProjectRegistry, _ capabilities: [String]) async -> Window {
    let window = Window()
    await registry.addConnection(id: window.id, connection: window)
    await registry.handle(.announce(capabilities: capabilities), connectionID: window.id)
    return window
  }

  private func handovers(_ window: Window) async -> [HandoverEvent] {
    await window.events.compactMap { if case .handover(let event) = $0 { event } else { nil } }
  }

  private func sees(_ window: Window, _ expected: [HandoverEvent]) async -> Bool {
    let seen = await settles { await handovers(window) == expected }
    if !seen { Issue.record("saw \(await handovers(window))") }
    return seen
  }

  private func settles(_ condition: () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(10)
    while ContinuousClock.now < deadline {
      if await condition() { return true }
      try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
  }

  // MARK: - The bytes

  @Test
  func theMessagesKeepTheirSpelling() throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    func text(_ value: some Encodable) throws -> String {
      String(decoding: try encoder.encode(value), as: UTF8.self)
    }
    #expect(
      try text(
        DaemonCommand.handover(.handOver(projectPath: Self.project, confirmedProjects: ["/a"])))
        == #"{"handover":{"_0":{"handOver":{"confirmedProjects":["/a"],"projectPath":"ssh://dev@box.example/srv/app"}}}}"#
    )
    #expect(
      try text(DaemonEvent.handover(.changed(Self.progress(.pause, outcome: .undone(reason: "r")))))
        == #"{"handover":{"_0":{"changed":{"_0":{"direction":"toHost","explanation":"words","#
        + #""isUndoing":false,"mayCancel":true,"outcome":{"undone":{"reason":"r"}},"#
        + #""phase":"pause","projectPath":"ssh://dev@box.example/srv/app"}}}}}"#
    )
  }

  // MARK: - Who is told

  @Test
  func anAppIsToldWhatGoesOnAsSoonAsItAnnounces() async throws {
    try await RemoteDaemons.$rampOverride.withValue(true) {
      let known = Self.progress(.copy)
      try await withRegistry(engine: { Engine($0, interrupted: [known]) }) { registry, made in
        let app = await window(registry, Self.v2)
        #expect(await sees(app, [.underWay([known])]))
        let engine = try #require(made.engine)
        await engine.report(Self.progress(.start))
        await engine.report(Self.progress(.start, outcome: .finished))
        #expect(
          await sees(
            app,
            [
              .underWay([known]), .changed(Self.progress(.start)),
              .changed(Self.progress(.start, outcome: .finished)),
            ]))
        let later = await window(registry, Self.v2)
        #expect(await sees(later, [.underWay([])]))
      }
    }
  }

  @Test
  func anOlderAppIsSentNothingNew() async throws {
    try await RemoteDaemons.$rampOverride.withValue(true) {
      try await withRegistry { registry, made in
        let old = await window(registry, Self.v1)
        let new = await window(registry, Self.v2)
        await made.engine?.report(Self.progress(.check))
        #expect(await sees(new, [.underWay([]), .changed(Self.progress(.check))]))
        #expect(await old.events.isEmpty)
      }
    }
  }

  @Test
  func withoutAnEngineTheAppHearsNothingAndOffersNothing() async throws {
    try await RemoteDaemons.$rampOverride.withValue(true) {
      try await withRegistry(engine: nil) { registry, _ in
        let app = await window(registry, Self.v2)
        await registry.handle(
          .handover(.preview(projectPath: Self.project)), connectionID: app.id)
        #expect(
          await sees(
            app,
            [
              .refused(
                projectPath: Self.project,
                reason: "This version of GraphCode cannot hand a project over.")
            ]))
      }
    }
  }

}

extension HandoverDeskTests {
  // MARK: - Requests

  /// Each about a project of its own: one that has no answer yet takes only a cancel.
  @Test
  func whatAPersonAsksForReachesTheEngine() async throws {
    try await RemoteDaemons.$rampOverride.withValue(true) {
      try await withRegistry { registry, made in
        let app = await window(registry, Self.v2)
        let paths = (0..<4).map { "\(Self.project)\($0)" }
        let requests: [HandoverRequest] = [
          .preview(projectPath: paths[0]),
          .handOver(projectPath: paths[1], confirmedProjects: ["/srv/other"]),
          .takeBack(projectPath: paths[2]), .cancel(projectPath: paths[3]),
        ]
        for request in requests {
          let result = await registry.apply(.handover(request), connectionID: app.id)
          #expect(result?.error == nil)
        }
        let engine = try #require(made.engine)
        #expect(await settles { await engine.calls.count == requests.count })
        let calls = await engine.calls
        #expect(calls.sorted { $0.projectPath < $1.projectPath } == requests)
        let offer = HandoverOffer(projectPath: paths[0], otherProjects: ["/srv/other"])
        #expect(await sees(app, [.underWay([]), .offer(offer)]))
      }
    }
  }

  @Test
  func withTheFeatureOffOnlyTheWayBackIsOpen() async throws {
    try await RemoteDaemons.$servingOverride.withValue(true) {
      try await RemoteDaemons.$rampOverride.withValue(false) {
        try await withRegistry { registry, made in
          let app = await window(registry, Self.v2)
          let reason =
            "Remote daemons are turned off on this Mac. You can still take a project back."
          let refused = HandoverEvent.refused(projectPath: Self.project, reason: reason)
          for request in [
            HandoverRequest.preview(projectPath: Self.project),
            .handOver(projectPath: Self.project, confirmedProjects: []),
            .takeBack(projectPath: Self.project), .cancel(projectPath: Self.project),
          ] {
            await registry.handle(.handover(request), connectionID: app.id)
          }
          #expect(await sees(app, [.underWay([]), refused, refused]))
          let engine = try #require(made.engine)
          #expect(
            await settles {
              Set(await engine.calls.map { "\($0)" })
                == Set(
                  [
                    HandoverRequest.takeBack(projectPath: Self.project),
                    .cancel(projectPath: Self.project),
                  ].map { "\($0)" })
            })
        }
      }
    }
  }

  @Test
  func whereNothingIsHandedOverTheCommandDoesNotExist() async throws {
    try await RemoteDaemons.$servingOverride.withValue(false) {
      try await withRegistry { registry, made in
        let app = await window(registry, Self.v2)
        let result = await registry.apply(
          .handover(.takeBack(projectPath: Self.project)), connectionID: app.id)
        #expect(result?.error == DaemonWireProtocol.unrecognizedCommandMessage)
        #expect(await made.engine?.calls == [])
        #expect(await handovers(app).isEmpty)
      }
    }
  }

  @Test
  func aConnectionThatAnnouncedNothingIsRefusedInWordsItCanRead() async throws {
    try await RemoteDaemons.$rampOverride.withValue(true) {
      try await withRegistry { registry, made in
        let old = await window(registry, Self.v1)
        let result = await registry.apply(
          .handover(.takeBack(projectPath: Self.project)), connectionID: old.id)
        #expect(result?.error == DaemonWireProtocol.unrecognizedCommandMessage)
        #expect(await made.engine?.calls == [])
        #expect(await handovers(old).isEmpty)
      }
    }
  }

  @Test(arguments: [
    ("/Users/me/app", "Only a project on another machine can be handed over."),
    ("codespace://box/workspaces/app", "GraphCode cannot set up its own daemon in a codespace."),
  ])
  func aProjectThatCannotMoveIsRefused(path: String, reason: String) async throws {
    try await RemoteDaemons.$rampOverride.withValue(true) {
      try await withRegistry { registry, made in
        let app = await window(registry, Self.v2)
        await registry.handle(
          .handover(.handOver(projectPath: path + "/", confirmedProjects: [])),
          connectionID: app.id)
        #expect(await sees(app, [.underWay([]), .refused(projectPath: path, reason: reason)]))
        #expect(await made.engine?.calls == [])
      }
    }
  }

  @Test
  func onlyTheOneWhoAskedHearsWhyNothingWasStarted() async throws {
    try await RemoteDaemons.$rampOverride.withValue(true) {
      try await withRegistry(engine: { Engine($0, failure: "The disk is full.") }) { registry, _ in
        let app = await window(registry, Self.v2)
        let other = await window(registry, Self.v2)
        await registry.handle(
          .handover(.takeBack(projectPath: Self.project)), connectionID: app.id)
        #expect(
          await sees(
            app,
            [.underWay([]), .refused(projectPath: Self.project, reason: "The disk is full.")]))
        #expect(await sees(other, [.underWay([])]))
      }
    }
  }

  @Test(arguments: [nil, "The host still owns a project."])
  func removingTheDaemonIsAnsweredAlsoWithTheFeatureOff(refusal: String?) async throws {
    try await RemoteDaemons.$servingOverride.withValue(true) {
      try await RemoteDaemons.$rampOverride.withValue(false) {
        try await withRegistry(engine: { Engine($0, failure: refusal) }) { registry, made in
          let app = await window(registry, Self.v2)
          let other = await window(registry, Self.v2)
          await registry.handle(
            .handover(.removeFromHost(projectPath: Self.project + "/")), connectionID: app.id)
          #expect(
            await sees(app, [.underWay([]), .removal(projectPath: Self.project, refusal: refusal)]))
          #expect(await made.engine?.calls == [.removeFromHost(projectPath: Self.project)])
          #expect(await sees(other, [.underWay([])]))
        }
      }
    }
  }

  @Test(arguments: [nil, "The host has no space left."])
  func anUpdateOfTheHostIsAnsweredAndNeedsTheFeature(refusal: String?) async throws {
    try await RemoteDaemons.$servingOverride.withValue(true) {
      try await withRegistry(engine: { Engine($0, failure: refusal) }) { registry, made in
        let app = await window(registry, Self.v2)
        let update = DaemonCommand.handover(.updateHost(projectPath: Self.project + "/"))
        await RemoteDaemons.$rampOverride.withValue(false) {
          await registry.handle(update, connectionID: app.id)
        }
        let off = "Remote daemons are turned off on this Mac. You can still take a project back."
        #expect(
          await sees(app, [.underWay([]), .hostUpdate(projectPath: Self.project, refusal: off)]))
        #expect(await made.engine?.calls == [])
        await RemoteDaemons.$rampOverride.withValue(true) {
          await registry.handle(update, connectionID: app.id)
        }
        #expect(
          await sees(
            app,
            [
              .underWay([]), .hostUpdate(projectPath: Self.project, refusal: off),
              .hostUpdate(projectPath: Self.project, refusal: refusal),
            ]))
        #expect(await made.engine?.calls == [.updateHost(projectPath: Self.project)])
      }
    }
  }

  @Test
  func withoutAnEngineARemovalHasItsOwnRefusalToo() async throws {
    try await RemoteDaemons.$rampOverride.withValue(true) {
      try await withRegistry(engine: nil) { registry, _ in
        let app = await window(registry, Self.v2)
        await registry.handle(
          .handover(.removeFromHost(projectPath: Self.project)), connectionID: app.id)
        #expect(
          await sees(
            app,
            [
              .removal(
                projectPath: Self.project,
                refusal: "This version of GraphCode cannot hand a project over.")
            ]))
      }
    }
  }

  @Test
  func anOfferWithoutWarningsCanBeRead() throws {
    let plain = Data(#"{"projectPath":"ssh://box/a","otherProjects":[]}"#.utf8)
    let offer = try JSONDecoder().decode(HandoverOffer.self, from: plain)
    #expect(offer == HandoverOffer(projectPath: "ssh://box/a"))
    let warned = HandoverOffer(projectPath: "ssh://box/a", warnings: [HandoverOffer.olderMacs])
    let copy = try JSONDecoder().decode(HandoverOffer.self, from: JSONEncoder().encode(warned))
    #expect(copy == warned)
  }

  // MARK: - A host that does not answer

  @Test
  func aSlowHostHoldsUpNothingAndEndsInWords() async throws {
    try await RemoteDaemons.$rampOverride.withValue(true) {
      let sent = Sent()
      let desk = HandoverDesk(limit: .milliseconds(300)) { event, _ in
        await sent.add(event)
        return true
      }
      let made = Made()
      await desk.connect { report in
        let engine = Engine(report, delay: .seconds(30))
        made.engine = engine
        return engine
      }
      let window = UUID()
      await desk.announced(Set(Self.v2), by: window)
      let started = ContinuousClock.now
      #expect(await desk.take(.preview(projectPath: Self.project), from: window) == nil)
      #expect(await desk.take(.takeBack(projectPath: Self.project), from: window) == nil)
      #expect(await desk.take(.cancel(projectPath: Self.project), from: window) == nil)
      #expect(ContinuousClock.now - started < .milliseconds(250))
      #expect(await settles { await sent.events.count == 4 })
      let events = await sent.events
      let busy = "The last request for this project has no answer yet."
      let late = "There was no answer in time. If it still begins, it is shown here."
      #expect(
        events == [
          .underWay([]), .refused(projectPath: Self.project, reason: busy),
          .refused(projectPath: Self.project, reason: late),
          .refused(projectPath: Self.project, reason: late),
        ])
      let calls = try #require(made.engine)
      #expect(await calls.calls.count == 2)
    }
  }

  @Test
  func whatEndsWhileTheEngineIsAskedIsNotListedAgain() async throws {
    try await RemoteDaemons.$rampOverride.withValue(true) {
      let sent = Sent()
      let desk = HandoverDesk { event, _ in
        await sent.add(event)
        return true
      }
      await desk.connect { report in
        Engine(
          report, interrupted: [Self.progress(.start)],
          whileAsked: Self.progress(.start, outcome: .finished))
      }
      await desk.announced(Set(Self.v2), by: UUID())
      #expect(await settles { await sent.events == [.underWay([])] })
    }
  }

  private actor Sent {
    private(set) var events: [HandoverEvent] = []
    func add(_ event: HandoverEvent) { events.append(event) }
  }
}
