#if os(macOS)
  import Foundation
  import Network

  /// One request of a chat and OpenAI's answer to it. Neither is kept or logged.
  struct PlanExchange: Sendable {
    let id: UUID
    let connection: NWConnection
    let relay: PlanRelay

    /// Between this Mac and the relay only, or the relay's own to say.
    static let notPassedOn: Set<String> = [
      "accept-encoding", "authorization", "connection", "content-length", "cookie", "expect",
      "host", "keep-alive", "proxy-authorization", "proxy-connection", "te", "trailer",
      "transfer-encoding", "upgrade",
    ]
    static let notPassedBack: Set<String> = [
      "alt-svc", "connection", "content-encoding", "content-length", "keep-alive", "location",
      "set-cookie", "trailer", "transfer-encoding", "upgrade",
    ]
    private static let largestLine = 8 * 1024 * 1024
    private static let largestError = 64 * 1024

    func run() async {
      connection.start(queue: DispatchQueue(label: "app.graphcode.plan-exchange"))
      let timer = Task {
        try await Task.sleep(for: relay.limits.toRead)
        connection.cancel()
      }
      defer { timer.cancel() }
      do {
        let head = try await readHead()
        guard let key = key(of: head.head), await relay.hasChat(key) else {
          return await refuse(.words(401, "This key is not good for anything."))
        }
        guard PlanRelay.paths.contains("\(head.head.method) \(head.head.path)") else {
          return await refuse(.words(404, "The plan is not used for this."))
        }
        let body = try await readBody(head.head.length, begun: head.rest)
        timer.cancel()
        if head.head.method == "POST" {
          guard head.head["content-encoding"] == nil else {
            return await refuse(.words(415, "The request is packed."))
          }
          guard let model = PlanJSON.model(of: body), relay.models.contains(model) else {
            return await refuse(.words(400, "Nod does not offer this model."))
          }
        }
        await pass(head.head, body, key: key)
      } catch let refusal as PlanRequestHead.Refusal {
        await refuse(.words(refusal.status, "Nod cannot read this request."))
      } catch {
        connection.cancel()
      }
    }

    private func key(of head: PlanRequestHead) -> String? {
      guard let value = head["authorization"], value.hasPrefix("Bearer ") else { return nil }
      return String(value.dropFirst("Bearer ".count))
    }

    // MARK: Reading

    private func readHead() async throws -> (head: PlanRequestHead, rest: Data) {
      var data = Data()
      while true {
        if let found = try PlanRequestHead.parse(data) { return found }
        data += try await receive()
      }
    }

    private func readBody(_ length: Int, begun: Data) async throws -> Data {
      var body = begun
      while body.count < length { body += try await receive() }
      // Whatever follows would be a second request, and each connection has one.
      return Data(body.prefix(length))
    }

    private func receive() async throws -> Data {
      try await withCheckedThrowingContinuation { continuation in
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) {
          data, _, _, error in
          if let data, !data.isEmpty {
            continuation.resume(returning: data)
          } else {
            continuation.resume(throwing: error ?? NWError.posix(.ECONNRESET))
          }
        }
      }
    }

    // MARK: Passing on

    private func pass(_ head: PlanRequestHead, _ body: Data, key: String) async {
      let end: @Sendable () -> Void = { connection.cancel() }
      if case .no(let failure) = await relay.admit(id, key: key, bytes: body.count, cancel: end) {
        return await refuse(failure)
      }
      let work = Task { await exchange(head, body, key: key) }
      // Codex says nothing more, so this comes back when it goes away or the chat is over.
      connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in
        work.cancel()
      }
      await relay.finished(id, key: key, tokens: await work.value)
    }

    /// The tokens it cost, or `nil` when nobody said.
    private func exchange(_ head: PlanRequestHead, _ body: Data, key: String) async -> Int? {
      let began = ContinuousClock.now
      var status = 0
      var code: String?
      defer {
        let took = (ContinuousClock.now - began) / .milliseconds(1)
        DaemonLog.shared.record(
          "plan",
          [("status", String(status)), ("code", code ?? "-"), ("ms", String(Int(took)))])
      }
      do {
        let token = try await relay.token(nil)
        var (bytes, response) = try await ask(head, body, token)
        if response.statusCode == 401 {
          let fresh = try await relay.token(token)
          if fresh != token {
            bytes.task.cancel()
            (bytes, response) = try await ask(head, body, fresh)
          }
        }
        status = response.statusCode
        if (200..<300).contains(status) { return await stream(bytes, response, key: key) }
        var said = Data()
        for try await byte in bytes {
          said.append(byte)
          if said.count == Self.largestError { break }
        }
        bytes.task.cancel()
        let failure =
          status >= 400
          ? PlanRelay.Failure(status: status, body: said)
          : .words(502, "OpenAI pointed to another address.")
        if let notice = PlanJSON.notice(
          status: status, error: PlanJSON.object(said)?["error"] as? [String: Any],
          retryAfter: response.value(forHTTPHeaderField: "Retry-After"), now: Date())
        {
          code = notice.code
          await relay.tell(notice, key: key, refusal: failure)
        }
        await refuse(failure)
        return 0
      } catch let error as ChatGPTError {
        let notice = PlanNotice(error)
        let isSignedOut = notice.problem == .signedOut
        let failure = PlanRelay.Failure.words(
          isSignedOut ? 401 : 503, "Nod has no sign-in for this.")
        await relay.tell(notice, key: key, refusal: failure)
        await refuse(failure)
        return 0
      } catch {
        if !Task.isCancelled {
          await relay.tell(PlanNotice(problem: .unreachable), key: key, refusal: nil)
          await refuse(.words(502, "OpenAI did not answer."))
        }
        connection.cancel()
        return nil
      }
    }

    private func ask(
      _ head: PlanRequestHead, _ body: Data, _ token: ChatGPTSecret
    ) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
      var request = URLRequest(url: relay.service.appending(path: head.path))
      request.httpMethod = head.method
      for (name, value) in head.headers where !Self.notPassedOn.contains(name) {
        request.setValue(value, forHTTPHeaderField: name)
      }
      // The tokens are counted from the answer, so it has to come as it is.
      request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
      request.setValue("Bearer \(token.value)", forHTTPHeaderField: "Authorization")
      if head.method == "POST" { request.httpBody = body }
      let (ready, limit) = (request, relay.limits.toBegin)
      return try await withThrowingTaskGroup(
        of: (URLSession.AsyncBytes, HTTPURLResponse).self
      ) { group in
        group.addTask {
          let (bytes, response) = try await relay.session.bytes(
            for: ready, delegate: ChatGPTSession.StayHere())
          guard let response = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
          }
          return (bytes, response)
        }
        group.addTask {
          try await Task.sleep(for: limit)
          throw URLError(.timedOut)
        }
        defer { group.cancelAll() }
        guard let first = try await group.next() else { throw URLError(.unknown) }
        return first
      }
    }

    /// Hands on each line as it comes. An answer that breaks off is left without its end, so
    /// that Codex does not take it for a whole one.
    private func stream(
      _ bytes: URLSession.AsyncBytes, _ response: HTTPURLResponse, key: String
    ) async -> Int? {
      let isEvents =
        response.value(forHTTPHeaderField: "Content-Type")?.contains("event-stream") == true
      var tokens: Int?
      var line = Data()
      var piece = Data()
      do {
        try await send(answerHead(response.statusCode, response.allHeaderFields))
        for try await byte in bytes {
          piece.append(byte)
          if line.count < Self.largestLine { line.append(byte) }
          let isLine = byte == UInt8(ascii: "\n")
          if isLine, isEvents {
            tokens = await read(line, key: key) ?? tokens
            line.removeAll(keepingCapacity: true)
          }
          if isLine || piece.count >= 16 * 1024 {
            try await send(chunk(piece))
            piece.removeAll(keepingCapacity: true)
          }
        }
        if !isEvents { tokens = usage(PlanJSON.object(line)) }
        try await send((piece.isEmpty ? Data() : chunk(piece)) + Data("0\r\n\r\n".utf8))
      } catch {
        if !Task.isCancelled {
          await relay.tell(PlanNotice(problem: .unreachable), key: key, refusal: nil)
        }
        bytes.task.cancel()
        connection.cancel()
      }
      return tokens
    }

    private func usage(_ response: [String: Any]?) -> Int? {
      PlanJSON.tokens((response?["usage"] as? [String: Any])?["total_tokens"])
    }

    /// Looks in one event for what it cost, and for a refusal that came after the start.
    private func read(_ line: Data, key: String) async -> Int? {
      let endings = ["response.completed", "response.incomplete", "response.failed", "\"error\""]
      guard line.starts(with: Data("data:".utf8)),
        endings.contains(where: { line.range(of: Data($0.utf8)) != nil }),
        let event = PlanJSON.object(Data(line.dropFirst(5))), let type = event["type"] as? String,
        type == "error" || endings.contains(type)
      else { return nil }
      let response = event["response"] as? [String: Any]
      let error = (response?["error"] ?? event["error"]) as? [String: Any]
      if type == "error" || type == "response.failed",
        let notice = PlanJSON.notice(
          status: 0, error: error ?? event, retryAfter: nil, now: Date())
      {
        await relay.tell(
          notice, key: key, refusal: .words(429, "OpenAI refused this. Nod does not repeat it."))
      }
      return usage(response)
    }

    // MARK: Answering

    private func answerHead(_ status: Int, _ fields: [AnyHashable: Any]) -> Data {
      var lines = ["HTTP/1.1 \(status) \(status < 300 ? "OK" : "Refused")"]
      for (name, value) in fields {
        guard let name = name as? String, let value = value as? String,
          !Self.notPassedBack.contains(name.lowercased()), PlanRequestHead.isName(name),
          PlanRequestHead.isPlain(value)
        else { continue }
        lines.append("\(name): \(value)")
      }
      lines += ["Transfer-Encoding: chunked", "Connection: close", "", ""]
      return Data(lines.joined(separator: "\r\n").utf8)
    }

    private func chunk(_ data: Data) -> Data {
      Data("\(String(data.count, radix: 16))\r\n".utf8) + data + Data("\r\n".utf8)
    }

    private func refuse(_ failure: PlanRelay.Failure) async {
      let head = answerHead(failure.status, ["Content-Type": "application/json"])
      let body = failure.body.isEmpty ? Data() : chunk(failure.body)
      try? await send(head + body + Data("0\r\n\r\n".utf8))
    }

    private func send(_ data: Data) async throws {
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Void, any Error>) in
        connection.send(
          content: data,
          completion: .contentProcessed { error in
            if let error { continuation.resume(throwing: error) } else { continuation.resume() }
          })
      }
    }
  }

  extension PlanNotice {
    init(_ error: ChatGPTError) {
      switch error {
      case .signedOut, .ended, .declined, .anotherAccount: self.init(problem: .signedOut)
      case .refused(let code): self.init(problem: .refused, code: code)
      case .keychain: self.init(problem: .unavailable, code: "keychain")
      case .unreachable, .timedOut, .busy: self.init(problem: .unreachable)
      }
    }
  }
#endif
