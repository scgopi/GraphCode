import Foundation

#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif

/// The daemon's outbound half of one client connection: frames are handed over and
/// written by a thread of the channel's own, so a peer that has stopped reading can
/// never stall the caller that produced the frame.
///
/// This exists because of what `graphChanged` is. The daemon broadcasts the *whole*
/// graph to every connected client on every change, and that frame is a couple of orders
/// of magnitude larger than a unix socket's send buffer — 176 KB against `SO_SNDBUF`'s
/// 8 KB on the graph this was measured against. A blocking `write` of a frame that size
/// cannot be handed to the kernel and forgotten: it only completes as the peer drains,
/// repeatedly, mid-frame. The callers doing that writing were `GraphStore` and
/// `ProjectRegistry`, both actors, so one client that stopped reading for a moment —
/// which is exactly what the `graphcode` CLI does while it renders its output — parked a
/// `GraphStore` thread inside `write(2)`, and every other command for that project queued
/// behind it until that client happened to exit. Measured: a healthy round trip of 6 ms
/// became a hard timeout past 12 s, with one non-draining client attached and nothing
/// else wrong. That is issue #288 — `mail inbox` timing out against a daemon that was
/// never busy, only blocked.
///
/// A thread per channel rather than a shared queue: the write it performs blocks for as
/// long as the peer is wedged, and putting that on `DispatchQueue.global()` would tie up
/// a pool worker per stalled client — the same exhaustion one level down. Connections are
/// few and a thread that spends its life blocked on one descriptor costs nothing but its
/// stack.
final class OutboundChannel: @unchecked Sendable {
  /// How much undelivered data a channel keeps before it gives the client up for lost.
  ///
  /// A safety valve rather than a working limit: reaching it means a peer stopped reading
  /// and stayed stopped across many changes. Disconnecting it is the honest outcome — it
  /// is already arbitrarily far behind, and the graph it would eventually receive is one
  /// the daemon has long since replaced.
  ///
  /// Sized for the backlog a *healthy* client can legitimately carry. Supersession keeps
  /// each graph to one undelivered snapshot, but the keys are per graph, so a client
  /// joined to many projects can hold one of each at once — the budget has to clear that
  /// comfortably, or the fix for cross-project supersession would start disconnecting the
  /// very clients it exists to serve.
  static let maxBacklogBytes = 4 * 1024 * 1024

  private struct Frame {
    let data: Data
    /// Frames sharing a key supersede one another while undelivered — see `send`.
    let supersedingKey: String?
  }

  fileprivate let fileDescriptor: Int32
  private let backlogBudget: Int
  /// Whether the descriptor takes socket calls. `send(2)` and `poll`-for-writability are
  /// how a socket is written without blocking, and they are meaningless on anything else —
  /// tests hand these stores a `/dev/null`, where `send` fails outright with `ENOTSOCK`.
  /// A non-socket cannot block a writer the way a peer that stopped reading can, so a
  /// plain `write` is both correct and sufficient there.
  private let isSocket: Bool
  /// The file the descriptor referred to when the channel was made — see
  /// `OutboundChannels.open`, which replaces a channel whose number now names another.
  let identity: FileIdentity?
  /// Which connection this is, for the log — descriptor numbers are reused within
  /// minutes, so a line keyed on `fd` alone cannot name a client. The registry passes
  /// the connection's id (its first eight characters), the same `id=` its `connect`
  /// line carries.
  private let tag: String?
  private let condition = NSCondition()
  private var pending: [Frame] = []
  private var pendingBytes = 0
  private var isClosing = false
  private var isFinished = false
  private var isWriting = false
  private var isReleased = false

