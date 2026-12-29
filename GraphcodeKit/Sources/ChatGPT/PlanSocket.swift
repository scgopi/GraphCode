#if os(macOS)
  import Foundation

  /// Something graphcoded opens with the plan's switch and closes with it.
  protocol PlanDoor: Sendable {
    func close()
  }

  /// A socket of this person's with one line of JSON at a time, both ways.
  final class PlanSocket: PlanDoor {
    private let path: String
    private let admits: @Sendable (_ descriptor: Int32) -> Bool
    private let serve: @Sendable (PlanLine) async -> Void
    private let queue = DispatchQueue(label: "app.graphcode.plan-desk")
    private let source: any DispatchSourceRead
    private let lines = PlanLines()

    /// A connection is over when `serve` returns.
    init(
      path: String, admits: @escaping @Sendable (Int32) -> Bool,
      serve: @escaping @Sendable (PlanLine) async -> Void
    ) throws {
      self.path = path
      self.admits = admits
      self.serve = serve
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
          self.take(client)
        }
      }
      source.resume()
    }

    func close() {
      unlink(path)
      source.cancel()
      lines.closeAll()
    }

    /// The file gets its name when someone can connect to it, not before.
    private static func listen(at path: String) throws -> Int32 {
      let unready = path + ".new"
      guard let address = address(unready) else { throw POSIXError(.ENAMETOOLONG) }
      let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
      guard descriptor >= 0 else { throw POSIXError(.EMFILE) }
      unlink(unready)
      let isBound = with(address) { bind(descriptor, $0, $1) }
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

    static func connect(to path: String) -> Int32? {
      guard let address = address(path) else { return nil }
      let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
      guard descriptor >= 0 else { return nil }
      PlanLine.prepare(descriptor)
      if with(address, { Darwin.connect(descriptor, $0, $1) }) == 0 { return descriptor }
      Darwin.close(descriptor)
      return nil
    }

    private static func address(_ path: String) -> sockaddr_un? {
      var address = sockaddr_un()
      address.sun_family = sa_family_t(AF_UNIX)
      let bytes = Array(path.utf8)
      guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
      withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
      return address
    }

    private static func with(
      _ address: sockaddr_un, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32
    ) -> Int32 {
      withUnsafePointer(to: address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
      }
    }

    private func take(_ descriptor: Int32) {
      PlanLine.prepare(descriptor)
      guard admits(descriptor), let line = lines.open(descriptor) else {
        Darwin.close(descriptor)
        return
      }
      let serve = serve
      Task {
        await serve(line)
        line.close()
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

  final class PlanLine: @unchecked Sendable {
    let received: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private let descriptor: Int32
    private let queue = DispatchQueue(label: "app.graphcode.plan-line")
    private let source: any DispatchSourceRead
    private let closed: @Sendable (PlanLine) -> Void
    /// Only touched on `queue`.
    private var buffer = Data()
    private var isOver = false
    private let longest: Int

    /// No signal when the other side is gone, and no child inherits it.
    static func prepare(_ descriptor: Int32) {
      _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
      var noSignal: Int32 = 1
      setsockopt(
        descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
    }

    init(
      _ descriptor: Int32, longest: Int = 4096,
      closed: @escaping @Sendable (PlanLine) -> Void = { _ in }
    ) {
      self.descriptor = descriptor
      self.longest = longest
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
      var bytes = [UInt8](repeating: 0, count: longest)
      let count = Darwin.read(descriptor, &bytes, bytes.count)
      if count < 0, errno == EAGAIN || errno == EINTR { return }
      guard count > 0 else { return end() }
      buffer.append(contentsOf: bytes.prefix(count))
      while let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
        continuation.yield(Data(buffer[buffer.startIndex..<newline]))
        buffer = Data(buffer[(newline + 1)...])
      }
      if buffer.count >= longest { end() }
    }
  }
#endif
