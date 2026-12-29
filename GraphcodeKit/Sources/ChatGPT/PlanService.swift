#if os(macOS)
  import Foundation

  /// The plan's place in graphcoded. While its switch is off there is no socket, no relay and
  /// no look into the Keychain.
  public final class PlanService: @unchecked Sendable {
    /// The models Nod was tested with through the plan.
    static let models: Set<String> = [
      "gpt-6.3-astra", "gpt-6.2-astra", "gpt-6.2-sol", "gpt-6.1-terra", "gpt-6.1-sol",
      "gpt-6-astra", "gpt-6-sol", "gpt-6-luna", "gpt-5.6-luna",
    ]

    private let flag: URL
    private let makeDesk: () throws -> any PlanDoor
    private let queue = DispatchQueue(label: "app.graphcode.plan-service")
    private var timer: (any DispatchSourceTimer)?
    private var desk: (any PlanDoor)?

    public convenience init(isChat: @escaping @Sendable (UUID) async -> Bool) {
      let directory = SupportDirectory.url
      self.init(flag: NodRuntimeLocator.planFlag) {
        guard let openAI = PlanRelay.live else { throw URLError(.badURL) }
        let account = ChatGPTSession()
        let relay = PlanRelay(
          token: { try await account.accessToken(rejected: $0) }, models: Self.models,
          service: openAI)
        let accounts = try AccountDesk(path: AccountDesk.path, session: account)
        do {
          return PlanDoors(
            all: [
              accounts,
              try PlanDesk(
                path: directory.appendingPathComponent("nod-plan.sock").path, relay: relay,
                rules: .init(
                  isChat: isChat, account: { try await account.account() },
                  tokenLimit: { GraphcodeSettingsStore.load().nod.tokenCap })),
            ])
        } catch {
          accounts.close()
          throw error
        }
      }
    }

    init(flag: URL, makeDesk: @escaping () throws -> any PlanDoor) {
      self.flag = flag
      self.makeDesk = makeDesk
    }

    /// The app turns the switch while graphcoded runs, so it is looked at again and again.
    public func start(every interval: DispatchTimeInterval = .seconds(3)) {
      queue.async { [self] in
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: interval)
        timer.setEventHandler { [weak self] in self?.look() }
        timer.resume()
        self.timer = timer
      }
    }

    public func stop() {
      queue.sync {
        timer?.cancel()
        timer = nil
        desk?.close()
        desk = nil
      }
    }

    private struct PlanDoors: PlanDoor {
      var all: [any PlanDoor]
      func close() { for door in all { door.close() } }
    }

    private func look() {
      let isOn = FileManager.default.fileExists(atPath: flag.path)
      if isOn, desk == nil {
        desk = try? makeDesk()
        DaemonLog.shared.record("plan", [("desk", desk == nil ? "failed" : "open")])
      } else if !isOn, let open = desk {
        open.close()
        desk = nil
        DaemonLog.shared.record("plan", [("desk", "closed")])
      }
    }
  }
#endif