  /// `backlogBudget` is injectable so tests can exercise the valve without moving
  /// megabytes through a socket to reach it.
  init(
    fileDescriptor: Int32, backlogBudget: Int = OutboundChannel.maxBacklogBytes,
    tag: String? = nil
  ) {
    self.tag = tag
    self.fileDescriptor = fileDescriptor
    self.backlogBudget = backlogBudget
    var socketType: Int32 = 0
    var typeSize = socklen_t(MemoryLayout<Int32>.size)
    isSocket =
      getsockopt(fileDescriptor, SOL_SOCKET, SO_TYPE, &socketType, &typeSize) == 0
    identity = FileIdentity(of: fileDescriptor)
    Self.armAgainstSIGPIPE(fileDescriptor)
    Self.boundBlockingSends(on: fileDescriptor)
    // Captured strongly on purpose: the channel must outlive the registry's reference to
    // it, because the descriptor is closed by `pump` on its way out. A weak capture would
    // let a channel released without `close()` take its thread — and its unclosed
    // descriptor — with it.
    let thread = Thread { [self] in pump() }
    thread.name = "graphcoded.outbound.\(fileDescriptor)"
    // Matches the callers it serves. A writer left at the default class is a priority
    // inversion waiting to happen: `closeAndWait` blocks the disconnecting thread on this
    // one, and answering a client's command is interactive work whoever is waiting on it.
    thread.qualityOfService = .userInitiated
    thread.start()
  }

