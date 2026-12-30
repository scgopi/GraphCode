import Foundation

public enum DaemonEndpoint: Equatable, Sendable {
  case unixSocket(URL)
  case namedPipe(String)
  case loopbackTCP(host: String, port: UInt16)
}
public protocol DaemonByteStream: Sendable {
  func readExactly(_ count: Int) async throws -> Data
  func writeAll(_ data: Data) async throws
  func close() async throws
}
public protocol DaemonConnection: Sendable {
  var id: UUID { get }
  var endpoint: DaemonEndpoint { get }
  /// Whether the app itself is at the other end, and not a program that came through a host's
  /// `hub.sock` or runs beside it.
  var isFromApp: Bool { get }

  func receiveFrame() async throws -> Data
  func sendFrame(_ data: Data) async throws
  /// `supersedingKey` replaces a frame with the same key that still waits, where frames wait.
  func sendFrame(_ data: Data, supersedingKey: String?) async throws
  func close() async throws
}
extension DaemonConnection {
  public func sendFrame(_ data: Data, supersedingKey: String?) async throws {
    try await sendFrame(data)
  }
  public var isFromApp: Bool { false }
}
public protocol DaemonListener: Sendable {
  var endpoint: DaemonEndpoint { get }

  func accept() async throws -> any DaemonConnection
  func close() async throws
}
