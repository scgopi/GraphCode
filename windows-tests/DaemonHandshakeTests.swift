import XCTest

@testable import GraphcodeKit

/// The named-pipe daemon's half of the shared `DaemonConnectionSession`, frame for frame:
/// these transcripts were recorded from the handler it had before the Unix daemon shared it.
final class DaemonHandshakeTests: XCTestCase {
  func testHelloIsUnchangedAndListsNoCapabilities() async throws {
    let transcript = try await transcript(of: [HandshakeScript.hello])
    XCTAssertEqual(
      transcript,
      [
        #"{"kind":"hello","selectedVersion":2,"supportedVersions":[1,2],"version":2}"#,
        HandshakeScript.transportFailure,
      ])
  }

  func testRequestsAreAnsweredByID() async throws {
    let transcript = try await transcript(of: [
      HandshakeScript.hello,
      HandshakeScript.request(#"{"listRecentProjects":{}}"#),
      HandshakeScript.request(#"{"announce":{"capabilities":["x"]}}"#),
      HandshakeScript.request(#"{"readProjectGraph":{"path":"relative"}}"#),
      #"{"listRecentProjects":{}}"#,
    ])
    let id = HandshakeScript.requestID
    XCTAssertEqual(
      Array(transcript.dropFirst()),
      [
        #"{"event":{"recentProjectsListed":{"_0":[]}},"kind":"response","requestID":"\#(id)","version":2}"#,
        #"{"kind":"response","requestID":"\#(id)","success":true,"version":2}"#,
        #"{"error":{"code":"requestFailed","message":"relative isn't a local project path."},"kind":"error","requestID":"\#(id)","version":2}"#,
        #"{"error":{"code":"malformedEnvelope","message":"v2 connections must send request envelopes"},"kind":"error","version":2}"#,
        HandshakeScript.transportFailure,
      ])
  }

  func testAFirstFrameThatIsNotHelloIsRefused() async throws {
    let transcript = try await transcript(of: [
      HandshakeScript.request(#"{"listRecentProjects":{}}"#)
    ])
    XCTAssertEqual(
      transcript,
      [
        #"{"error":{"code":"expectedHello","message":"the first v2 frame must be hello"},"kind":"error","version":2}"#
      ])
  }

  func testNoCommonVersionIsRefused() async throws {
    let transcript = try await transcript(of: [
      #"{"version":2,"kind":"hello","supportedVersions":[9]}"#
    ])
    XCTAssertEqual(
      transcript,
      [
        #"{"error":{"code":"unsupportedVersion","message":"no mutually supported daemon protocol version"},"kind":"error","version":2}"#
      ])
  }

  func testAnUnknownResumePointIsReportedAfterHello() async throws {
    let transcript = try await transcript(of: [
      #"{"version":2,"kind":"hello","supportedVersions":[2],"resumeFrom":40}"#
    ])
    XCTAssertEqual(
      Array(transcript.dropFirst()),
      [
        #"{"error":{"code":"cursorOutsideWindow","message":"requested cursor is beyond the retained event history"},"kind":"error","version":2}"#,
        HandshakeScript.transportFailure,
      ])
  }

  func testAV1ClientIsAnsweredInV1() async throws {
    let transcript = try await transcript(of: [
      #"{"listRecentProjects":{}}"#, HandshakeScript.hello,
    ])
    XCTAssertEqual(
      transcript,
      [
        #"{"recentProjectsListed":{"_0":[]}}"#,
        #"{"errorOccurred":{"_0":"expected a v2 request envelope"}}"#,
        #"{"errorOccurred":{"_0":"closed"}}"#,
      ])
  }

  func testATimedOutFirstFrameIsClosedWithoutAReply() async throws {
    let connection = ScriptedConnection(["timeout"])
    let transcript = try await HandshakeScript.run(connection)
    XCTAssertEqual(transcript, [])
    let closes = await connection.closes
    XCTAssertGreaterThan(closes, 0)
  }

  private func transcript(of frames: [String]) async throws -> [String] {
    try await HandshakeScript.run(ScriptedConnection(frames))
  }
}

enum HandshakeScript {
  static let requestID = "11111111-2222-3333-4444-555555555555"
  static let hello = #"{"version":2,"kind":"hello","supportedVersions":[1,2]}"#
  static let transportFailure =
    #"{"error":{"code":"transportFailure","message":"closed"},"kind":"error","version":2}"#

  static func request(_ command: String) -> String {
    #"{"version":2,"kind":"request","requestID":"\#(requestID)","command":\#(command)}"#
  }

  static func run(_ connection: ScriptedConnection) async throws -> [String] {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("handshake-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let replayStore = DaemonReplayStore()
    let registry = ProjectRegistry(
      persistenceDirectory: root, replayStore: replayStore, readPresence: nil,
      enumerateQuickChatSessions: { [] })
    let outcome = await DaemonConnectionSession(
      connection: connection, registry: registry, replayStore: replayStore, policy: .windows,
      reader: DaemonConnectionSession.Reader(
        firstFrame: { try await connection.receiveFrame() },
        nextFrame: { try await connection.receiveFrame() },
        isTimeout: { $0 as? ScriptedConnection.Failure == .timedOut })
    ).run()
    await registry.removeConnection(connection.id)
    if outcome == .refused { try? await connection.close() }
    return try await connection.transcript()
  }
}

/// Hands out its frames in order, then fails as a closed peer would.
actor ScriptedConnection: DaemonConnection {
  enum Failure: Error { case closed, timedOut }

  nonisolated let id = UUID()
  nonisolated let endpoint: DaemonEndpoint = .namedPipe("\\\\.\\pipe\\scripted")
  private var inbound: [String]
  private var sent: [Data] = []
  private(set) var closes = 0

  init(_ inbound: [String]) {
    self.inbound = inbound
  }

  func receiveFrame() async throws -> Data {
    guard !inbound.isEmpty else { throw Failure.closed }
    let next = inbound.removeFirst()
    if next == "timeout" { throw Failure.timedOut }
    return Data(next.utf8)
  }

  func sendFrame(_ data: Data) async throws { sent.append(data) }
  func close() async throws { closes += 1 }

  func transcript() throws -> [String] {
    try sent.map { data in
      let object = try JSONSerialization.jsonObject(with: data)
      let sorted = try JSONSerialization.data(
        withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
      return String(decoding: sorted, as: UTF8.self)
    }
  }
}