  /// Writing to a socket whose peer has gone — or one this channel has just shut down on
  /// its way out — otherwise raises `SIGPIPE`, and the default action kills the process.
  /// The channel arms the descriptor itself rather than trusting whoever handed it over:
  /// `graphcoded` does set this on the sockets it accepts, but a writer that only survives
  /// because its caller remembered is a crash waiting for the one caller that does not.
  private static func armAgainstSIGPIPE(_ fileDescriptor: Int32) {
    #if canImport(Darwin)
      var enabled: Int32 = 1
      setsockopt(
        fileDescriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
    #else
      // Linux has no per-socket SO_NOSIGPIPE; ignoring it process-wide is the equivalent
      // armour, and makes the write return EPIPE the error path already handles.
      ChildSignals.ignoreHere(SIGPIPE)
    #endif
  }

  /// Bounds how long one `send(2)` may sit inside the kernel before it comes back with
  /// whatever it managed to write.
  ///
  /// `MSG_DONTWAIT` is not enough on its own, which is the correction this exists to
  /// make. On macOS that flag does **nothing** for `send` on a blocking AF_UNIX stream
  /// socket: measured here, 60 KB into a peer with a 4 KB buffer was still inside `send`
  /// after 120 seconds. So the poll loop below never ran, and the writer parked in the
  /// syscall exactly as it had before — the actor stayed safe, because that is the
  /// thread's doing, but `closeAndWait` was not bounded the way its comment promised.
  ///
  /// `SO_SNDTIMEO` is the half that works. It applies only to sending, so the reader —
  /// which shares this open file description — is untouched, unlike `O_NONBLOCK`. With
  /// it a full peer returns a short count after one timeout rather than never, and the
  /// loop below does what it always claimed to.
  private static func boundBlockingSends(on fileDescriptor: Int32) {
    var timeout = timeval(
      tv_sec: 0, tv_usec: suseconds_t(Int(writabilityPollMilliseconds) * 1000))
    setsockopt(
      fileDescriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
  }

  /// Queues a frame and returns immediately.
  ///
  /// `supersedingKey` replaces any still-undelivered frame carrying the same key rather
  /// than queueing behind it. `graphChanged` uses this and is the reason it exists: the
  /// event carries the entire graph and never a diff, so a snapshot that has not left the
  /// building is worthless the moment a newer one exists, and a slow client should be
  /// caught up rather than walked through every state the graph passed through while it
  /// was not reading. Anything a client must see each time — an `errorOccurred` answering
  /// one command — passes `nil` and keeps its place in the queue.
  ///
  /// Returns `false` once the channel is finished, which is how a caller learns the
  /// connection is gone without having waited for a write to fail.
  @discardableResult
  func send(_ data: Data, supersedingKey: String? = nil) -> Bool {
    condition.lock()
    defer { condition.unlock() }
    guard !isClosing, !isFinished else { return false }

    if let supersedingKey {
      // An answer speaks of the snapshot before it, so what waits ahead of one stays.
      let start = pending.lastIndex { $0.supersedingKey == nil }.map { $0 + 1 } ?? 0
      for index in pending.indices.reversed()
      where index >= start && pending[index].supersedingKey == supersedingKey {
        pendingBytes -= pending.remove(at: index).data.count
      }
    }

    pending.append(Frame(data: data, supersedingKey: supersedingKey))
    pendingBytes += data.count

    // The frame just queued is excluded from the measurement, so a single frame is always
    // allowed however large it is. Measuring the whole queue meant one oversized snapshot
    // tripped the valve on its own, which would disconnect a perfectly healthy reader for
    // the crime of opening a big graph — and the bigger the graph grew, the more certain
    // it became that nobody could open it at all. What the budget is for is a *backlog*:
    // frames piling up behind a peer that has stopped reading.
    if pendingBytes - data.count > backlogBudget {
      // Not a write failure, so nothing else will report it: say so before dropping the
      // client, or a disconnect this daemon *chose* reads afterwards as one it suffered.
      DaemonLog.shared.record(
        "backlog-drop",
        [
          ("conn", tag ?? "?"), ("fd", String(fileDescriptor)),
          ("pending_bytes", String(pendingBytes)),
          ("budget", String(backlogBudget)),
        ])
      beginClosingLocked()
    }

    condition.signal()
    return true
  }

  /// Whether this channel can still carry frames. A channel goes dead when its write
  /// failed or its backlog budget ran out, and a dead one must never be left standing in
  /// the registry: the next connection to be handed the same descriptor number would
  /// inherit it and find every send refused.
  var isAlive: Bool {
    condition.lock()
    defer { condition.unlock() }
    return !isClosing && !isFinished
  }

  /// Gives up the descriptor without touching it: stops accepting frames, drops the
  /// backlog, and lets the writer thread retire on its own.
  ///
  /// For a channel whose descriptor number has already been taken over by a new
  /// connection. `closeAndWait` would be wrong there — its `shutdown` would tear down the
  /// *new* connection now answering to that number.
  func detach() {
    condition.lock()
    isClosing = true
    pending.removeAll()
    pendingBytes = 0
    condition.broadcast()
    condition.unlock()
  }

  /// Stops the writer and returns only once it is no longer touching the descriptor, so
  /// the caller can close it safely.
  ///
  /// The wait is what makes the descriptor's ownership single. Closing it while a write
  /// is in flight would free a number the kernel is free to hand straight to the next
  /// `accept`, and the reader still blocked on it would then be reading someone else's
  /// connection. The wait is bounded because `beginClosingLocked` shuts the socket down,
  /// which makes a write parked on a wedged peer fail rather than wait.
  func closeAndWait() {
    condition.lock()
    beginClosingLocked()
    condition.broadcast()
    while !isFinished {
      condition.wait()
    }
    condition.unlock()
  }

  /// Waits for everything queued to reach the kernel, so an answer sent just before a
  /// close is not dropped with the backlog.
  func flush(timeout: TimeInterval) {
    let deadline = Date().addingTimeInterval(timeout)
    condition.lock()
    defer { condition.unlock() }
    while isWriting || !pending.isEmpty, !isClosing, !isFinished {
      guard condition.wait(until: deadline) else { return }
    }
  }

  private func beginClosingLocked() {
    guard !isClosing else { return }
    isClosing = true
    pending.removeAll()
    pendingBytes = 0
    // A writer parked inside `write(2)` on a wedged peer will not notice a flag, and
    // neither will the connection loop's reader. Tearing the socket down makes both
    // return, which is how a client this daemon gives up on is actually let go.
    // `Int32(…)` because Glibc imports `SHUT_RDWR` as `Int` where Darwin gives `Int32`;
    // without the conversion this compiles on macOS and fails the Linux build.
    if ownsDescriptor { shutdown(fileDescriptor, Int32(SHUT_RDWR)) }
  }

  /// False once the number was closed behind this channel's back: it is another file's by
  /// now, which gets neither a frame nor a shutdown nor a close.
  private var ownsDescriptor: Bool { FileIdentity(of: fileDescriptor) == identity }

  /// Only after `closeAndWait`. Once: two openings of `/dev/null` look the same, so a second
  /// close could take the number from its next owner.
  fileprivate func closeDescriptor() {
    let isFirst = condition.withLock {
      defer { isReleased = true }
      return !isReleased
    }
    if isFirst, ownsDescriptor { posixClose(fileDescriptor) }
  }

  /// Never closes the descriptor: `closeAndWait`'s caller owns that, and only once this
  /// has stopped.
  private func pump() {
    while true {
      condition.lock()
      while pending.isEmpty && !isClosing {
        condition.wait()
      }
      if isClosing {
        condition.unlock()
        break
      }
      let frame = pending.removeFirst()
      pendingBytes -= frame.data.count
      isWriting = true
      condition.unlock()

      // Another file's socket may not be armed against SIGPIPE.
      guard ownsDescriptor else { break }

      let started = Date()
      blockedSeconds = 0
      blockedSince = nil
      stallReported = false
      let delivered = writeFrame(frame.data)
      if let since = blockedSince {
        blockedSeconds += Date().timeIntervalSince(since)
        blockedSince = nil
      }
      // Only writes that waited or failed are worth a line: a frame that fits the
      // peer's buffer says nothing, and a healthy graph would drown the log in them.
      // What this records is the field that names #288 — how long one client held a
      // write — kept apart from the broadcast's own duration, which now never waits.
      if blockedSeconds > 0 || !delivered {
        var fields: [(String, String)] = [
          ("conn", tag ?? "?"), ("fd", String(fileDescriptor)),
          ("bytes", String(frame.data.count + FramedMessageIO.headerLength)),
          ("ms", DaemonLog.milliseconds(Date().timeIntervalSince(started))),
          ("blocked_ms", DaemonLog.milliseconds(blockedSeconds)),
        ]
        if !delivered { fields.append(("errno", String(lastErrno))) }
        DaemonLog.shared.record("write", fields)
      }
      if !delivered {
        // Either the peer is gone or we were asked to stop. Shut the socket down so the
        // connection loop's reader stops waiting on it too, rather than holding the
        // connection open on one live half.
        condition.lock()
        beginClosingLocked()
        condition.unlock()
        break
      }
      condition.lock()
      isWriting = false
      condition.broadcast()
      condition.unlock()
    }
    condition.lock()
    isFinished = true
    condition.broadcast()
    condition.unlock()
  }

  /// How long the frame just written spent waiting for the peer to make room, and the
  /// errno a failed write ended on — read by `pump` for the log line, written only by
  /// the writer thread.
  private var blockedSeconds: TimeInterval = 0
  private var lastErrno: Int32 = 0
  private var stallReported = false
  /// When the current stretch of waiting began — the first `EAGAIN` of a run of them.
  /// Measured by the clock rather than by summing `poll` durations: `poll` on a unix
  /// socket returns early often enough on macOS that the sum badly undercounts a wait
  /// the writer is plainly still in.
  private var blockedSince: Date?

  /// Everything the frame has waited so far, the open stretch included.
  private var blockedSoFar: TimeInterval {
    blockedSeconds + (blockedSince.map { Date().timeIntervalSince($0) } ?? 0)
  }

  /// How long a write may wait on its peer before the log names it. A write parked on
  /// a client that never reads again *completes* never, so a line written only at
  /// completion would say nothing about exactly the client worth knowing about — the
  /// #288 stall left no trace for that reason. Past this the writer records the stall
  /// once, with what it has waited so far, and the completing line carries the total.
  static let stallThreshold: TimeInterval = 0.25

  private var shouldStop: Bool {
    condition.lock()
    defer { condition.unlock() }
    return isClosing
  }

  /// Short enough that closing a channel whose peer stopped reading is prompt, long
  /// enough that a healthy slow reader costs no measurable spinning.
  private static let writabilityPollMilliseconds: Int32 = 50

  /// Writes one length-prefixed frame, returning false if the peer failed or the channel
  /// was closed part-way through.
  ///
  /// No single `send` may park here indefinitely: `SO_SNDTIMEO` (set in `init`) bounds it,
  /// and a short count is followed by a bounded `poll` for writability. That is what lets
  /// `closeAndWait` promise to return — a thread already blocked inside a send on a unix
  /// socket is **not** reliably woken by another thread's `shutdown`, so a wedged peer
  /// could otherwise hang the disconnecting caller for ever, which is how this showed up
  /// the first time: the full test suite hanging on a channel whose client never read.
  /// Coming back every slice lets the writer notice `isClosing` by itself instead of
  /// depending on being interrupted.
  ///
  /// `MSG_DONTWAIT` is passed too, but do not rely on it: on macOS it does nothing for
  /// `send` on a blocking unix socket (see `boundBlockingSends`). It is kept because it
  /// is honoured on Linux and costs nothing where it is not. Neither is `O_NONBLOCK` on
  /// the descriptor, which would change the *reader* that shares this open file
  /// description — a reader returning `EAGAIN` would tear down every connection.
  private func writeFrame(_ data: Data) -> Bool {
    let length = UInt32(data.count)
    var buffer = Data(capacity: 4 + data.count)
    buffer.append(UInt8((length >> 24) & 0xff))
    buffer.append(UInt8((length >> 16) & 0xff))
    buffer.append(UInt8((length >> 8) & 0xff))
    buffer.append(UInt8(length & 0xff))
    buffer.append(data)

    return buffer.withUnsafeBytes { raw -> Bool in
      var remaining = raw.count
      var pointer = raw.baseAddress!
      while remaining > 0 {
        if shouldStop { return false }
        let written: Int
        if isSocket {
          #if canImport(Darwin)
            written = Darwin.send(fileDescriptor, pointer, remaining, MSG_DONTWAIT)
          #else
            let flags =
              RemoteDaemons.isServing
              ? Int32(MSG_DONTWAIT | MSG_NOSIGNAL)
              : Int32(MSG_DONTWAIT)
            written = Glibc.send(fileDescriptor, pointer, remaining, flags)
          #endif
        } else {
          written = write(fileDescriptor, pointer, remaining)
        }
        if written > 0 {
          if let since = blockedSince {
            blockedSeconds += Date().timeIntervalSince(since)
            blockedSince = nil
          }
          remaining -= written
          pointer = pointer.advanced(by: written)
          continue
        }
        if written < 0 && errno == EINTR { continue }
        guard written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) else {
          lastErrno = written < 0 ? errno : 0
          return false
        }
        // The peer's buffer is full. Wait for room in slices, so a close is noticed
        // promptly even when the peer never reads again.
        if blockedSince == nil { blockedSince = Date() }
        var descriptor = pollfd(fd: fileDescriptor, events: Int16(POLLOUT), revents: 0)
        let ready = poll(&descriptor, 1, Self.writabilityPollMilliseconds)
        if !stallReported && blockedSoFar >= Self.stallThreshold {
          stallReported = true
          DaemonLog.shared.record(
            "write-stall",
            [
              ("conn", tag ?? "?"), ("fd", String(fileDescriptor)),
              ("bytes", String(data.count + FramedMessageIO.headerLength)),
              ("remaining", String(remaining)),
              ("blocked_ms", DaemonLog.milliseconds(blockedSoFar)),
            ])
        }
        if ready < 0 && errno != EINTR {
          lastErrno = errno
          return false
        }
        if ready > 0 && descriptor.revents & Int16(POLLERR | POLLHUP | POLLNVAL) != 0 {
          lastErrno = EPIPE
          return false
        }
      }
      return true
    }
  }
}

/// The POSIX `close(2)`, named so it cannot be confused with — or silently resolve to —
/// the `close()` members either type above declares.
private func posixClose(_ fileDescriptor: Int32) {
  #if canImport(Darwin)
    _ = Darwin.close(fileDescriptor)
  #else
    _ = Glibc.close(fileDescriptor)
  #endif
}

/// Every open client connection's outbound half, keyed by descriptor.
///
/// A registry rather than a channel handed around because the daemon writes to a client
/// from three places that know nothing of one another — `GraphStore` broadcasting,
/// `ProjectRegistry` answering, and the version-skew reply in `graphcoded`'s connection
/// loop — and all three hold only the descriptor.
public enum OutboundChannels {
  private static let lock = NSLock()
  nonisolated(unsafe) private static var channels: [Int32: OutboundChannel] = [:]
  nonisolated(unsafe) private static var channelsByID: [UUID: OutboundChannel] = [:]

