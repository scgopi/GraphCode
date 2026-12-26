import Foundation
import Testing

@testable import GraphcodeKit

@Suite struct HandoverMarksTests {
  private let support = URL(fileURLWithPath: "/tmp/gc-marks-\(UUID().uuidString.prefix(8))")

  private func position(_ round: Int, _ step: Int) -> HandoverRecord.Position {
    .init(round: round, step: step)
  }

  private func markNames() throws -> [String] {
    try FileManager.default.contentsOfDirectory(
      atPath: support.appendingPathComponent("handover").path
    ).filter { $0.hasSuffix(".mark") }
  }

  @Test
  func aCallBehindTheHighestOneHasNoEffect() throws {
    defer { try? FileManager.default.removeItem(at: support) }
    let id = UUID()
    let started = Date()
    var done: [String] = []
    func call(_ name: String, _ position: HandoverRecord.Position, closes: Bool = false) throws {
      // New each time, as each call is a process of its own.
      try HandoverMarks(supportDirectory: support)
        .run(id, at: position, started: started, closes: closes) {
          done.append(name)
        }
    }
    try call("install", position(0, 6))
    try call("install again", position(0, 6))
    try call("put back", position(1, 2))
    #expect(throws: HandoverMarks.MarkError.over) { try call("late install", position(0, 6)) }
    try call("next round", position(2, 0))
    try call("close", position(2, 9), closes: true)
    try call("close again", position(2, 9), closes: true)
    #expect(throws: HandoverMarks.MarkError.over) { try call("late", position(2, 9)) }
    #expect(
      done == [
        "install", "install again", "put back", "next round", "close", "close again",
      ])
  }

  @Test
  func aFailedEffectStillKeepsEarlierCallsOut() throws {
    defer { try? FileManager.default.removeItem(at: support) }
    let marks = HandoverMarks(supportDirectory: support)
    let id = UUID()
    #expect(throws: CocoaError.self) {
      try marks.run(id, at: position(1, 0), started: Date()) {
        throw CocoaError(.fileWriteOutOfSpace)
      }
    }
    #expect(throws: HandoverMarks.MarkError.over) {
      try marks.run(id, at: position(0, 9), started: Date()) {}
    }
  }

  @Test
  func aDamagedMarkRefusesAndIsKept() throws {
    defer { try? FileManager.default.removeItem(at: support) }
    let marks = HandoverMarks(supportDirectory: support)
    let id = UUID()
    try marks.run(id, at: position(0, 0), started: Date()) {}
    let url = support.appendingPathComponent("handover/\(id.uuidString).mark")
    try Data("{".utf8).write(to: url)
    #expect(throws: HandoverMarks.MarkError.damaged) {
      try marks.run(id, at: position(9, 0), started: Date()) {}
    }
    #expect(try Data(contentsOf: url) == Data("{".utf8))
  }

  /// A mark is removed long after the last call that it could have stopped.
  @Test
  func oldMarksGoAndOldCallsStayWithoutEffect() throws {
    defer { try? FileManager.default.removeItem(at: support) }
    let start = Date()
    let closed = UUID()
    let abandoned = UUID()
    let first = HandoverMarks(supportDirectory: support)
    try first.run(
      closed, at: position(0, 9), started: start, closes: true
    ) {}
    try first.run(abandoned, at: position(0, 3), started: start) {}
    #expect(try markNames().count == 2)

    let later = HandoverMarks(supportDirectory: support) {
      start.addingTimeInterval(HandoverMarks.marksLast + 60)
    }
    #expect(throws: HandoverMarks.MarkError.over) {
      try later.run(closed, at: position(0, 9), started: start) {}
    }
    let next = UUID()
    try later.run(
      next, at: position(0, 0), started: start.addingTimeInterval(HandoverMarks.marksLast)
    ) {}
    #expect(try markNames() == ["\(next.uuidString).mark"])
  }

  @Test
  func anEffectThatHangsEndsAtItsLimit() throws {
    defer { try? FileManager.default.removeItem(at: support) }
    let marks = HandoverMarks(supportDirectory: support)
    let expired = DispatchSemaphore(value: 0)
    try marks.perform(
      UUID(), at: position(0, 0), started: Date(), limit: 0.1, expire: { expired.signal() },
      { #expect(expired.wait(timeout: .now() + 10) == .success) })
    try marks.perform(
      UUID(), at: position(0, 0), started: Date(), limit: 0.1, expire: { expired.signal() }, {})
    #expect(expired.wait(timeout: .now() + 0.5) == .timedOut)
  }

  /// The late one waits for the lock, and finds out only then that it is late.
  @Test
  func aCallThatWaitedForTheLockChecksAfterwards() async throws {
    defer { try? FileManager.default.removeItem(at: support) }
    let marks = HandoverMarks(supportDirectory: support)
    let id = UUID()
    let early = position(0, 5)
    let isInside = DispatchSemaphore(value: 0)
    let mayEnd = DispatchSemaphore(value: 0)
    let undo = position(1, 0)
    Thread.detachNewThread {
      try? marks.run(id, at: undo, started: Date()) {
        isInside.signal()
        mayEnd.wait()
      }
    }
    let late = Task.detached { () -> Bool in
      isInside.wait()
      Thread.detachNewThread {
        Thread.sleep(forTimeInterval: 0.2)
        mayEnd.signal()
      }
      do {
        try marks.run(id, at: early, started: Date()) {}
        return true
      } catch {
        return false
      }
    }
    #expect(await late.value == false)
  }
}

extension HandoverMarks {
  fileprivate func run(
    _ id: UUID, at position: HandoverRecord.Position, started: Date, closes: Bool = false,
    _ effect: () throws -> Void
  ) throws {
    try perform(
      id, at: position, started: started, closes: closes, limit: 60,
      expire: { Issue.record("it took too long") }, effect)
  }
}
