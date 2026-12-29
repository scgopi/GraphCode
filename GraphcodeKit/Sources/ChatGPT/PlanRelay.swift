#if os(macOS)
  import Foundation
  import Network

  /// Stands between the Codex of a chat and OpenAI, and puts the person's sign-in on what may
  /// pass. It listens on 127.0.0.1, only while a chat has a key.
  actor PlanRelay: PlanRelaying {
    struct Limits: Sendable {
      var requestsPerChat = 8
      var connections = 128
      var toRead: Duration = .seconds(60)
      var toBegin: Duration = .seconds(60)
      var silence: TimeInterval = 300
    }

    struct Failure: Sendable {
      var status: Int
      var body: Data
    }

    enum Admission: Sendable {
      case go
      case no(Failure)
    }

    private struct Chat {
      var limit: Int
      var used = 0
      /// What requests under way are taken to cost until OpenAI says it.
      var reserved: [UUID: Int] = [:]
      var requests: [UUID: @Sendable () -> Void] = [:]
      /// OpenAI's last word in this run. It is not asked again.
      var refusal: Failure?
      var notify: @Sendable (PlanNotice) -> Void
    }

    typealias Token = @Sendable (_ rejected: ChatGPTSecret?) async throws -> ChatGPTSecret

    nonisolated let token: Token
    nonisolated let models: Set<String>
    nonisolated let service: URL
    nonisolated let limits: Limits
    nonisolated let session: URLSession
    private var chats: [String: Chat] = [:]
    private var listening: Task<PlanListener, any Error>?
    private var connections: [UUID: NWConnection] = [:]

    static let paths: Set<String> = ["POST /v1/responses", "GET /v1/models"]
    static let live = URL(string: "https://api.openai.com")

    init(token: @escaping Token, models: Set<String>, service: URL, limits: Limits = Limits()) {
      self.token = token
      self.models = models
      self.service = service
      self.limits = limits
      let configuration = URLSessionConfiguration.ephemeral
      configuration.httpShouldSetCookies = false
      configuration.httpCookieStorage = nil
      configuration.urlCredentialStorage = nil
      configuration.urlCache = nil
      configuration.httpMaximumConnectionsPerHost = 64
      configuration.timeoutIntervalForRequest = limits.silence
      session = URLSession(configuration: configuration)
    }

    var isListening: Bool { listening != nil }
    var connectionCount: Int { connections.count }

    // MARK: Chats

    func open(
      limit: Int, notify: @escaping @Sendable (PlanNotice) -> Void
    ) async throws -> PlanPass {
      let key = Data((0..<32).map { _ in UInt8.random(in: .min ... .max) }).base64URL
      chats[key] = Chat(limit: limit, notify: notify)
      let accept: @Sendable (NWConnection) -> Void = { [weak self] in
        self?.accept($0) ?? $0.cancel()
      }
      let listening = listening ?? Task { try await PlanListener.start(accept) }
      self.listening = listening
      do {
        let port = try await listening.value.port
        return PlanPass(address: "http://127.0.0.1:\(port)/v1", key: key)
      } catch {
        chats[key] = nil
        if self.listening == listening { self.listening = nil }
        throw error
      }
    }

    func beginRun(_ key: String, limit: Int) {
      chats[key]?.limit = limit
      chats[key]?.used = 0
      chats[key]?.refusal = nil
    }

    func close(_ key: String) {
      let chat = chats.removeValue(forKey: key)
      for cancel in chat?.requests.values.map({ $0 }) ?? [] { cancel() }
      guard chats.isEmpty, let listening else { return }
      self.listening = nil
      Task { try? await listening.value.cancel() }
    }

    // MARK: Requests

    func hasChat(_ key: String) -> Bool { chats[key] != nil }

    /// Whether this request may go to OpenAI. `cancel` ends it when the chat ends.
    func admit(_ id: UUID, key: String, bytes: Int, cancel: @escaping @Sendable () -> Void)
      -> Admission
    {
      guard let chat = chats[key] else { return .no(.words(401, "This chat is over.")) }
      if let refusal = chat.refusal { return .no(refusal) }
      guard chat.requests.count < limits.requestsPerChat else {
        return .no(.words(429, "Too many requests at once."))
      }
      let cost = bytes / 4
      if chat.limit > 0, chat.used + chat.reserved.values.reduce(0, +) >= chat.limit {
        chat.notify(PlanNotice(problem: .tokenLimit))
        return .no(.words(429, "This run reached your limit of tokens."))
      }
      chats[key]?.requests[id] = cancel
      chats[key]?.reserved[id] = cost
      return .go
    }

    /// `tokens` is what OpenAI counted. A request that broke off counts as it was estimated.
    func finished(_ id: UUID, key: String, tokens: Int?) {
      let reserved = chats[key]?.reserved.removeValue(forKey: id) ?? 0
      chats[key]?.requests[id] = nil
      chats[key]?.used += tokens ?? reserved
    }

    func tell(_ notice: PlanNotice, key: String, refusal: Failure?) {
      chats[key]?.notify(notice)
      let isFinal: Set<PlanNotice.Problem> = [.usedUp, .notEligible, .noPlan, .signedOut]
      if isFinal.contains(notice.problem) { chats[key]?.refusal = refusal }
    }

    // MARK: Connections

    private nonisolated func accept(_ connection: NWConnection) {
      let id = UUID()
      Task {
        guard await add(connection, id) else { return connection.cancel() }
        await PlanExchange(id: id, connection: connection, relay: self).run()
        await remove(id)
      }
    }

    private func add(_ connection: NWConnection, _ id: UUID) -> Bool {
      guard connections.count < limits.connections else { return false }
      connections[id] = connection
      return true
    }

    private func remove(_ id: UUID) {
      connections.removeValue(forKey: id)?.cancel()
    }
  }

  extension PlanRelay.Failure {
    static func words(_ status: Int, _ message: String) -> Self {
      let body = try? JSONSerialization.data(withJSONObject: [
        "error": ["code": "graphcode", "message": message]
      ])
      return Self(status: status, body: body ?? Data())
    }
  }

  /// The local address.
  struct PlanListener: Sendable {
    let port: UInt16
    private let listener: NWListener

    static func start(_ accept: @escaping @Sendable (NWConnection) -> Void) async throws -> Self {
      let tcp = NWProtocolTCP.Options()
      tcp.noDelay = true
      let parameters = NWParameters(tls: nil, tcp: tcp)
      parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
      let listener = try NWListener(using: parameters)
      listener.newConnectionHandler = accept
      let (states, stated) = AsyncStream<NWListener.State>.makeStream()
      listener.stateUpdateHandler = { stated.yield($0) }
      listener.start(queue: DispatchQueue(label: "app.graphcode.plan-relay"))
      for await state in states {
        switch state {
        case .ready:
          if let port = listener.port { return Self(port: port.rawValue, listener: listener) }
        case .failed, .cancelled:
          listener.cancel()
          throw ChatGPTError.refused("no local address")
        default: continue
        }
      }
      listener.cancel()
      throw CancellationError()
    }

    func cancel() { listener.cancel() }
  }
#endif
