import Foundation

/// What both ends of the link between a Mac and a host say as protocol v2 clients: the
/// Mac's `HostLink`, and a host's `HubRelay` through `hub.sock`. `peer` is the other
/// machine, in words for a person.
enum HostLinkWire {
  static let framesBeforeHello = 64

  /// `nil` when the other side closed the connection without a word.
  static func greet(_ connection: HostLinkConnection, clientID: UUID) async throws -> Data? {
    let hello = try JSONEncoder().encode(
      DaemonWireEnvelope.hello(supportedVersions: [2], clientID: clientID))
    connection.send(hello) { _ in }
    // The daemon registers a client before it answers, so a broadcast can come first.
    for _ in 0..<framesBeforeHello {
      guard let data = try? await connection.receive() else { return nil }
      let envelope = try? JSONDecoder().decode(DaemonWireEnvelope.self, from: data)
      if envelope?.kind != .event { return data }
    }
    return nil
  }

  /// A connection of its own to the daemon behind `socket`, or `nil` when that did not say
  /// hello in time.
  static func meet(
    _ socket: URL, from peer: String, limit: Duration
  ) async -> HostLinkConnection? {
    let deadline = ContinuousClock.now + limit
    guard
      let dialed = await withDeadline(limit, { try? HostLinkConnection(socket: socket) }),
      let connection = dialed
    else { return nil }
    let hello = await withDeadline(max(deadline - .now, .zero)) {
      (try? await greet(connection, clientID: UUID())) ?? nil
    }
    guard let hello, let hello, objection(to: hello, from: peer) == nil else {
      connection.close()
      return nil
    }
    return connection
  }

  /// Why the daemon behind this answer cannot be used, or `nil` when it can.
  static func objection(to hello: Data, from peer: String) -> String? {
    guard let envelope = try? JSONDecoder().decode(DaemonWireEnvelope.self, from: hello),
      (try? envelope.validated()) != nil
    else { return "graphcode on \(peer) is too old, or has remote daemons turned off" }
    if envelope.kind == .error {
      return
        "graphcoded on \(peer) refused the connection: \(printable(envelope.error?.message))"
    }
    guard envelope.kind == .hello, envelope.selectedVersion == 2 else {
      return "graphcoded on \(peer) answered in a way graphcode does not know"
    }
    guard envelope.capabilities?.contains(ClientCapability.relayV1.rawValue) == true else {
      return "graphcode on \(peer) cannot carry messages between machines yet"
    }
    return nil
  }

  static func capabilities(in hello: Data) -> Set<String> {
    let envelope = try? JSONDecoder().decode(DaemonWireEnvelope.self, from: hello)
    return Set(envelope?.capabilities ?? [])
  }

  static func version(in hello: Data) -> String? {
    DaemonIdentity.readable(
      (try? JSONDecoder().decode(DaemonWireEnvelope.self, from: hello))?.software?.version)
  }

  static func isTooLarge(_ envelope: DaemonWireEnvelope) -> Bool {
    envelope.error?.code == DaemonWireErrorCode.payloadTooLarge.rawValue
  }

  /// The answer an envelope carries to a request, or `nil` when it carries none.
  static func answer(
    in envelope: DaemonWireEnvelope, from peer: String
  ) -> (id: UUID, result: Result<DaemonEvent?, any Error>)? {
    guard let id = envelope.requestID else { return nil }
    switch envelope.kind {
    case .response: return (id, .success(envelope.event))
    case .error:
      let reason =
        isTooLarge(envelope)
        ? "the answer is over the 1 MiB limit for one message from \(peer)"
        : printable(envelope.error?.message)
      let isFinal = envelope.error?.code == DaemonWireErrorCode.relayRefused.rawValue
      return (
        id,
        .failure(
          isFinal ? HostLink.LinkError.refusedForGood(reason) : HostLink.LinkError.refused(reason))
      )
    case .event, .hello, .request: return nil
    }
  }

  /// Only `relayRefused`, or a command too large to ever send, is `refused`: that deletes a
  /// saved command. Any other error may pass.
  static func relayReply(for error: any Error) -> RelayReply? {
    switch error as? HostLink.LinkError {
    case .refusedForGood(let reason): return .refused(reason)
    case .outcomeUnknown, .timedOut: return .unreachable
    case .offline(let reason), .refused(let reason): return .retryLater(reason)
    case nil: return nil
    }
  }

  /// Text from another machine, fit for one line.
  static func printable(_ text: String?) -> String {
    let scalars = (text ?? "").unicodeScalars.filter {
      !CharacterSet.controlCharacters.contains($0)
    }
    return String(String.UnicodeScalarView(scalars.prefix(500)))
  }
}

extension HostLinkConnection {
  /// Whether an answer to `command` came, whatever it says, before the connection ended or the
  /// task was cancelled. Closes the connection.
  func answers(_ command: DaemonCommand) async -> Bool {
    defer { close() }
    let id = UUID()
    guard
      let frame = try? JSONEncoder().encode(DaemonWireEnvelope.request(id: id, command: command))
    else { return false }
    return await withTaskCancellationHandler {
      send(frame) { sent in if !sent { self.close() } }
      while let data = try? await receive() {
        let envelope = try? JSONDecoder().decode(DaemonWireEnvelope.self, from: data)
        if envelope?.requestID == id { return true }
      }
      return false
    } onCancel: {
      close()
    }
  }
}
