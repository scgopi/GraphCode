import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit

/// What a host answers the Mac about one of its Nod loops.
@Suite
struct NodHostDeskTests {
  typealias Reply = Result<Void, NodControlClient.Failure>

  private struct Place {
    let folder: URL
    let node = UUID()
    let delivered = LockIsolated<[NodCommand]>([])
    let reply = LockIsolated<Reply>(.success(()))
    var state: URL { folder.appendingPathComponent("nod/\(node.uuidString)", isDirectory: true) }
    var log: URL { state.appendingPathComponent("events.jsonl") }

    /// A new one stands for the daemon started again.
    func desk() -> NodHostDesk {
      NodHostDesk(directory: folder) { command, _ in
        delivered.withValue { $0.append(command) }
        return reply.value
      }
    }
  }

  private func withPlace(_ body: (Place) async throws -> Void) async throws {
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("nod-desk-\(UUID().uuidString)", isDirectory: true)
    let place = Place(folder: folder)
    try FileManager.default.createDirectory(at: place.state, withIntermediateDirectories: true)
    try Data().write(to: place.state.appendingPathComponent("control.sock"))
    defer { try? FileManager.default.removeItem(at: folder) }
    try await body(place)
  }

  private struct Piece {
    let log: Data?
    let at: Int
    let data: Data
    let size: Int
  }

  private func events(
    _ desk: NodHostDesk, _ place: Place, log: Data? = nil, at: Int = 0
  ) async throws -> Piece {
    let answer = try await desk.answer(.events(log: log, at: at), about: place.node, in: "/p")
    guard case .events(let log, let at, let data, let size) = answer else {
      throw CancellationError()
    }
    return Piece(log: log, at: at, data: data, size: size)
  }

  private func send(
    _ desk: NodHostDesk, _ place: Place, id: UUID, _ command: NodCommand = .stop,
    keep: [String] = []
  ) async throws -> NodHostAnswer {
    try await desk.answer(.command(id: id, command, keep: keep), about: place.node, in: "/p")
  }

  @Test func theLogComesInPiecesFromWhereTheReaderIs() async throws {
    try await withPlace { (place: Place) async throws in
      let desk = place.desk()
      #expect(try await events(desk, place).data.isEmpty)
      let first = Data("{\"seq\":1,\"at\":\"a\"}\n".utf8)
      let long = Data(repeating: UInt8(ascii: "x"), count: NodHostLimits.piece + 100)
      let all = first + long + Data("\n{\"seq\":3}\n".utf8)
      try all.write(to: place.log)
      var (got, log, at) = (Data(), Data?.none, 0)
      repeat {
        let piece = try await events(desk, place, log: log, at: at)
        #expect(piece.data.count <= NodHostLimits.piece)
        #expect(piece.at == at)
        got += piece.data
        (log, at) = (piece.log, at + piece.data.count)
      } while at < all.count
      #expect(got == all)
      #expect(try await events(desk, place, log: log, at: at).data.isEmpty)
    }
  }

  @Test func aLogThatWasStartedAgainIsToldFromItsStart() async throws {
    try await withPlace { (place: Place) async throws in
      let desk = place.desk()
      try Data("{\"seq\":1,\"at\":\"monday\"}\n{\"seq\":2}\n".utf8).write(to: place.log)
      let old = try await events(desk, place)
      let fresh = Data("{\"seq\":1,\"at\":\"tuesday\"}\n{\"seq\":2}\n{\"seq\":3}\n".utf8)
      try fresh.write(to: place.log)
      let new = try await events(desk, place, log: old.log, at: old.data.count)
      #expect(new.at == 0)
      #expect(new.log != old.log)
      #expect(new.data == fresh)
      #expect(try await events(desk, place, log: new.log, at: 9_999).at == 0)
      #expect(try await events(desk, place, log: new.log, at: -1).at == 0)
    }
  }

  @Test func oneCommandIsCarriedOutOnceAlsoByANewDaemon() async throws {
    try await withPlace { (place: Place) async throws in
      let id = UUID()
      #expect(try await send(place.desk(), place, id: id) == .command(.done))
      #expect(try await send(place.desk(), place, id: id) == .command(.done))
      #expect(place.delivered.value.count == 1)
      place.reply.setValue(.failure(.refused("busy")))
      let refused = UUID()
      #expect(try await send(place.desk(), place, id: refused) == .command(.refused("busy")))
      #expect(try await send(place.desk(), place, id: refused) == .command(.refused("busy")))
      #expect(place.delivered.value.count == 2)
    }
  }

