import Foundation

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

// A Windows machine is never the host of a handover, and has no `flock`.
#if !os(Windows)
  extension Duration {
    var inSeconds: TimeInterval {
      TimeInterval(components.seconds) + TimeInterval(components.attoseconds) / 1e18
    }
  }

  /// How far the host has seen each handover: `<support directory>/handover/<id>.mark`.
  ///
  /// The Mac stops waiting for a call long before the call has to end, so one can get to its work
  /// after the Mac has gone on or given the handover up. Such a call has no effect.
  struct HandoverMarks: Sendable {
    enum MarkError: Error, Equatable {
      /// The Mac has gone on since this call was made.
      case over
      case damaged
      case locked
      /// Another call held the lock until this one had no time left.
      case busy
    }

    private struct Mark: Codable {
      var position: HandoverRecord.Position
      var isClosed: Bool
    }

    /// A call has no effect once it is this old, so nothing can come after the mark is gone.
    static let callsLast: TimeInterval = 3_600
    static let marksLast: TimeInterval = 7 * 86_400

    private let directory: URL
    private let now: @Sendable () -> Date

    init(supportDirectory: URL, now: @escaping @Sendable () -> Date = { Date() }) {
      directory = supportDirectory.appendingPathComponent("handover", isDirectory: true)
      self.now = now
    }

    /// Runs `effect` unless the call is late. One at a time on this machine, so a call that takes
    /// the place of another starts after that one has ended.
    ///
    /// `started` is when this machine got the call. `limit` is for the wait and the effect, and has
    /// to be shorter than the Mac's: one that hangs would keep the lock from every other handover
    /// here. An effect does not begin with less than `least` left.
    /// Only the end of the process lets go of the lock then, so `expire` is `_exit`, and only a
    /// process made for this one call may do that: never the daemon.
    func perform<Value>(
      _ id: UUID, at position: HandoverRecord.Position, started: Date, closes: Bool = false,
      limit: TimeInterval, least: TimeInterval = 0, expire: @escaping @Sendable () -> Void,
      _ effect: () throws -> Value
    ) throws -> Value {
      try DurableFile.createDirectory(directory)
      let lock = open(
        directory.appendingPathComponent("lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
      guard lock >= 0 else { throw MarkError.locked }
      defer { close(lock) }
      let deadline = ContinuousClock.now + .seconds(limit)
      while flock(lock, LOCK_EX | LOCK_NB) != 0 {
        guard errno == EINTR || errno == EWOULDBLOCK else { throw MarkError.locked }
        guard ContinuousClock.now + .seconds(least) < deadline else { throw MarkError.busy }
        Thread.sleep(forTimeInterval: 0.05)
      }
      let age = now().timeIntervalSince(started)
      guard age >= 0, age < Self.callsLast else { throw MarkError.over }
      removeOld()

      let url = directory.appendingPathComponent("\(id.uuidString).mark")
      if FileManager.default.fileExists(atPath: url.path) {
        guard let mark = try? JSONDecoder().decode(Mark.self, from: Data(contentsOf: url)) else {
          throw MarkError.damaged
        }
        guard position >= mark.position, !mark.isClosed || closes else { throw MarkError.over }
      }
      // Before the effect: what is half done must keep an earlier call out too.
      try DurableFile.replace(
        url, with: JSONEncoder().encode(Mark(position: position, isClosed: closes)))
      let timer = DispatchWorkItem(block: expire)
      DispatchQueue.global().asyncAfter(
        deadline: .now() + (deadline - ContinuousClock.now).inSeconds, execute: timer)
      defer { timer.cancel() }
      return try effect()
    }

    /// Runs `body` while no call of a handover does. Nil at once when one is under way: the
    /// daemon asks for this, and that call may be waiting for the daemon.
    func whileIdle<Value: Sendable>(_ body: @Sendable () async -> Value) async -> Value? {
      guard (try? DurableFile.createDirectory(directory)) != nil else { return nil }
      let lock = open(
        directory.appendingPathComponent("lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
      guard lock >= 0 else { return nil }
      defer { close(lock) }
      guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { return nil }
      return await body()
    }

    /// Both the marks of closed handovers and those whose Mac never came back.
    private func removeOld() {
      let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
      for name in names where name.hasSuffix(".mark") {
        let url = directory.appendingPathComponent(name)
        guard
          let written = (try? FileManager.default.attributesOfItem(atPath: url.path))?[
            .modificationDate] as? Date,
          now().timeIntervalSince(written) > Self.marksLast
        else { continue }
        try? FileManager.default.removeItem(at: url)
      }
    }
  }
#endif
