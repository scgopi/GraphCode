#if os(macOS)
  import Foundation
  import Network

  /// Waits on 127.0.0.1 for the browser to come back from OpenAI's page.
  final class ChatGPTCallback: Sendable {
    let redirectURI: String
    private let listener: NWListener
    private let queue: DispatchQueue
    private let answers: AsyncStream<[String: String]>

    /// Listens before the browser opens. `state` is how the answer is known to be for us.
    static func listen(state: String) async throws -> ChatGPTCallback {
      let parameters = NWParameters.tcp
      parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
      let listener = try NWListener(using: parameters)
      let queue = DispatchQueue(label: "app.graphcode.chatgpt-callback")
      let (answers, answered) = AsyncStream<[String: String]>.makeStream(
        bufferingPolicy: .bufferingOldest(1))
      listener.newConnectionHandler = { connection in
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 10) { connection.cancel() }
        read(connection, before: Data()) { target in
          let answer = target.flatMap { values(in: $0, state: state) }
          reply(to: connection, isAccepted: answer != nil)
          if let answer { answered.yield(answer) }
        }
      }
      let (states, stated) = AsyncStream<NWListener.State>.makeStream()
      listener.stateUpdateHandler = { stated.yield($0) }
      listener.start(queue: queue)
      for await state in states {
        switch state {
        case .ready:
          guard let port = listener.port else { break }
          return ChatGPTCallback(
            port: port.rawValue, listener: listener, queue: queue, answers: answers)
        case .failed, .cancelled:
          listener.cancel()
          throw ChatGPTError.refused("no local address")
        default:
          continue
        }
      }
      listener.cancel()
      throw CancellationError()
    }

    private init(
      port: UInt16, listener: NWListener, queue: DispatchQueue,
      answers: AsyncStream<[String: String]>
    ) {
      redirectURI = "http://127.0.0.1:\(port)\(ChatGPTService.callbackPath)"
      self.listener = listener
      self.queue = queue
      self.answers = answers
    }

    func answer(within patience: Duration) async throws -> [String: String] {
      let answers = answers
      return try await withThrowingTaskGroup(of: [String: String].self) { group in
        group.addTask {
          for await answer in answers { return answer }
          throw CancellationError()
        }
        group.addTask {
          try await Task.sleep(for: patience)
          throw ChatGPTError.timedOut
        }
        defer { group.cancelAll() }
        return try await group.next()!
      }
    }

    /// A page being sent is let out first.
    func close() {
      let listener = listener
      queue.async { listener.cancel() }
    }

    private static func read(
      _ connection: NWConnection, before: Data, then: @escaping @Sendable (String?) -> Void
    ) {
      connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, isDone, _ in
        let all = before + (data ?? Data())
        if all.range(of: Data("\r\n\r\n".utf8)) != nil {
          let line = String(decoding: all, as: UTF8.self).prefix { $0 != "\r\n" }.split(
            separator: " ")
          then(line.count == 3 && line[0] == "GET" ? String(line[1]) : nil)
        } else if isDone || all.count > 65_536 {
          then(nil)
        } else {
          read(connection, before: all, then: then)
        }
      }
    }

    /// Any page in the browser can call this address, so only an answer with our `state` counts.
    static func values(in target: String, state: String) -> [String: String]? {
      guard let parts = URLComponents(string: target), parts.path == ChatGPTService.callbackPath
      else { return nil }
      let items = parts.queryItems ?? []
      let values = Dictionary(items.map { ($0.name, $0.value ?? "") }) { first, _ in first }
      guard values.count == items.count, values["state"] == state,
        values["code"] != nil || values["error"] != nil
      else { return nil }
      return values
    }

    private static func reply(to connection: NWConnection, isAccepted: Bool) {
      let words =
        isAccepted
        ? "You can close this page and go back to GraphCode." : "This page belongs to GraphCode."
      let page =
        "<!doctype html><meta charset=utf-8><title>GraphCode</title>"
        + "<body style=\"font:16px -apple-system;margin:4em\">\(words)"
      let head = [
        "HTTP/1.1 \(isAccepted ? "200 OK" : "404 Not Found")", "Content-Type: text/html",
        "Content-Length: \(page.utf8.count)", "Cache-Control: no-store",
        "Referrer-Policy: no-referrer", "Connection: close", "", "",
      ].joined(separator: "\r\n")
      connection.send(
        content: Data((head + page).utf8),
        completion: .contentProcessed { _ in connection.cancel() })
    }
  }
#endif