  @discardableResult
  static func openChannel(
    connectionID: UUID,
    fileDescriptor: Int32,
    backlogBudget: Int? = nil,
    tag: String? = nil
  ) -> OutboundChannel {
    lock.lock()
    if let existing = channelsByID[connectionID], existing.isAlive,
      existing.fileDescriptor == fileDescriptor,
      existing.identity == FileIdentity(of: fileDescriptor)
    {
      lock.unlock()
      return existing
    }
    let previous = channelsByID[connectionID]
    let channel = OutboundChannel(
      fileDescriptor: fileDescriptor,
      backlogBudget: backlogBudget ?? OutboundChannel.maxBacklogBytes,
      tag: tag ?? connectionID.tag)
    channelsByID[connectionID] = channel
    lock.unlock()
    previous?.detach()
    return channel
  }

  public static func open(
    connectionID: UUID,
    fileDescriptor: Int32,
    backlogBudget: Int? = nil,
    tag: String? = nil
  ) {
    _ = openChannel(
      connectionID: connectionID,
      fileDescriptor: fileDescriptor,
      backlogBudget: backlogBudget,
      tag: tag)
  }

  @discardableResult
  public static func send(
    _ data: Data,
    toConnectionID connectionID: UUID,
    supersedingKey: String? = nil
  ) -> Bool {
    lock.lock()
    let channel = channelsByID[connectionID]
    lock.unlock()
    guard let channel else { return false }
    return channel.send(data, supersedingKey: supersedingKey)
  }

