import Foundation

/// On a host: carries saved commands to the Mac's daemon through `hub.sock`, one at a time.
///
/// It connects when there is something to send and hangs up soon after, because a daemon
/// with a client attached polls every loop for it.
actor HubRelay {
  static let peer = "the Mac"

  struct Timing: Sendable {
    var hello: Duration = .seconds(5)
    var answer: Duration = .seconds(30)
    var idle: Duration = .seconds(2)
  }

  private let socket: URL
  private let timing: Timing
  private let clientID = UUID()
  private var connection: HostLinkConnection?
  private var hangUp: Task<Void, Never>?

  init(socket: URL, timing: Timing = Timing()) {
    self.socket = socket
    self.timing = timing
  }

  /// `.unreachable` whenever there is no answer: that ends the pass, and the id makes a
  /// second delivery harmless.
  func relay(_ command: RelayedCommand) async -> RelaySender.Transmitted {
    var waitsFor: String?
    let reply = await relay(command, waitsFor: &waitsFor)
    return .init(reply: reply, waitsFor: waitsFor)
  }

  private func relay(_ command: RelayedCommand, waitsFor: inout String?) async -> RelayReply {
    hangUp?.cancel()
    defer { hangUpWhenIdle() }
    let id = UUID()
    guard
      let frame = try? JSONEncoder().encode(
        DaemonWireEnvelope.request(id: id, command: .relayedCommand(command)))
    else { return .refused("this cannot be sent to \(Self.peer)") }
    guard frame.count <= FramedMessageIO.v2MaxPayloadBytes else {
      return .refused("this is too large to send to \(Self.peer)")
    }
    let connection: HostLinkConnection
    switch await connected() {
    case .success(let ready): connection = ready
    case .failure(let refusal):
      DaemonLog.shared.record("hub-relay", [("refused", refusal.reason)])
      return .unreachable
    }
    let answer = await withDeadline(timing.answer) { () -> Result<DaemonEvent?, any Error>? in
      connection.send(frame) { sent in if !sent { connection.close() } }
      while let data = try? await connection.receive() {
        guard let envelope = try? JSONDecoder().decode(DaemonWireEnvelope.self, from: data),
          let answer = HostLinkWire.answer(in: envelope, from: Self.peer), answer.id == id
        else { continue }
        return answer.result
      }
      return nil
    }
    switch answer ?? nil {
    case .success(let event):
      if case .graphChanged(let graph)? = event {
        waitsFor = graph.waitsForHost.map(HostLinkWire.printable)
      }
      return .applied
    case .failure(let error): return HostLinkWire.relayReply(for: error) ?? .unreachable
    case nil:
      close()
      return .unreachable
    }
  }

  private struct Refusal: Error {
    let reason: String
  }

  private func connected() async -> Result<HostLinkConnection, Refusal> {
    if let connection { return .success(connection) }
    let (socket, clientID) = (socket, clientID)
    let dialed = await withDeadline(timing.hello) { try? HostLinkConnection(socket: socket) }
    guard let fresh = dialed ?? nil else {
      return .failure(Refusal(reason: "\(Self.peer) is not connected"))
    }
    let hello = await withDeadline(timing.hello) {
      (try? await HostLinkWire.greet(fresh, clientID: clientID)) ?? nil
    }
    guard let hello = hello ?? nil else {
      fresh.close()
      return .failure(Refusal(reason: "graphcoded on \(Self.peer) did not answer"))
    }
    if let objection = HostLinkWire.objection(to: hello, from: Self.peer) {
      fresh.close()
      return .failure(Refusal(reason: objection))
    }
    connection = fresh
    return .success(fresh)
  }

  private func hangUpWhenIdle() {
    hangUp?.cancel()
    hangUp = Task { [weak self, timing] in
      guard (try? await Task.sleep(for: timing.idle)) != nil else { return }
      await self?.close()
    }
  }

  private func close() {
    connection?.close()
    connection = nil
  }
}
