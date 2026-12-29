import Foundation

/// The app's line to one Nod loop on another machine: a connection to this Mac's own daemon,
/// which asks the host over the link it has.
///
/// One request at a time. A connection that fails is replaced for the next request.
public actor HostedNodLine {
  public enum Failure: Error, Equatable, Sendable {
    /// Nothing was done.
    case refused(String)
    /// The answer did not come. The host may have done it.
    case unanswered(String)
  }

  private let socket: URL
  private let projectPath: String
  private let nodeID: UUID
  private var connection: HostLinkConnection?
  private var tail: Task<Void, Never>?

  public init(projectPath: String, nodeID: UUID, socket: URL = DaemonSocketPath.url) {
    self.projectPath = projectPath
    self.nodeID = nodeID
    self.socket = socket
  }

  deinit { connection?.close() }

  public func ask(
    _ request: NodHostRequest, limit: Duration = .seconds(20)
  ) async throws -> NodHostAnswer {
    let before = tail
    let work = Task { () async throws -> NodHostAnswer in
      await before?.value
      return try await self.exchange(request, limit: limit)
    }
    tail = Task { _ = try? await work.value }
    return try await work.value
  }

  public func close() {
    connection?.close()
    connection = nil
  }

  private func exchange(
    _ request: NodHostRequest, limit: Duration
  ) async throws -> NodHostAnswer {
    let connection = try await connected()
    let id = UUID()
    let frame = try JSONEncoder().encode(
      DaemonWireEnvelope.request(
        id: id, command: .nod(projectPath: projectPath, nodeID: nodeID, request: request)))
    guard frame.count <= FramedMessageIO.v2MaxPayloadBytes else {
      throw Failure.refused("this is too large to send")
    }
    let answer = await withDeadline(limit) { () -> DaemonWireEnvelope? in
      connection.send(frame) { sent in if !sent { connection.close() } }
      while let data = try? await connection.receive() {
        guard let envelope = try? JSONDecoder().decode(DaemonWireEnvelope.self, from: data),
          envelope.requestID == id
        else { continue }
        return envelope
      }
      return nil
    }
    guard let answer, let answer else {
      close()
      throw Failure.unanswered("graphcode did not answer in time")
    }
    if case .nod(let told) = answer.event { return told }
    let reason = answer.error?.message ?? "graphcode answered in a way this app does not know"
    throw Failure.refused(reason)
  }

  private func connected() async throws -> HostLinkConnection {
    if let connection { return connection }
    guard let made = await HostLinkWire.meet(socket, from: "this Mac", limit: .seconds(5)) else {
      throw Failure.refused("graphcode's background service is not running")
    }
    connection = made
    return made
  }
}