  @discardableResult
  static func unregister(connectionID: UUID) -> OutboundChannel? {
    lock.lock()
    let channel = channelsByID.removeValue(forKey: connectionID)
    lock.unlock()
    return channel
  }

  public static func shutdownAndDrain(connectionID: UUID) {
    guard let channel = unregister(connectionID: connectionID) else { return }
    channel.closeAndWait()
  }

  @discardableResult
  public static func close(connectionID: UUID) -> Bool {
    guard let channel = unregister(connectionID: connectionID) else { return false }
    channel.closeAndWait()
    channel.closeDescriptor()
    return true
  }

  /// Ensures the descriptor has a live channel — called wherever a connection is
  /// registered.
  ///
  /// Idempotent, because a connection is registered more than once on its way in: the
  /// daemon's registry records it, then each project's store records it again as the
  /// client joins. Replacing a live channel on the second call would throw away whatever
  /// the first had already queued, so an existing live one is kept.
  ///
  /// A *dead* channel is replaced. Descriptor numbers are recycled aggressively, so a
  /// channel whose write failed can outlive its connection and be inherited by the next
  /// one to be given that number — which would then find every send refused and be
  /// dropped as disconnected the moment it arrived.
  /// So is a live one whose number now names a different file: a descriptor closed
  /// with `close(2)` instead of `close` below leaves its channel behind, and the next
  /// socket given that number would otherwise inherit a writer built for whatever the
  /// number used to be — for a file, a blocking `write` that never reports a stall.
  /// `backlogBudget` is `nil` for the standard budget; tests inject a small one so the
  /// valve can be exercised without moving megabytes through a socket.
  public static func open(
    _ fileDescriptor: Int32, backlogBudget: Int? = nil, tag: String? = nil
  ) {
    _ = openChannel(fileDescriptor, backlogBudget: backlogBudget, tag: tag)
  }

