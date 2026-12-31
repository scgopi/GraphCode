import ComposableArchitecture
import Foundation

import Testing

/// Review probes for PR #291 — each one is a sequence the channel should survive.
@testable import GraphcodeKit

@Suite
struct OutboundChannelReviewTests {
  private func makeSocketPair() -> (daemon: Int32, client: Int32) {
    var descriptors: [Int32] = [0, 0]
    #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0)
    return (descriptors[0], descriptors[1])
  }

  private func frame(_ marker: String, bytes: Int = 200 * 1024) -> Data {
    Data((marker + ":" + String(repeating: "x", count: bytes)).utf8)
  }

  /// A sidebar connection is joined to every open project over one descriptor
  /// (`ProjectRegistry.joinSidebars`), and every store keys its snapshot "graphChanged".
  /// While the writer is parked on a frame the client has not drained, project B's
  /// snapshot displaces project A's — and the client stays stale on A until A changes
  /// again, which may be never.
  @Test
  func snapshotsFromDifferentProjectsMustNotSupersedeEachOther() async throws {
    let (daemon, client) = makeSocketPair()
    OutboundChannels.open(daemon)
    defer {
      OutboundChannels.close(daemon)
      close(client)
    }

    OutboundChannels.send(frame("parked"), to: daemon)

    let storeA = GraphStore(
      graph: LoopGraph(project: ProjectRef(path: "/tmp/review/a", name: "a")))
    let storeB = GraphStore(
      graph: LoopGraph(project: ProjectRef(path: "/tmp/review/b", name: "b")))
    let sidebar = UUID()
    // With the feature on, a descriptor gets a writer of its own beside the parked one.
    await RemoteDaemons.$servingOverride.withValue(false) {
      await storeA.addConnection(id: sidebar, fileDescriptor: daemon)
      await storeB.addConnection(id: sidebar, fileDescriptor: daemon)
    }
    let sentinel = frame("sentinel", bytes: 16)
    OutboundChannels.send(sentinel, to: daemon)

    var delivered: [String] = []
    while let data = try? FramedMessageIO.readFrame(from: client) {
      if data == sentinel { break }
      if let event = try? JSONDecoder().decode(DaemonEvent.self, from: data),
        case .graphChanged(let graph) = event
      {
        delivered.append(graph.project.path)
      }
    }
    #expect(
      delivered.contains("/tmp/review/a"),
      "project A's snapshot was superseded by project B's; delivered: \(delivered)")
    #expect(delivered.contains("/tmp/review/b"))
  }

  /// `send` opens a channel for a descriptor nobody registered. Descriptor numbers are
  /// recycled the moment they close, and a broadcaster still holding the old number —
  /// `GraphStore` forgets a connection only on its *next* refused send — writes into
  /// whichever connection owns that number now.
  @Test
  func aStaleSendMustNotBindAChannelToTheNextOwnerOfTheDescriptor() throws {
    let (old, oldPeer) = makeSocketPair()
    OutboundChannels.open(old)
    OutboundChannels.close(old)
    close(oldPeer)

    let (fresh, freshPeer) = makeSocketPair()
    if fresh != old {
      #expect(dup2(fresh, old) == old)
      close(fresh)
    }
    defer {
      OutboundChannels.close(old)
      close(freshPeer)
    }

    let stale = frame("from-a-connection-that-is-gone", bytes: 64)
    let intended = frame("meant-for-the-new-connection", bytes: 64)
    let accepted = OutboundChannels.send(stale, to: old)
    OutboundChannels.open(old)
    OutboundChannels.send(intended, to: old)

    #expect(!accepted, "a send to an unregistered descriptor was accepted")
    let first = try FramedMessageIO.readFrame(from: freshPeer)
    #expect(first == intended, "the new connection received a frame meant for the old one")
  }

  /// The valve counts the frame it just appended, so one snapshot larger than the budget
  /// trips it on a queue of one. Every client would then be dropped on the broadcast it
  /// joined for, and the daemon would have no client left it can serve.
  /// A descriptor closed behind the registry's back — `close(2)` rather than
  /// `OutboundChannels.close`, as tests over `/dev/null` do — left its channel live, and the
  /// next socket given that number inherited a channel built for a file: a plain blocking
  /// `write` that never names a stall. That was the flaky
  /// `DaemonDiagnosticsTests.aSlowSubscriberIsNamedByTheWriteThatWaitedOnIt`.
  @Test
  func aDescriptorReusedBehindTheRegistrysBackGetsAChannelOfItsOwn() async throws {
    let reused = open("/dev/null", O_WRONLY)
    OutboundChannels.open(reused)
    let (socket, peer) = makeSocketPair()
    // Set before the swap: a failing run must not end the test host on SIGPIPE.
    var on: Int32 = 1
    setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    var small: Int32 = 4096
    setsockopt(socket, SOL_SOCKET, SO_SNDBUF, &small, socklen_t(MemoryLayout<Int32>.size))
    // `dup2` closes the file and puts the socket on its number in one step, so nothing
    // running in parallel can take the number in between.
    #expect(dup2(socket, reused) == reused)
    close(socket)
    let stalls = LockIsolated(0)
    let tap = DaemonLog.shared.tap { line in
      if line.contains("event=write-stall"), line.contains(" fd=\(reused) ") {
        stalls.withValue { $0 += 1 }
      }
    }
    defer {
      DaemonLog.shared.untap(tap)
      close(peer)
      OutboundChannels.close(reused)
    }

    OutboundChannels.open(reused)
    OutboundChannels.send(frame("unread"), to: reused)
    let deadline = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < deadline, stalls.value == 0 {
      try await Task.sleep(for: .milliseconds(20))
    }

    #expect(stalls.value == 1)
  }

  @Test
  func aLateFrameNeverReachesTheNextOwnerOfTheDescriptor() async throws {
    let (old, oldPeer) = makeSocketPair()
    let connection = UUID()
    let channel = OutboundChannels.openChannel(connectionID: connection, fileDescriptor: old)
    defer { OutboundChannels.unregister(connectionID: connection)?.detach() }
    let (next, nextPeer) = makeSocketPair()
    // Takes the number over in one step, so that no test beside this one can get it.
    #expect(dup2(next, old) == old)
    close(next)
    defer { for descriptor in [old, oldPeer, nextPeer] { close(descriptor) } }

    #expect(OutboundChannels.send(frame("late", bytes: 16), toConnectionID: connection))

    #expect(await eventually { !channel.isAlive })
    var byte: UInt8 = 0
    #expect(recv(nextPeer, &byte, 1, MSG_DONTWAIT) == -1 && errno == EAGAIN)
  }

  enum Removal: CaseIterable { case byID, byDescriptor, drained, byConnection }

  @Test(arguments: Removal.allCases, [true, false])
  func removingAConnectionLeavesTheNextOwnerOfItsDescriptorAlone(
    removal: Removal, afterALateFrame: Bool
  ) async throws {
    let (old, oldPeer) = makeSocketPair()
    let connection = UUID()
    let channel: OutboundChannel?
    var buffered: BufferedUnixSocketConnection?
    switch removal {
    case .byID, .drained:
      channel = OutboundChannels.openChannel(connectionID: connection, fileDescriptor: old)
    case .byDescriptor: channel = OutboundChannels.openChannel(old)
    case .byConnection:
      channel = nil
      buffered = BufferedUnixSocketConnection(id: connection, fileDescriptor: old)
    }
    let (next, nextPeer) = makeSocketPair()
    #expect(dup2(next, old) == old)
    close(next)
    defer { for descriptor in [old, oldPeer, nextPeer] { close(descriptor) } }
    if afterALateFrame {
      let late = frame("late", bytes: 16)
      if removal == .byDescriptor {
        #expect(OutboundChannels.send(late, to: old))
      } else {
        #expect(OutboundChannels.send(late, toConnectionID: connection))
      }
      if let channel { #expect(await eventually { !channel.isAlive }) }
    }

    switch removal {
    case .byID: OutboundChannels.close(connectionID: connection)
    case .byDescriptor: OutboundChannels.close(old)
    case .drained: OutboundChannels.shutdownAndDrain(connectionID: connection)
    case .byConnection: buffered?.closeDescriptor()
    }

    #expect(fcntl(old, F_GETFD) != -1, "its number was closed")
    var byte: UInt8 = 0
    #expect(recv(nextPeer, &byte, 1, MSG_DONTWAIT) == -1 && errno == EAGAIN, "it was shut")
  }

  private func connection(on descriptor: Int32, byID: Bool) -> (UUID, any DaemonConnection) {
    let id = UUID()
    return byID
      ? (id, BufferedUnixSocketConnection(id: id, fileDescriptor: descriptor))
      : (id, UnixSocketConnection(id: id, fileDescriptor: descriptor, bufferedWrites: true))
  }

  @Test(arguments: [true, false])
  func aConnectionNeverClosesTheChannelThatTookItsDescriptorOver(byID: Bool) async throws {
    let (old, oldPeer) = makeSocketPair()
    let (_, gone) = connection(on: old, byID: byID)
    let (next, nextPeer) = makeSocketPair()
    #expect(dup2(next, old) == old)
    close(next)
    let stranger = OutboundChannels.openChannel(old)
    defer {
      OutboundChannels.close(old)
      for descriptor in [oldPeer, nextPeer] { close(descriptor) }
    }

    try await gone.close()

    #expect(stranger.isAlive)
    #expect(fcntl(old, F_GETFD) != -1, "its number was closed")
  }

  /// `/dev/null`, which looks the same to both owners.
  @Test(arguments: [true, false])
  func aConnectionFreesItsDescriptorOnce(byID: Bool) async throws {
    // A high number, so that no test beside this one gets it in between.
    let first = open("/dev/null", O_WRONLY)
    let number = fcntl(first, F_DUPFD, 200)
    close(first)
    try #require(number >= 200)
    let (id, held) = connection(on: number, byID: byID)
    if byID { OutboundChannels.close(connectionID: id) } else { OutboundChannels.close(number) }
    #expect(fcntl(number, F_GETFD) == -1)
    let next = open("/dev/null", O_WRONLY)
    #expect(dup2(next, number) == number)
    close(next)
    defer { close(number) }

    try await held.close()

    #expect(fcntl(number, F_GETFD) != -1, "its number was closed a second time")
  }

  @Test
  func oneFrameLargerThanTheBudgetIsNotABacklog() throws {
    let (daemon, client) = makeSocketPair()
    let budget = 1024
    OutboundChannels.open(daemon, backlogBudget: budget)
    defer {
      OutboundChannels.close(daemon)
      close(client)
    }

    let snapshot = frame("one-big-snapshot", bytes: budget + 1)
    OutboundChannels.send(snapshot, to: daemon)

    let received = try FramedMessageIO.readFrame(from: client)
    #expect(received == snapshot)
  }

  /// Close racing sends from several threads, with the freed number recycled straight
  /// into the next pair, over and over. Anything wrong in the close/shutdown ordering —
  /// a `closeAndWait` that never returns, a write on a number that already belongs to
  /// the next connection, a use of a closed descriptor — shows up as a hang or a crash.
  @Test
  func concurrentSendsAndClosesWithRecycledDescriptorsNeverHang() {
    let started = Date()
    for round in 0..<150 {
      let (daemon, client) = makeSocketPair()
      OutboundChannels.open(daemon)
      let senders = DispatchGroup()
      for lane in 0..<4 {
        DispatchQueue.global().async(group: senders) {
          for index in 0..<8 {
            OutboundChannels.send(
              self.frame("r\(round)-l\(lane)-\(index)", bytes: 64 * 1024), to: daemon,
              supersedingKey: index % 2 == 0 ? "graphChanged" : nil)
          }
        }
      }
      if round % 3 == 0 { _ = try? FramedMessageIO.readFrame(from: client) }
      OutboundChannels.close(daemon)
      senders.wait()
      close(client)
    }
    let elapsed = Date().timeIntervalSince(started)
    #expect(elapsed < 20, "150 rounds of open/send/close took \(elapsed)s")
  }

  /// The writer now hands the kernel whatever it will take per call and resumes from
  /// where it stopped. Every partial write must resume at the right byte and nothing may
  /// be sent twice: a peer that drains in small gulps, with a receive buffer far smaller
  /// than any frame, must reassemble every frame intact and in order.
  @Test
  func partialWritesResumeWithoutTruncatingOrDuplicating() throws {
    let (daemon, client) = makeSocketPair()
    var tiny: Int32 = 2048
    setsockopt(client, SOL_SOCKET, SO_RCVBUF, &tiny, socklen_t(MemoryLayout<Int32>.size))
    setsockopt(daemon, SOL_SOCKET, SO_SNDBUF, &tiny, socklen_t(MemoryLayout<Int32>.size))
    OutboundChannels.open(daemon)
    defer {
      OutboundChannels.close(daemon)
      close(client)
    }

    let sizes = [1, 3, 2047, 2048, 2049, 4095, 8191, 8192, 100_000, 7, 65_537, 300_000, 2]
    let sent = sizes.enumerated().map { index, size in
      Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &+ index) })
    }
    for frame in sent { OutboundChannels.send(frame, to: daemon) }

    var received: [Data] = []
    for _ in sent {
      received.append(try FramedMessageIO.readFrame(from: client))
      usleep(2_000)
    }
    #expect(received == sent)
  }

  /// A close landing mid-frame may truncate that frame, but the peer must then see the
  /// connection end — never a truncated frame followed by more bytes it could mistake for
  /// the next frame's header.
  @Test
  func aCloseMidFrameEndsTheStreamRatherThanCorruptingIt() {
    let (daemon, client) = makeSocketPair()
    OutboundChannels.open(daemon)
    OutboundChannels.send(frame("in-flight"), to: daemon)
    OutboundChannels.send(frame("queued-behind"), to: daemon)
    usleep(20_000)
    OutboundChannels.close(daemon)
    defer { close(client) }

    var complete: [Data] = []
    var ended = false
    while true {
      do {
        complete.append(try FramedMessageIO.readFrame(from: client))
      } catch {
        ended = true
        break
      }
    }
    #expect(ended)
    #expect(complete.allSatisfy { $0 == frame("in-flight") || $0 == frame("queued-behind") })
  }

  /// The peer vanishes while the writer is parked waiting for room. The channel must
  /// notice on its own — `poll` reporting the hang-up or the next `send` failing — and
  /// report the connection dead to the next broadcaster, without anyone closing it.
  @Test
  func aPeerThatVanishesWhileTheWriterIsParkedIsNoticedWithoutAClose() {
    let (daemon, client) = makeSocketPair()
    OutboundChannels.open(daemon)
    defer { OutboundChannels.close(daemon) }

    for index in 0..<4 { OutboundChannels.send(frame("parked-\(index)"), to: daemon) }
    usleep(20_000)
    close(client)

    let deadline = Date().addingTimeInterval(2)
    var refused = false
    while Date() < deadline && !refused {
      refused = !OutboundChannels.send(frame("after", bytes: 16), to: daemon)
      usleep(10_000)
    }
    #expect(refused, "the channel never noticed its peer had gone")
  }
}
