#if os(macOS)
  import Foundation

  /// Where a chat asks graphcoded for the plan: `nod-plan.sock`. One line of JSON each way at a
  /// time, one chat for each connection, and the chat's key lives as long as the connection.
  /// Signing in and out is not offered here.
  final class PlanDesk: Sendable {
    struct Rules: Sendable {
      var isNod: @Sendable (_ descriptor: Int32) -> Bool = PlanPeer.isNod
      var isChat: @Sendable (UUID) async -> Bool
      var account: @Sendable () async throws -> ChatGPTAccount?
      var tokenLimit: @Sendable () -> Int
    }

    private struct Asked: Decodable {
      var account: Bool?
      var chat: UUID?
      var run: Bool?
    }

    private struct Reply: Encodable {
      var account: ChatGPTState?
      var pass: PlanPass?
      var notice: PlanNotice?
    }

    private struct ChatGPTState: Encodable {
      var isSignedIn: Bool
      var canUsePlan: Bool
    }

    private let path: String
    private let relay: any PlanRelaying
    private let rules: Rules
    private let queue = DispatchQueue(label: "app.graphcode.plan-desk")
    private let source: any DispatchSourceRead
    private let lines = PlanLines()

    init(path: String, relay: any PlanRelaying, rules: Rules) throws {
      self.path = path
      self.relay = relay
      self.rules = rules
      let descriptor = try Self.listen(at: path)
      source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
      source.setCancelHandler { Darwin.close(descriptor) }
      source.setEventHandler { [weak self] in
        while true {
          let client = accept(descriptor, nil, nil)
          guard client >= 0 else { return }
          guard let self else {
            Darwin.close(client)
            return
          }
          self.serve(client)
        }
      }
      source.resume()
    }

    /// Ends every chat's key with it.
    func close() {
      unlink(path)
      source.cancel()
      lines.closeAll()
    }

    /// The file gets its name when someone can connect to it, not before.
    private static func listen(at path: String) throws -> Int32 {
      let unready = path + ".new"
      var address = sockaddr_un()
      address.sun_family = sa_family_t(AF_UNIX)
      let bytes = Array(unready.utf8)
      guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
        throw POSIXError(.ENAMETOOLONG)
      }
      withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
      let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
      guard descriptor >= 0 else { throw POSIXError(.EMFILE) }
      unlink(unready)
      let isBound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
      }
      // Nobody can connect before `listen`, so the file is never open to others.
      guard isBound == 0, chmod(unready, 0o600) == 0, Darwin.listen(descriptor, 16) == 0,
        fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0, fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0,
        rename(unready, path) == 0
      else {
        Darwin.close(descriptor)
        throw POSIXError(.EADDRNOTAVAIL)
      }
      return descriptor
    }

    private func serve(_ descriptor: Int32) {
      _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
      var noSignal: Int32 = 1
      setsockopt(
        descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
      guard rules.isNod(descriptor), let line = lines.open(descriptor) else {
        Darwin.close(descriptor)
        return
      }
      let (relay, rules) = (relay, rules)
      Task {
        var key: String?
        for await data in line.received {
          guard let asked = try? JSONDecoder().decode(Asked.self, from: data) else { break }
          if asked.account == true {
            let account = try? await rules.account()
            line.send(
              Reply(
                account: .init(
                  isSignedIn: account != nil, canUsePlan: account?.canUsePlan ?? false)))
          } else if asked.run == true, let key {
            await relay.beginRun(key, limit: rules.tokenLimit())
          } else if let chat = asked.chat, key == nil {
            let reply = await Self.open(chat, relay, rules) { line.send(Reply(notice: $0)) }
            key = reply.pass?.key
            line.send(reply)
          } else {
            break
          }
        }
        if let key { await relay.close(key) }
        line.close()
      }
    }

    private static func open(
      _ chat: UUID, _ relay: any PlanRelaying, _ rules: Rules,
      notify: @escaping @Sendable (PlanNotice) -> Void
    ) async -> Reply {
      guard await rules.isChat(chat) else {
        return Reply(notice: PlanNotice(problem: .refused, code: "not_a_chat"))
      }
      do {
        guard let account = try await rules.account() else {
          return Reply(notice: PlanNotice(problem: .signedOut))
        }
        guard account.canUsePlan else { return Reply(notice: PlanNotice(problem: .noPlan)) }
        return Reply(pass: try await relay.open(limit: rules.tokenLimit(), notify: notify))
      } catch let error as ChatGPTError {
        return Reply(notice: PlanNotice(error))
      } catch {
        return Reply(notice: PlanNotice(problem: .unavailable, code: "relay"))
      }
    }
  }

  /// The open connections. None of them holds a thread while it is quiet.
  private final class PlanLines: @unchecked Sendable {
    private let lock = NSLock()
    private var open: [ObjectIdentifier: PlanLine] = [:]
    private static let most = 256

    func open(_ descriptor: Int32) -> PlanLine? {
      lock.withLock {
        guard open.count < Self.most else { return nil }
        let line = PlanLine(descriptor) { [weak self] line in
          guard let self else { return }
          self.lock.withLock { self.open[ObjectIdentifier(line)] = nil }
        }
        open[ObjectIdentifier(line)] = line
        return line
      }
    }

    func closeAll() {
      for line in lock.withLock({ Array(open.values) }) { line.close() }
    }
  }

  private final class PlanLine: @unchecked Sendable {
    let received: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private let descriptor: Int32
    private let queue = DispatchQueue(label: "app.graphcode.plan-line")
    private let source: any DispatchSourceRead
    private let closed: @Sendable (PlanLine) -> Void
    /// Only touched on `queue`.
    private var buffer = Data()
    private var isOver = false
    private static let longest = 4096

    init(_ descriptor: Int32, closed: @escaping @Sendable (PlanLine) -> Void) {
      self.descriptor = descriptor
      self.closed = closed
      (received, continuation) = AsyncStream<Data>.makeStream(
        bufferingPolicy: .bufferingOldest(16))
      _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
      source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
      source.setCancelHandler { Darwin.close(descriptor) }
      source.setEventHandler { [weak self] in self?.read() }
      source.resume()
    }

    func send(_ message: some Encodable) {
      let encoder = JSONEncoder()
      encoder.dateEncodingStrategy = .iso8601
      guard let data = try? encoder.encode(message) else { return }
      queue.async { [self] in
        guard !isOver else { return }
        let line = data + Data("\n".utf8)
        let sent = line.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
        // A few hundred bytes always fit, unless nobody reads them any more.
        if sent != line.count { end() }
      }
    }

    func close() {
      queue.async { [self] in end() }
    }

    private func end() {
      guard !isOver else { return }
      isOver = true
      continuation.finish()
      source.cancel()
      closed(self)
    }

    private func read() {
      var bytes = [UInt8](repeating: 0, count: Self.longest)
      let count = Darwin.read(descriptor, &bytes, bytes.count)
      if count < 0, errno == EAGAIN || errno == EINTR { return }
      guard count > 0 else { return end() }
      buffer.append(contentsOf: bytes.prefix(count))
      while let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
        continuation.yield(Data(buffer[buffer.startIndex..<newline]))
        buffer = Data(buffer[(newline + 1)...])
      }
      if buffer.count >= Self.longest { end() }
    }
  }
#endif