  static func openChannel(
    _ fileDescriptor: Int32, backlogBudget: Int? = nil, tag: String? = nil
  ) -> OutboundChannel {
    lock.lock()
    let existing = channels[fileDescriptor]
    if let existing, existing.isAlive,
      existing.identity == FileIdentity(of: fileDescriptor)
    {
      lock.unlock()
      return existing
    }
    let channel = OutboundChannel(
      fileDescriptor: fileDescriptor,
      backlogBudget: backlogBudget ?? OutboundChannel.maxBacklogBytes, tag: tag)
    channels[fileDescriptor] = channel
    lock.unlock()
    // Detached rather than closed: the number belongs to the connection being opened
    // here, so shutting it down would tear that one down.
    existing?.detach()
    return channel
  }

  /// Queues a frame for a client without blocking. `supersedingKey` replaces an
  /// undelivered frame carrying the same key — see `OutboundChannel.send`.
  ///
  /// Returns `false` when the descriptor has no live channel — it was never registered,
  /// or its channel has failed. That is what tells a broadcaster to forget the
  /// connection: the same signal a failed write used to give synchronously, now arriving
  /// on the send after the failure rather than during it.
  ///
  /// An unregistered descriptor is refused rather than given a channel of its own.
  /// Creating one here looks like insurance against losing a frame, and is the opposite:
  /// descriptor numbers are recycled, so a send arriving after its connection closed
  /// would mint a channel on a number the kernel has already reassigned and hand the
  /// departed connection's frame to whoever holds it now. Registration is what makes a
  /// descriptor writable, and both `addConnection` paths open a channel as they register.
  @discardableResult
  public static func send(
    _ data: Data, to fileDescriptor: Int32, supersedingKey: String? = nil
  ) -> Bool {
    lock.lock()
    let channel = channels[fileDescriptor]
    lock.unlock()
    guard let channel else { return false }
    return channel.send(data, supersedingKey: supersedingKey)
  }

