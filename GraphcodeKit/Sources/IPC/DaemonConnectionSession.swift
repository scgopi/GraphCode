import Foundation

/// A frame whose header declared more than any reader accepts. Its payload is still
/// unread, so the stream is only usable again once that many bytes are discarded.
public struct DaemonOversizedFrame: Error, Equatable, Sendable {
  public let byteCount: Int

  public init(byteCount: Int) {
    self.byteCount = byteCount
  }
}

/// One client connection from its first frame to its last: which protocol it speaks,
/// replay, and answering each command. Both daemons run this one state machine, so the
/// named pipe and the Unix socket cannot drift apart; `Policy` holds what differs.
public struct DaemonConnectionSession: Sendable {
  public struct Policy: Sendable {
    /// The v1 reply to a frame that does not decode, after which the connection carries
    /// on. `nil` describes the decoding error, and closes on a bad first frame.
    public var legacyDecodeFailureMessage: String?
    /// Announced in the hello response; `nil` leaves the field out.
    public var capabilities: [String]?
    /// The version of GraphCode, announced beside them; `nil` leaves the field out.
    public var software: String?
    /// Answer a frame over the v2 limit, in either direction, with an error and carry on.
    public var reportsOversizedFrames: Bool
    public var reportsTransportFailures: Bool

    public init(
      legacyDecodeFailureMessage: String?, capabilities: [String]?,
      reportsOversizedFrames: Bool, reportsTransportFailures: Bool
    ) {
      self.legacyDecodeFailureMessage = legacyDecodeFailureMessage
      self.capabilities = capabilities
      self.reportsOversizedFrames = reportsOversizedFrames
      self.reportsTransportFailures = reportsTransportFailures
    }

    public static let windows = Policy(
      legacyDecodeFailureMessage: nil, capabilities: nil,
      reportsOversizedFrames: false, reportsTransportFailures: true)

    public static let unix = Policy(
      legacyDecodeFailureMessage: DaemonWireProtocol.unrecognizedCommandMessage,
      capabilities: [
        ClientCapability.relayV1.rawValue, ClientCapability.settingsV1.rawValue,
        ClientCapability.templatesV1.rawValue,
      ],
      reportsOversizedFrames: true, reportsTransportFailures: false)

    /// For a daemon that owns projects for a Mac.
    public var forHost: Policy {
      var copy = self
      copy.capabilities =
        (copy.capabilities ?? []) + [
          ClientCapability.nodV1.rawValue, ClientCapability.nodChatV1.rawValue,
          ClientCapability.nodModelsV1.rawValue,
        ]
      return copy
    }
  }

  /// How frames are read. Writes go through the connection itself.
  public struct Reader: Sendable {
    public var firstFrame: @Sendable () async throws -> Data
    public var nextFrame: @Sendable () async throws -> Data
    public var discard: @Sendable (Int) async throws -> Void
    public var isTimeout: @Sendable (any Error) -> Bool

    public init(
      firstFrame: @escaping @Sendable () async throws -> Data,
      nextFrame: @escaping @Sendable () async throws -> Data,
      discard: @escaping @Sendable (Int) async throws -> Void = {
        throw DaemonOversizedFrame(byteCount: $0)
      },
      isTimeout: @escaping @Sendable (any Error) -> Bool
    ) {
      self.firstFrame = firstFrame
      self.nextFrame = nextFrame
      self.discard = discard
      self.isTimeout = isTimeout
    }
  }

  /// One received frame, for the daemon's request log. `command` is `nil` when it did not
  /// decode.
  public struct Receipt: Sendable {
    public let command: DaemonCommand?
    public let byteCount: Int
    public let received: Date
    public let decoded: Date
  }

  public typealias Handling =
    @Sendable (Receipt, @Sendable () async throws -> Void) async throws -> Void

  public enum Outcome: Equatable, Sendable {
    /// The client left, or a registered connection failed. The registry owns the channel.
    case ended
    /// Never registered: the caller still owns the connection, and an error frame may be
    /// waiting to be written.
    case refused
  }

  private let connection: any DaemonConnection
  private let registry: ProjectRegistry
  private let replayStore: DaemonReplayStore
  private let policy: Policy
  private let reader: Reader
  private let handling: Handling

  public init(
    connection: any DaemonConnection,
    registry: ProjectRegistry,
    replayStore: DaemonReplayStore,
    policy: Policy,
    reader: Reader,
    handling: @escaping Handling = { _, operation in try await operation() }
  ) {
    self.connection = connection
    self.registry = registry
    self.replayStore = replayStore
    self.policy = policy
    self.reader = reader
    self.handling = handling
  }