  @Test func whatMayHaveBeenDoneIsNotDoneAgain() async throws {
    try await withPlace { (place: Place) async throws in
      let id = UUID()
      place.reply.setValue(.failure(.malformedReply))
      #expect(try await send(place.desk(), place, id: id) == .command(.unknown))
      place.reply.setValue(.success(()))
      #expect(try await send(place.desk(), place, id: id) == .command(.unknown))
      #expect(place.delivered.value.count == 1)
      try Data("not a list".utf8).write(to: place.state.appendingPathComponent("from-mac.json"))
      await #expect(throws: (any Error).self) {
        try await send(place.desk(), place, id: UUID())
      }
      #expect(place.delivered.value.count == 1)
    }
  }

  /// The daemon ends while the runtime has the command: what it wrote before is all there is.
  @Test func aCommandIsOnTheDiskBeforeItIsCarriedOut() async throws {
    try await withPlace { (place: Place) async throws in
      let id = UUID()
      let atThatTime = LockIsolated<Data?>(nil)
      let ledger = place.state.appendingPathComponent("from-mac.json")
      let desk = NodHostDesk(directory: place.folder) { _, _ in
        atThatTime.setValue(try? Data(contentsOf: ledger))
        return .success(())
      }
      _ = try await send(desk, place, id: id)
      try #require(atThatTime.value).write(to: ledger)
      #expect(try await send(place.desk(), place, id: id) == .command(.unknown))
      #expect(place.delivered.value.isEmpty)
    }
  }

  @Test func whatNobodyTookMayBeSentAgain() async throws {
    try await withPlace { (place: Place) async throws in
      let id = UUID()
      place.reply.setValue(.failure(.unreachable))
      #expect(try await send(place.desk(), place, id: id) == .command(.notRunning))
      place.reply.setValue(.success(()))
      #expect(try await send(place.desk(), place, id: id) == .command(.done))
      try FileManager.default.removeItem(at: place.state.appendingPathComponent("control.sock"))
      #expect(try await send(place.desk(), place, id: UUID()) == .command(.notRunning))
      #expect(place.delivered.value.count == 2)
    }
  }

  @Test func alwaysAllowIsKeptInTheHostsOwnListForItsOwnProject() async throws {
    try await withPlace { (place: Place) async throws in
      let file = place.folder.appendingPathComponent("settings.json")
      let always = NodCommand.resolvePermission(.init(askID: "1", decision: .alwaysAllow))
      let once = NodCommand.resolvePermission(.init(askID: "2", decision: .allowOnce))
      _ = try await send(place.desk(), place, id: UUID(), once, keep: ["rm *"])
      _ = try await send(place.desk(), place, id: UUID(), .stop, keep: ["rm *"])
      #expect(!FileManager.default.fileExists(atPath: file.path))
      place.reply.setValue(.failure(.refused("too late")))
      _ = try await send(place.desk(), place, id: UUID(), always, keep: ["rm *"])
      #expect(!FileManager.default.fileExists(atPath: file.path))
      place.reply.setValue(.success(()))
      _ = try await send(place.desk(), place, id: UUID(), always, keep: ["swift test*"])
      var expected = NodSettings()
      _ = expected.addAllowlistPattern("swift test*", project: "/p")
      #expect(GraphcodeSettingsStore.loadOwn(from: file).nod == expected)
    }
  }

  @Test func aTooLongCommandIsRefused() async throws {
    try await withPlace { (place: Place) async throws in
      let text = String(repeating: "x", count: NodHostLimits.command)
      await #expect(throws: NodHostDesk.Refusal.self) {
        try await send(place.desk(), place, id: UUID(), .send(.init(text: text)))
      }
      #expect(place.delivered.value.isEmpty)
    }
  }

  private func put(
    _ place: Place, _ data: Data, id: UUID, name: String = "a.png", at: Int = 0,
    isLast: Bool = true
  ) async throws -> String? {
    let request = NodHostRequest.file(id: id, name: name, at: at, data: data, isLast: isLast)
    guard case .file(let path) = try await place.desk().answer(request, about: place.node, in: "/p")
    else { throw CancellationError() }
    return path
  }

  @Test func aFileArrivesWholeAlsoWhenPiecesAreSentTwice() async throws {
    try await withPlace { (place: Place) async throws in
      let id = UUID()
      #expect(try await put(place, Data("one".utf8), id: id, isLast: false) == nil)
      #expect(try await put(place, Data("one".utf8), id: id, isLast: false) == nil)
      let path = try #require(try await put(place, Data("two".utf8), id: id, at: 3))
      #expect(try await put(place, Data("two".utf8), id: id, at: 3) == path)
      #expect(try String(contentsOfFile: path, encoding: .utf8) == "onetwo")
      await #expect(throws: NodHostDesk.Refusal.self) {
        try await put(place, Data("x".utf8), id: UUID(), at: 7)
      }
      let small = UUID()
      let whole = try #require(try await put(place, Data("all".utf8), id: small))
      #expect(try await put(place, Data("all".utf8), id: small) == whole)
    }
  }

  @Test func aFilesNameNeverLeavesTheLoopsFolder() async throws {
    try await withPlace { (place: Place) async throws in
      let folder = place.state.appendingPathComponent("attachments").path + "/"
      for name in ["../../../x", "/etc/passwd", "..", "", "-rf", ".profile", "a\nb\u{0}.txt"] {
        let path = try #require(try await put(place, Data("x".utf8), id: UUID(), name: name))
        #expect(path.hasPrefix(folder))
        #expect(!path.dropFirst(folder.count).contains("/"))
        #expect(!path.contains("\n"))
      }
      let long = String(repeating: "\u{1F468}\u{200D}\u{1F469}", count: 200) + ".png"
      let path = try #require(try await put(place, Data("x".utf8), id: UUID(), name: long))
      #expect(path.hasSuffix(".png"))
    }
  }

  @Test func filesHaveALimit() async throws {
    try await withPlace { (place: Place) async throws in
      let piece = Data(count: 10)
      for at in [NodHostLimits.file - 9, -1, Int.max] {
        await #expect(throws: NodHostDesk.Refusal.self) {
          try await put(place, piece, id: UUID(), at: at)
        }
      }
      await #expect(throws: NodHostDesk.Refusal.self) {
        try await put(place, Data(count: NodHostLimits.piece + 1), id: UUID())
      }
    }
  }
}