  /// Closes the connection's outbound half and releases its descriptor. Takes over the
  /// `close(2)` the connection loop used to perform itself, so the descriptor outlives
  /// any write still in flight on it.
  public static func close(_ fileDescriptor: Int32) {
    lock.lock()
    let channel = channels.removeValue(forKey: fileDescriptor)
    lock.unlock()
    // Only the registry's own channel owns a descriptor, so with no channel there is
    // nothing here to close. Closing anyway would shut a number this registry never had —
    // and by the second call that number belongs to somebody else.
    guard let channel else { return }
    // Stop the writer before closing, never after: the wait is what guarantees nothing is
    // inside a `write` on a descriptor number about to be handed to the next `accept`.
    channel.closeAndWait()
    channel.closeDescriptor()
  }

  /// For the connection that opened `channel`. Its number may have been closed since, and
  /// be registered by another connection by now.
  static func close(_ channel: OutboundChannel) {
    lock.lock()
    if channels[channel.fileDescriptor] === channel {
      channels.removeValue(forKey: channel.fileDescriptor)
    }
    lock.unlock()
    channel.closeAndWait()
    channel.closeDescriptor()
  }
}

/// Which open file a descriptor refers to — device, inode and type from `fstat`. A
/// descriptor number is reused; this is not, for as long as the file is open.
struct FileIdentity: Equatable {
  let device: UInt64
  let inode: UInt64
  let type: UInt32

  init?(of fileDescriptor: Int32) {
    var info = stat()
    guard fstat(fileDescriptor, &info) == 0 else { return nil }
    device = UInt64(truncatingIfNeeded: info.st_dev)
    inode = UInt64(truncatingIfNeeded: info.st_ino)
    type = UInt32(truncatingIfNeeded: info.st_mode) & UInt32(S_IFMT)
  }
}

#if canImport(Darwin) || canImport(Glibc)
  /// Unix-socket connection whose outbound channel is keyed by connection UUID and whose
  /// descriptor release can be deferred until the connection's reader loop has exited.
  public final class BufferedUnixSocketConnection: @unchecked Sendable, DaemonConnection {
    public let id: UUID
    public let endpoint: DaemonEndpoint
    private let fileDescriptor: Int32
    private let closesDescriptorOnClose: Bool
    private let channel: OutboundChannel?
    private let stateLock = NSLock()
    private var _isClosed = false
    private var isDescriptorClosed = false

    public var isFromApp: Bool {
      #if os(macOS)
        return PlanPeer.isApp(fileDescriptor)
      #else
        return false
      #endif
    }

    public init(
      id: UUID = UUID(),
      fileDescriptor: Int32,
      endpoint: DaemonEndpoint = .unixSocket(URL(fileURLWithPath: "")),
      backlogBudget: Int? = nil,
      closesDescriptorOnClose: Bool = true
    ) {
      self.id = id
      self.endpoint = endpoint
      self.fileDescriptor = fileDescriptor
      self.closesDescriptorOnClose = closesDescriptorOnClose
      if fileDescriptor >= 0 {
        self.channel = OutboundChannels.openChannel(
          connectionID: id,
          fileDescriptor: fileDescriptor,
          backlogBudget: backlogBudget,
          tag: id.tag)
      } else {
        self.channel = nil
      }
    }

    public var isClosed: Bool {
      stateLock.withLock { _isClosed }
    }

    /// `close` leaves the descriptor to the reader when `closesDescriptorOnClose` is false.
    /// What the client sent before it hung up is then still read; the shutdown ends the wait
    /// for more.
    private var isReadable: Bool {
      stateLock.withLock {
        fileDescriptor >= 0 && !isDescriptorClosed && !(_isClosed && closesDescriptorOnClose)
      }
    }

    public func receiveFrame() async throws -> Data {
      guard isReadable else { throw FramedMessageIO.IOError.connectionClosed }
      return try await FramedMessageIO.nextFrame(from: fileDescriptor)
    }