  /// Returns once the connection is finished with. The caller removes it from the
  /// registry. `onHandshake` runs once the client is registered.
  public func run(onHandshake: @Sendable () -> Void = {}) async -> Outcome {
    var channel: DaemonConnectionChannel?
    var initialFrameData: Data?
    do {
      let firstData = try await readFirstFrame()
      initialFrameData = firstData
      let received = Date()
      switch try decodeFirstFrame(firstData) {
      case .command(let command):
        let v1Channel = makeChannel(mode: .v1)
        channel = v1Channel
        await registry.addConnection(id: connection.id, channel: v1Channel)
        onHandshake()
        try await answerV1(
          command, data: firstData, received: received, on: v1Channel)

      case .hello(let hello):
        guard let v2Channel = try await negotiate(hello, assign: { channel = $0 }) else {
          return .refused
        }
        onHandshake()
        try await resume(hello, on: v2Channel)
      }

      guard let channel else { return .refused }
      while true {
        try await serveNextFrame(on: channel)
      }
    } catch  where reader.isTimeout(error) {
      try? await connection.close()
    } catch {
      if let channel {
        if policy.reportsTransportFailures {
          try? await channel.sendError(code: .transportFailure, message: "\(error)")
        }
      } else if let initialFrameData,
        let errorFrame = try? DaemonWireProtocol.initialErrorFrame(
          for: initialFrameData, message: "\(error)")
      {
        try? await connection.sendFrame(errorFrame)
      }
    }
    return channel == nil ? .refused : .ended
  }

  // MARK: - Handshake

  private enum FirstFrame {
    /// `nil` for a v1 frame that did not decode, when the policy answers and carries on.
    case command(DaemonCommand?)
    case hello(DaemonWireEnvelope)
  }

  /// A frame too large to be a hello is answered, and the client may try again.
  private func readFirstFrame() async throws -> Data {
    while true {
      let data = try await reader.firstFrame()
      guard policy.reportsOversizedFrames, data.count > FramedMessageIO.v2MaxPayloadBytes,
        DaemonWireProtocol.isV2ShapedFrame(data)
      else { return data }
      try await connection.sendFrame(
        JSONEncoder().encode(oversizedError(byteCount: data.count, data: data)))
    }
  }

  private func decodeFirstFrame(_ data: Data) throws -> FirstFrame {
    if policy.legacyDecodeFailureMessage != nil, !DaemonWireProtocol.isV2ShapedFrame(data) {
      return .command(try? JSONDecoder().decode(DaemonCommand.self, from: data))
    }
    switch try DaemonWireProtocol.decodeClientFrame(data) {
    case .v1(let command): return .command(command)
    case .v2(let hello): return .hello(hello)
    }
  }

  private func negotiate(
    _ hello: DaemonWireEnvelope, assign: (DaemonConnectionChannel) -> Void
  ) async throws -> DaemonConnectionChannel? {
    guard hello.kind == .hello else {
      try await connection.sendFrame(
        JSONEncoder().encode(
          DaemonWireEnvelope.error(
            id: nil, code: DaemonWireErrorCode.expectedHello.rawValue,
            message: "the first v2 frame must be hello")))
      return nil
    }
    let selectedVersion: Int
    do {
      selectedVersion = try DaemonWireProtocol.negotiatedVersion(for: hello)
    } catch DaemonWireProtocol.NegotiationError.noSupportedVersion {
      try await connection.sendFrame(
        JSONEncoder().encode(
          DaemonWireEnvelope.error(
            id: nil, code: DaemonWireErrorCode.unsupportedVersion.rawValue,
            message: "no mutually supported daemon protocol version")))
      return nil
    }
    let channel = makeChannel(
      mode: selectedVersion == 2 ? .v2(version: 2) : .v1,
      clientID: hello.clientID ?? connection.id,
      subscription: hello.subscription)
    assign(channel)
    await registry.addConnection(id: connection.id, channel: channel)
    try await channel.sendHelloResponse(
      selectedVersion: selectedVersion, capabilities: policy.capabilities,
      software: policy.software)
    return channel
  }

  private func makeChannel(
    mode: DaemonProtocolMode, clientID: UUID? = nil, subscription: DaemonWireSubscription? = nil
  ) -> DaemonConnectionChannel {
    DaemonConnectionChannel(
      connection: connection, mode: mode, clientID: clientID, subscription: subscription,
      replayStore: replayStore, reportsOversizedFrames: policy.reportsOversizedFrames)
  }

  private func resume(
    _ hello: DaemonWireEnvelope, on channel: DaemonConnectionChannel
  ) async throws {
    guard case .v2 = channel.mode, let resumeFrom = hello.resumeFrom else { return }
    do {
      try await channel.replay(after: resumeFrom)
    } catch DaemonConnectionChannelError.replayUnavailable {
      try await channel.sendError(
        code: .replayUnavailable, message: "requested replay history is unavailable")
    } catch DaemonConnectionChannelError.cursorOutsideWindow {
      try await channel.sendError(
        code: .cursorOutsideWindow,
        message: "requested cursor is beyond the retained event history")
    }
  }

