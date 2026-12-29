#if os(macOS)
  import CryptoKit
  import Foundation

  /// The person's ChatGPT sign-in, which lets Codex use their plan through Nod.
  ///
  /// Only GraphCode's own signed programs may hold what this hands out. `graphcode-nod` may
  /// not: anyone can make a program compiled with Bun run code of their own.
  public actor ChatGPTSession {
    typealias Send = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    private let vault: ChatGPTVault
    private let send: Send
    private let now: @Sendable () -> Date
    private let pause: @Sendable (Duration) async throws -> Void
    private struct Unsaved {
      var record: ChatGPTRecord
      /// What the Keychain still holds. With anything else there, someone signed out or in.
      var replaced: ChatGPTSecret
    }

    /// A refresh the Keychain did not take. The token before it is already dead.
    private var unsaved: Unsaved?

    /// How long before its end a token is replaced.
    private static let margin: TimeInterval = 300

    public init() {
      self.init(vault: .live, send: Self.request)
    }

    init(
      vault: ChatGPTVault, send: @escaping Send, now: @escaping @Sendable () -> Date = Date.init,
      pause: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
      self.vault = vault
      self.send = send
      self.now = now
      self.pause = pause
    }

    public func account() throws -> ChatGPTAccount? {
      guard let record = try current(), let session = record.session else { return nil }
      return ChatGPTAccount(
        email: record.registration?.email,
        canUsePlan: session.scopes.contains(ChatGPTService.planScope))
    }

    // MARK: Signing in

    /// `open` shows OpenAI's page in the person's browser. `asNew` signs in to another account
    /// than the last one.
    public func signIn(
      asNew: Bool = false, within patience: Duration = .seconds(600),
      open: @Sendable (URL) async throws -> Void
    ) async throws -> ChatGPTAccount {
      let before = try current()
      let known = asNew ? nil : before?.registration
      let hostID = before?.hostID ?? "urn:uuid:\(UUID().uuidString.lowercased())"
      let (state, nonce, verifier) = (Self.random(), Self.random(), Self.random())
      let callback = try await ChatGPTCallback.listen(state: state)
      defer { callback.close() }

      var page = URLComponents(url: ChatGPTService.authorize, resolvingAgainstBaseURL: false)!
      page.queryItems = [
        .init(name: "client_id", value: known?.clientID ?? ChatGPTService.newClient),
        known == nil ? .init(name: "agent_name_hint", value: ChatGPTService.appName) : nil,
        .init(name: "ext_agent_host_id", value: hostID),
        known != nil
          ? before?.session.map { .init(name: "id_token_hint", value: $0.idToken.value) } : nil,
        .init(name: "response_type", value: "code"),
        .init(name: "redirect_uri", value: callback.redirectURI),
        .init(name: "scope", value: ChatGPTService.scopes),
        .init(name: "resource", value: ChatGPTService.resource),
        .init(name: "state", value: state),
        .init(name: "nonce", value: nonce),
        .init(name: "code_challenge_method", value: "S256"),
        .init(
          name: "code_challenge",
          value: Data(SHA256.hash(data: Data(verifier.utf8))).base64URL),
      ].compactMap { $0 }
      try await open(page.url!)

      let answer = try await callback.answer(within: patience)
      if let error = answer["error"] {
        throw error == "access_denied" ? ChatGPTError.declined : .refused(Self.code(error))
      }
      guard let clientID = answer["client_id"] ?? known?.clientID,
        clientID != ChatGPTService.newClient, known == nil || clientID == known?.clientID
      else { throw ChatGPTError.refused("client") }

      let reply = try await token([
        "grant_type": "authorization_code", "client_id": clientID, "code": answer["code"] ?? "",
        "code_verifier": verifier, "redirect_uri": callback.redirectURI,
        "resource": ChatGPTService.resource,
      ])
      guard let refreshToken = reply.refreshToken, let idToken = reply.idToken else {
        throw ChatGPTError.refused("incomplete answer")
      }
      let (keys, _) = try await fetch(URLRequest(url: ChatGPTService.keys))
      let identity = try ChatGPTIDToken.verify(
        idToken, keys: keys, clientID: clientID, nonce: nonce, now: now())
      guard known == nil || identity.subject == known?.subject else {
        throw ChatGPTError.anotherAccount
      }
      let record = ChatGPTRecord(
        hostID: hostID,
        registration: .init(clientID: clientID, subject: identity.subject, email: identity.email),
        session: .init(
          accessToken: .init(reply.accessToken), refreshToken: .init(refreshToken),
          idToken: .init(idToken), expiresAt: now().addingTimeInterval(reply.expiresIn),
          scopes: reply.scopes ?? []))
      try await vault.locked { try await self.keep(record) }
      if let old = before?.session, let client = before?.registration?.clientID, client != clientID
      {
        _ = await revoke(old, clientID: client)
      }
      return try account() ?? ChatGPTAccount(email: identity.email, canUsePlan: false)
    }

    private func keep(_ record: ChatGPTRecord) throws {
      try vault.save(record, isNew: true)
      unsaved = nil
    }

    // MARK: Using it

    /// A token for OpenAI that lasts a few minutes at least. `rejected` is one OpenAI just
    /// refused, which is then replaced whatever its age.
    public func accessToken(rejected: ChatGPTSecret? = nil) async throws -> ChatGPTSecret {
      guard let session = try current()?.session else { throw ChatGPTError.signedOut }
      if isGood(session, rejected) {
        if unsaved != nil {
          try? await vault.locked(patience: .seconds(1)) { try await self.writeBack() }
        }
        return session.accessToken
      }
      // A chat that ends must not end its refresh: the old token is dead once OpenAI has it.
      let task = Task { try await vault.locked { try await self.refresh(rejected) } }
      do {
        return try await task.value.accessToken
      } catch let error as ChatGPTError
        where [.unreachable, .busy].contains(error) && session.accessToken != rejected
        && session.expiresAt > now()
      {
        return session.accessToken
      }
    }

    private func isGood(_ session: ChatGPTRecord.Session, _ rejected: ChatGPTSecret?) -> Bool {
      session.accessToken != rejected && session.expiresAt > now().addingTimeInterval(Self.margin)
    }

    private func refresh(_ rejected: ChatGPTSecret?) async throws -> ChatGPTRecord.Session {
      // Another process may have done it while this one waited for the lock.
      guard var record = try current(), let registration = record.registration,
        let session = record.session
      else { throw ChatGPTError.signedOut }
      if isGood(session, rejected) { return session }
      let reply: TokenReply
      do {
        reply = try await token([
          "grant_type": "refresh_token", "client_id": registration.clientID,
          "refresh_token": session.refreshToken.value, "resource": ChatGPTService.resource,
        ])
      } catch ChatGPTError.ended {
        try forget(record)
        throw ChatGPTError.ended
      }
      if let idToken = reply.idToken,
        (try? ChatGPTIDToken.identity(of: idToken))?.subject != registration.subject
      {
        try forget(record)
        throw ChatGPTError.ended
      }
      let next = ChatGPTRecord.Session(
        accessToken: .init(reply.accessToken),
        refreshToken: reply.refreshToken.map(ChatGPTSecret.init) ?? session.refreshToken,
        idToken: reply.idToken.map(ChatGPTSecret.init) ?? session.idToken,
        expiresAt: now().addingTimeInterval(reply.expiresIn),
        scopes: reply.scopes ?? session.scopes)
      record.session = next
      let stored = unsaved?.replaced ?? session.refreshToken
      do {
        try vault.save(record)
        unsaved = nil
      } catch {
        unsaved = Unsaved(record: record, replaced: stored)
      }
      return next
    }

    /// What is signed in now, by whichever process. Writes nothing.
    private func current() throws -> ChatGPTRecord? {
      let stored = try vault.record()
      guard let unsaved else { return stored }
      if stored?.session?.refreshToken == unsaved.replaced { return unsaved.record }
      self.unsaved = nil
      drop(unsaved.record, for: stored)
      return stored
    }

    /// Only under the lock: another process may sign out between the look and the write.
    private func writeBack() throws {
      guard try current() != nil, let unsaved else { return }
      try vault.save(unsaved.record)
      self.unsaved = nil
    }

    /// Whoever signed out could not end a refresh they did not know of. The one of a client that
    /// is signed in again is left alone, because that could end the new sign-in too.
    private func drop(_ old: ChatGPTRecord, for stored: ChatGPTRecord?) {
      guard let session = old.session, let client = old.registration?.clientID,
        stored?.session == nil || stored?.registration?.clientID != client
      else { return }
      Task { _ = await revoke(session, clientID: client) }
    }

    private func forget(_ record: ChatGPTRecord) throws {
      var record = record
      record.session = nil
      unsaved = nil
      try vault.save(record)
    }

    // MARK: Signing out

    /// Ends the sign-in at OpenAI and forgets it here, the second also when the first fails.
    public func signOut() async throws -> ChatGPTSignOut {
      try await vault.locked { try await self.end() }
    }

    private func end() async throws -> ChatGPTSignOut {
      guard let record = try current(), let session = record.session else { return .revoked }
      let isRevoked = await revoke(session, clientID: record.registration?.clientID ?? "")
      try forget(record)
      return isRevoked ? .revoked : .notConfirmed
    }

    private func revoke(_ session: ChatGPTRecord.Session, clientID: String) async -> Bool {
      for wait in [0, 1, 3] {
        if wait > 0 { try? await pause(.seconds(wait)) }
        do {
          let (data, _) = try await fetch(URLRequest(url: ChatGPTService.discovery))
          let place = try JSONDecoder().decode(Discovery.self, from: data).revocationEndpoint
          // The refresh token goes there, so it has to be OpenAI's own server.
          guard place.scheme == "https", place.host() == ChatGPTService.token.host(),
            place.port == nil, place.user() == nil
          else { return false }
          _ = try await fetch(
            form(
              place,
              [
                "token": session.refreshToken.value, "token_type_hint": "refresh_token",
                "client_id": clientID,
              ]))
          return true
        } catch ChatGPTError.unreachable {
          continue
        } catch {
          return false
        }
      }
      return false
    }

    // MARK: Talking to OpenAI

    private struct Discovery: Decodable {
      var revocationEndpoint: URL
      enum CodingKeys: String, CodingKey { case revocationEndpoint = "revocation_endpoint" }
    }

    private struct TokenReply: Decodable {
      var accessToken: String
      var refreshToken: String?
      var idToken: String?
      var tokenType: String
      var expiresIn: Double
      var scope: String?
      var scopes: Set<String>? { scope.map { Set($0.split(separator: " ").map(String.init)) } }

      enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case idToken = "id_token"
        case tokenType = "token_type"
        case expiresIn = "expires_in"
        case scope
      }
    }

    private static let endings: Set<String> = [
      "invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired",
      "refresh_token_invalidated", "refresh_token_reused",
    ]

    private func token(_ fields: [String: String]) async throws -> TokenReply {
      let (data, _) = try await fetch(form(ChatGPTService.token, fields))
      guard let reply = try? JSONDecoder().decode(TokenReply.self, from: data),
        reply.tokenType.lowercased() == "bearer", !reply.accessToken.isEmpty
      else { throw ChatGPTError.refused("unreadable answer") }
      return reply
    }

    private func form(_ url: URL, _ fields: [String: String]) -> URLRequest {
      var request = URLRequest(url: url)
      request.httpMethod = "POST"
      request.setValue(
        "application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
      let plain = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
      request.httpBody = Data(
        fields.map { "\($0)=\($1.addingPercentEncoding(withAllowedCharacters: plain) ?? "")" }
          .sorted().joined(separator: "&").utf8)
      return request
    }

    private func fetch(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
      let data: Data
      let response: HTTPURLResponse
      do {
        (data, response) = try await send(request)
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        throw ChatGPTError.unreachable
      }
      switch response.statusCode {
      case 200: return (data, response)
      case 429, 500...: throw ChatGPTError.unreachable
      default:
        let code = Self.errorCode(in: data)
        throw Self.endings.contains(code) ? ChatGPTError.ended : .refused(code)
      }
    }

    /// OpenAI's pages name the codes but not where they stand, so both usual places count.
    private static func errorCode(in data: Data) -> String {
      let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
      let inner = body?["error"] as? [String: Any]
      return code(body?["error"] as? String ?? inner?["code"] as? String ?? "")
    }

    /// A code is shown and logged, so nothing else that came along may be in it.
    private static func code(_ text: String) -> String {
      let isCode =
        !text.isEmpty && text.count <= 64
        && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
      return isCode ? text : "no reason given"
    }

    private static func random() -> String {
      Data((0..<32).map { _ in UInt8.random(in: .min ... .max) }).base64URL
    }

    static let request: Send = { request in
      let configuration = URLSessionConfiguration.ephemeral
      configuration.timeoutIntervalForRequest = 30
      configuration.timeoutIntervalForResource = 60
      let session = URLSession(configuration: configuration)
      defer { session.finishTasksAndInvalidate() }
      let (data, response) = try await session.data(for: request, delegate: StayHere())
      guard let response = response as? HTTPURLResponse else { throw ChatGPTError.unreachable }
      return (data, response)
    }

    /// A redirect would carry a token to an address Nod did not choose.
    final class StayHere: NSObject, URLSessionTaskDelegate {
      func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest
      ) async -> URLRequest? { nil }
    }
  }
#endif