    /// Reads one frame. The wait for its first byte is unbounded unless
    /// `firstByteTimeout` is given; after that, any `stallTimeout` without progress ends
    /// it. Progress rather than a total, because a large frame over a slow link is healthy.
    public func receiveFrame(
      firstByteTimeout: TimeInterval?, stallTimeout: TimeInterval,
      onFirstByte: @escaping @Sendable () -> Void = {}
    ) async throws -> Data {
      try await ReaderThread.run {
        var header = try self.readBytes(1, timeout: firstByteTimeout)
        onFirstByte()
        header.append(
          try self.readBytes(DaemonFrameHeader.byteCount - 1, timeout: stallTimeout))
        let length = try DaemonFrameHeader.decodeLength(Array(header))
        guard length <= FramedMessageIO.legacyMaxPayloadBytes else {
          throw DaemonOversizedFrame(byteCount: length)
        }
        return try self.readBytes(length, timeout: stallTimeout)
      }
    }

    /// Reads past a payload without keeping it.
    public func discard(_ byteCount: Int, stallTimeout: TimeInterval) async throws {
      try await ReaderThread.run {
        var remaining = byteCount
        while remaining > 0 {
          remaining -= try self.readBytes(min(remaining, 65_536), timeout: stallTimeout).count
        }
      }
    }

    public func flush(timeout: TimeInterval) async {
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        DispatchQueue.global().async {
          self.channel?.flush(timeout: timeout)
          continuation.resume()
        }
      }
    }

    private func readBytes(_ count: Int, timeout: TimeInterval?) throws -> Data {
      guard count > 0 else { return Data() }
      var buffer = [UInt8](repeating: 0, count: count)
      var total = 0
      while total < count {
        guard isReadable else { throw FramedMessageIO.IOError.connectionClosed }
        if let timeout { try waitUntilReadable(timeout: timeout) }
        let result = buffer.withUnsafeMutableBytes { raw in
          read(fileDescriptor, raw.baseAddress!.advanced(by: total), count - total)
        }
        if result == 0 { throw FramedMessageIO.IOError.connectionClosed }
        if result < 0, errno == EINTR { continue }
        if result < 0 { throw FramedMessageIO.IOError.readFailed(errno: errno) }
        total += result
      }
      return Data(buffer)
    }

    private func waitUntilReadable(timeout: TimeInterval) throws {
      let deadline = Date().addingTimeInterval(timeout)
      while true {
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else { throw FramedMessageIO.IOError.readFailed(errno: ETIMEDOUT) }
        var descriptor = pollfd(fd: fileDescriptor, events: Int16(POLLIN), revents: 0)
        let ready = poll(&descriptor, 1, Int32(min(remaining, 3_600) * 1_000) + 1)
        if ready > 0 { return }
        if ready < 0, errno != EINTR { throw FramedMessageIO.IOError.readFailed(errno: errno) }
      }
    }

    public func sendFrame(_ data: Data) async throws {
      try await sendFrame(data, supersedingKey: nil)
    }

    public func sendFrame(_ data: Data, supersedingKey: String?) async throws {
      guard fileDescriptor >= 0 else { return }
      guard OutboundChannels.send(data, toConnectionID: id, supersedingKey: supersedingKey) else {
        throw FramedMessageIO.IOError.connectionClosed
      }
    }

    public func close() async throws {
      let shouldCloseDescriptor: Bool = stateLock.withLock {
        _isClosed = true
        return closesDescriptorOnClose
      }
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        DispatchQueue.global().async {
          self.shutdownAndDrainSync()
          if shouldCloseDescriptor {
            self.closeDescriptorOnly()
          }
          continuation.resume()
        }
      }
    }

    public func closeDescriptor() {
      stateLock.withLock { _isClosed = true }
      shutdownAndDrainSync()
      closeDescriptorOnly()
    }

    private func shutdownAndDrainSync() {
      _ = OutboundChannels.unregister(connectionID: id)
      channel?.closeAndWait()
    }

    private func closeDescriptorOnly() {
      let isFirst = stateLock.withLock {
        defer { isDescriptorClosed = true }
        return !isDescriptorClosed
      }
      if isFirst { channel?.closeDescriptor() }
    }
  }
#endif
