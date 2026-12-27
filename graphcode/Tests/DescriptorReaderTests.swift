import Foundation
import Testing

@testable import GraphcodeKit

@Suite("A descriptor reader", .serialized)
struct DescriptorReaderTests {
  private final class Tally: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func add() { lock.withLock { count += 1 } }
    var total: Int { lock.withLock { count } }
  }

  private final class Holder: @unchecked Sendable {
    var reader: DescriptorReader?
  }

  @Test func givingReadersUpClosesTheirDescriptorsAndNoOther() async throws {
    let before = try openDescriptors()
    let foreignClosed = Tally()
    let isOver = Tally()
    // Files that others open meanwhile get the numbers that were just given back.
    let others = DispatchGroup()
    for _ in 0..<4 {
      DispatchQueue.global().async(group: others) {
        while isOver.total == 0 {
          let file = open("/dev/null", O_RDONLY | O_CLOEXEC)
          guard file >= 0 else { continue }
          usleep(50)
          if fcntl(file, F_GETFD) == -1 { foreignClosed.add() } else { close(file) }
        }
      }
    }
    await withTaskGroup(of: Void.self) { group in
      for worker in 0..<8 {
        group.addTask { for round in 0..<5000 { Self.useOne(worker + round) } }
      }
    }
    isOver.add()
    await withCheckedContinuation { done in others.notify(queue: .global()) { done.resume() } }
    #expect(foreignClosed.total == 0)

    let limit = ContinuousClock.now + .seconds(10)
    while try openDescriptors() > before + 100, ContinuousClock.now < limit {
      try await Task.sleep(for: .milliseconds(50))
    }
    // Other suites open files in this process at the same time.
    #expect(try openDescriptors() <= before + 100)
  }

  @Test func whatArrivedBeforeTheEndIsPassedOn() throws {
    for round in 0..<200 {
      let (reading, writing) = try Self.pipe()
      let reader = DescriptorReader(owning: reading)
      let arrived = NSMutableData()
      reader.start { arrived.append($0) }
      _ = "last \(round)".withCString { write(writing, $0, strlen($0)) }
      close(writing)
      reader.finish()
      #expect(String(decoding: arrived as Data, as: UTF8.self) == "last \(round)")
    }
  }

  private static func useOne(_ round: Int) {
    guard let (reading, writing) = try? pipe() else { return }
    let holder = Holder()
    var reader: DescriptorReader? = DescriptorReader(owning: reading)
    holder.reader = round % 4 == 3 ? reader : nil
    reader?.start { [weak holder] _ in
      holder?.reader?.stop()
      usleep(UInt32(round % 3) * 20)
    }
    _ = write(writing, "x", 1)
    usleep(UInt32(round % 7) * 20)
    switch round % 4 {
    case 0: reader?.stop()
    case 1: reader?.finish()
    default: reader = nil
    }
    _ = write(writing, "x", 1)
    close(writing)
    holder.reader?.stop()
  }

  private static func pipe() throws -> (Int32, Int32) {
    var ends: [Int32] = [-1, -1]
    guard Foundation.pipe(&ends) == 0 else { throw POSIXError(.EMFILE) }
    for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
    _ = fcntl(ends[1], F_SETNOSIGPIPE, 1)
    return (ends[0], ends[1])
  }

  private func openDescriptors() throws -> Int {
    try FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count
  }
}