  // MARK: - Requests

  private func serveNextFrame(on channel: DaemonConnectionChannel) async throws {
    let data: Data
    do {
      data = try await reader.nextFrame()
    } catch let oversized as DaemonOversizedFrame {
      guard policy.reportsOversizedFrames, case .v2 = channel.mode else { throw oversized }
      try await reader.discard(oversized.byteCount)
      try await sendOversizedError(byteCount: oversized.byteCount, data: nil, on: channel)
      return
    }
    let received = Date()
    if channel.mode == .v1, policy.legacyDecodeFailureMessage != nil {
      try await answerV1(
        try? JSONDecoder().decode(DaemonCommand.self, from: data),
        data: data, received: received, on: channel)
      return
    }
    if policy.reportsOversizedFrames, data.count > FramedMessageIO.v2MaxPayloadBytes {
      try await sendOversizedError(byteCount: data.count, data: data, on: channel)
      return
    }
    do {
      switch try DaemonWireProtocol.decodeClientFrame(data) {
      case .v1(let command):
        guard channel.mode == .v1 else {
          try await channel.sendError(
            code: .malformedEnvelope, message: "v2 connections must send request envelopes")
          return
        }
        try await answerV1(command, data: data, received: received, on: channel)

      case .v2(let request):
        guard case .v2 = channel.mode, request.kind == .request,
          let requestID = request.requestID, let command = request.command
        else {
          try await channel.sendError(
            requestID: DaemonWireProtocol.requestIDIfPresent(in: data),
            code: .malformedEnvelope,
            message: "expected a v2 request envelope")
          return
        }
        let receipt = Receipt(
          command: command, byteCount: data.count, received: received, decoded: Date())
        try await handling(receipt) {
          try await answerV2(command, requestID: requestID, on: channel)
        }
      }
    } catch {
      try await channel.sendError(
        requestID: DaemonWireProtocol.requestIDIfPresent(in: data),
        code: .malformedEnvelope,
        message: "\(error)")
      if channel.mode == .v1 {
        await registry.refuse(CommandFrame.replyID(in: data), "\(error)", to: connection.id)
      }
    }
  }

  private func answerV1(
    _ command: DaemonCommand?, data: Data, received: Date, on channel: DaemonConnectionChannel
  ) async throws {
    let receipt = Receipt(
      command: command, byteCount: data.count, received: received, decoded: Date())
    try await handling(receipt) {
      let replyID = CommandFrame.replyID(in: data)
      if let command {
        await registry.handle(command, connectionID: connection.id, replyID: replyID)
      } else if let message = policy.legacyDecodeFailureMessage {
        // Version skew, not a dead socket: a newer client sent a command this daemon
        // predates. It still understands the others, so it answers and stays connected.
        try await channel.sendError(message: message)
        await registry.refuse(replyID, message, to: connection.id)
      }
    }
  }

  private func answerV2(
    _ command: DaemonCommand, requestID: UUID, on channel: DaemonConnectionChannel
  ) async throws {
    guard let result = await registry.apply(command, connectionID: connection.id) else {
      try await channel.sendError(
        requestID: requestID, code: .connectionClosed,
        message: "connection is no longer registered")
      return
    }
    if let error = result.error {
      try await channel.sendError(requestID: requestID, code: result.errorCode, message: error)
    } else if let response = result.response {
      try await channel.sendResponse(requestID: requestID, event: response)
    } else if result.succeeded {
      try await channel.sendSuccess(requestID: requestID)
    } else {
      try await channel.sendError(
        requestID: requestID, code: .requestFailed, message: "request could not be applied")
    }
  }

  // MARK: - Oversized frames

  private func oversizedError(byteCount: Int, data: Data?) -> DaemonWireEnvelope {
    .error(
      id: data.flatMap(DaemonWireProtocol.requestIDIfPresent),
      code: DaemonWireErrorCode.payloadTooLarge.rawValue,
      message: "a frame of \(byteCount) bytes is over the "
        + "\(FramedMessageIO.v2MaxPayloadBytes)-byte protocol v2 limit and was not applied")
  }

  private func sendOversizedError(
    byteCount: Int, data: Data?, on channel: DaemonConnectionChannel
  ) async throws {
    let error = oversizedError(byteCount: byteCount, data: data)
    try await channel.sendError(
      requestID: error.requestID, code: .payloadTooLarge, message: error.error?.message ?? "")
  }
}
