import Foundation
import Testing

@testable import GraphcodeKit

/// Quiet clients cost nobody else their answer, and one too many is told so.
@Suite(.serialized)
struct ClientThreadsTests {
  private func pair() throws -> (daemon: Int32, client: Int32) {
    var both = [Int32](repeating: 0, count: 2)
    try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &both) == 0)
    var noSignal: Int32 = 1
    for end in both { setsockopt(end, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, 4) }
    return (both[0], both[1])
  }

  /// More than the 64 threads the shared pool has.
  @Test(.timeLimit(.minutes(1)))
  func aClientIsReadBesideManyQuietOnes() async throws {
    let quiet = try (0..<70).map { _ in try pair() }
    let waits = quiet.map { line in
      Task { try await FramedMessageIO.nextFrame(from: line.daemon) }
    }
    try await Task.sleep(for: .milliseconds(200))
    let asking = try pair()
    try FramedMessageIO.writeFrame(Data("a question".utf8), to: asking.client)
    let answer = Task { try await FramedMessageIO.nextFrame(from: asking.daemon) }
    let late = Task {
      try await Task.sleep(for: .seconds(5))
      for line in quiet { shutdown(line.client, SHUT_RDWR) }
    }
    let clock = ContinuousClock()
    let began = clock.now
    #expect(try await answer.value == Data("a question".utf8))
    #expect(clock.now - began < .seconds(3))
    late.cancel()

    for line in quiet { close(line.client) }
    for wait in waits {
      await #expect(throws: FramedMessageIO.IOError.connectionClosed) { try await wait.value }
    }
    for line in quiet + [asking] { close(line.daemon) }
    close(asking.client)
  }

  @Test func aPlaceIsGivenBackOnce() throws {
    let places = ClientPlaces(most: 2)
    let first = try #require(places.take())
    var second = places.take()
    #expect(second != nil)
    #expect(places.take() == nil)
    first.leave()
    first.leave()
    let third = places.take()
    #expect(third != nil)
    #expect(places.take() == nil)
    second = nil
    #expect(places.take() != nil)
    _ = third
  }

  @Test func aRefusedClientReadsWhyEvenIfItAsksFirst() async throws {
    let line = try pair()
    ClientPlaces(most: 1).refuse(line.daemon)
    try FramedMessageIO.writeFrame(Data("a question".utf8), to: line.client)
    let word = try await FramedMessageIO.nextFrame(from: line.client)
    guard case .errorOccurred(let text) = try JSONDecoder().decode(DaemonEvent.self, from: word)
    else {
      Issue.record("not an error")
      return
    }
    #expect(text.contains("already serves 1 clients") && text.contains("Nothing was applied"))
    await #expect(throws: (any Error).self) {
      try await FramedMessageIO.nextFrame(from: line.client)
    }
    close(line.client)
  }

  @Test func aFloodOfRefusedClientsKeepsFewFilesOpen() throws {
    let lines = try (0..<40).map { _ in try pair() }
    let places = ClientPlaces(most: 1)
    for line in lines { places.refuse(line.daemon) }
    let open = lines.filter { send($0.client, "?", 1, 0) == 1 }
    #expect(open.count == 16)
    for line in lines { close(line.client) }
  }
}
