import Foundation

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

#if !os(Windows)
  /// One ssh or gh run that cannot outlive this process, not even when it is killed.
  ///
  /// It runs under a small shell in a process group of their own. A watch in that group
  /// polls this process once a second and, when it has gone, kills the whole group with
  /// SIGKILL: a hung ssh ignores less than that, and gh and a `ProxyCommand` have children
  /// that killing the parent alone would leave behind.
  ///
  /// The child's stdin is a pipe held here, so ending it, deliberately or by dying, is also
  /// the polite signal. `HostTunnelDial.holdCommand` waits for it on the host.
  final class SupervisedDial: @unchecked Sendable {
    enum Ending: Equatable, Sendable {
      case line(String)
      case exited(Int32)
      case timedOut
    }

    static let script = """
      [ "$(ps -o pgid= -p $$ | tr -d ' ')" = "$$" ] || exit 70; \
      exec 3<&0 < /dev/null; \
      ( exec 3<&-; while kill -0 $PPID 2>/dev/null; do sleep 1; done; sleep 2; kill -KILL 0 ) & \
      "$@" <&3 3<&- & gc_c=$!; exec 3<&-; wait $gc_c; gc_rc=$?; \
      trap '' TERM; kill -TERM 0; exit $gc_rc
      """

    private static let outputLimit = 4096

    private let process = Process()
    private let input = Pipe()
    private let output: DescriptorReader
    private let errors: DescriptorReader
    private let lock = NSLock()
    private var text = ""
    private var errorText = Data()
    private var ending: Ending?
    private var exitStatus: Int32?
    private var lineWaiter: CheckedContinuation<Ending, Never>?
    private var isInputClosed = false
    private var pongWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var exitWaiters: [CheckedContinuation<Int32, Never>] = []

    init(_ invocation: [String]) throws {
      process.executableURL = URL(fileURLWithPath: "/bin/sh")
      process.arguments = ["-c", Self.script, "graphcode-tunnel"] + invocation
      let outputPipe = Pipe()
      let errorPipe = Pipe()
      output = DescriptorReader(copying: outputPipe.fileHandleForReading)
      errors = DescriptorReader(copying: errorPipe.fileHandleForReading)
      process.standardInput = input
      process.standardOutput = outputPipe
      process.standardError = errorPipe
      // A child forked elsewhere in this process must not hold the pipe open after us.
      _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC)
      #if canImport(Darwin)
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
      #endif
      process.terminationHandler = { [weak self] process in
        let status = process.terminationStatus
        // A child it left behind can still print what it was told last.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { self?.exited(status) }
      }
      // Foundation on Linux never frees a process, nor the pipes it was given, so whatever
      // is not closed here stays open for good.
      defer {
        try? outputPipe.fileHandleForReading.close()
        try? errorPipe.fileHandleForReading.close()
      }
      do { try process.runWithOpenSignals() } catch {
        closePipes()
        try? input.fileHandleForReading.close()
        try? outputPipe.fileHandleForWriting.close()
        try? errorPipe.fileHandleForWriting.close()
        throw error
      }
      output.start { [weak self] in self?.receive($0) }
      errors.start { [weak self] in self?.receiveError($0) }
    }

    deinit {
      closePipes()
      Self.kill(process)
    }

    private func closePipes() {
      output.stop()
      errors.stop()
      closeInput()
    }

    private func closeInput() {
      lock.withLock {
        guard !isInputClosed else { return }
        isInputClosed = true
        try? input.fileHandleForWriting.close()
      }
    }

    /// The first line the far end marked as its answer, without the marker, or how the dial
    /// ended without one. Anything a login shell prints around it is ignored.
    func answer(within limit: Duration) async -> Ending {
      let timer = Task { [weak self] in
        try await Task.sleep(for: limit)
        self?.settle(.timedOut)
      }
      defer { timer.cancel() }
      return await withCheckedContinuation { continuation in
        let known = lock.withLock { () -> Ending? in
          if let ending { return ending }
          lineWaiter = continuation
          return nil
        }
        if let known { continuation.resume(returning: known) }
      }
    }

    func exit() async -> Int32 {
      await withCheckedContinuation { continuation in
        let known = lock.withLock { () -> Int32? in
          if let exitStatus { return exitStatus }
          exitWaiters.append(continuation)
          return nil
        }
        if let known { continuation.resume(returning: known) }
      }
    }

    /// Whether the far end still answers, which proves the connection and says nothing of
    /// any daemon behind it.
    func isAnswering(within limit: Duration) async -> Bool {
      let id = UUID()
      let timer = Task { [weak self] in
        try await Task.sleep(for: limit)
        self?.answered(id, false)
      }
      defer { timer.cancel() }
      return await withCheckedContinuation { continuation in
        let asked = lock.withLock { () -> Bool in
          guard !isInputClosed, exitStatus == nil else { return false }
          pongWaiters[id] = continuation
          return write(input.fileHandleForWriting.fileDescriptor, "\n", 1) == 1
        }
        if !asked, !answered(id, false) { continuation.resume(returning: false) }
      }
    }

    /// Ends it: politely, so the host can clear its socket, then with SIGKILL.
    func stop(grace: Duration = .seconds(2)) async {
      closeInput()
      if await withDeadline(grace, { await self.exit() }) != nil { return }
      Self.kill(process)
      _ = await withDeadline(.seconds(5)) { await self.exit() }
    }

    /// The last thing ssh or gh complained about, in one printable line.
    var complaint: String {
      let data = lock.withLock { errorText }
      let line = String(decoding: data, as: UTF8.self)
        .split(whereSeparator: \.isNewline)
        .last { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
      let printable = (line ?? "").unicodeScalars.filter {
        !CharacterSet.controlCharacters.contains($0)
      }
      return String(String.UnicodeScalarView(printable.prefix(200)))
        .trimmingCharacters(in: .whitespaces)
    }

    private static func kill(_ process: Process) {
      guard process.isRunning else { return }
      let group = process.processIdentifier
      guard group > 1, getpgid(group) == group else { return }
      #if canImport(Darwin)
        _ = Darwin.kill(-group, SIGKILL)
      #else
        _ = Glibc.kill(-group, SIGKILL)
      #endif
    }

    private func receive(_ data: Data) {
      let answers = lock.withLock { () -> [String] in
        text = String((text + String(decoding: data, as: UTF8.self)).suffix(Self.outputLimit))
        var lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        text = String(lines.removeLast())
        return lines.filter { $0.hasPrefix(HostTunnelDial.marker) }
          .map { String($0.dropFirst(HostTunnelDial.marker.count)) }
      }
      for answer in answers {
        guard answer == HostTunnelDial.pong else {
          settle(.line(answer))
          continue
        }
        for id in lock.withLock({ Array(pongWaiters.keys) }) { answered(id, true) }
      }
    }

    @discardableResult
    private func answered(_ id: UUID, _ value: Bool) -> Bool {
      guard let waiter = lock.withLock({ pongWaiters.removeValue(forKey: id) }) else {
        return false
      }
      waiter.resume(returning: value)
      return true
    }

    private func receiveError(_ data: Data) {
      lock.withLock { errorText = Data((errorText + data).suffix(Self.outputLimit)) }
    }

    private func settle(_ value: Ending) {
      let waiter = lock.withLock { () -> CheckedContinuation<Ending, Never>? in
        guard ending == nil else { return nil }
        ending = value
        defer { lineWaiter = nil }
        return lineWaiter
      }
      waiter?.resume(returning: value)
    }

    private func exited(_ status: Int32) {
      // First, so whoever hears of the end also finds what was printed last.
      output.finish()
      errors.finish()
      defer { closeInput() }
      settle(.exited(status))
      defer { for id in lock.withLock({ Array(pongWaiters.keys) }) { answered(id, false) } }
      let waiters = lock.withLock { () -> [CheckedContinuation<Int32, Never>] in
        exitStatus = status
        defer { exitWaiters = [] }
        return exitWaiters
      }
      for waiter in waiters { waiter.resume(returning: status) }
    }
  }
#endif
