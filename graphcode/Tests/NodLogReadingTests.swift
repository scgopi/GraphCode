import ConcurrencyExtras
import Foundation
import Testing

@testable import GraphcodeKit
@testable import graphcode

/// A log is read once, and after that only what was added to it.
@Suite
struct NodLogReadingTests {
  private final class LogFile {
    let nodeID = UUID()
    let url: URL

    init(_ data: Data = Data()) throws {
      url = NodRuntimeLocator.eventsFile(forNodeID: nodeID)
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try data.write(to: url)
    }

    deinit { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

    var fold: NodSessionFold { NodSessionLog.fold(forNodeID: nodeID) }

    func append(_ data: Data) throws {
      let handle = try FileHandle(forWritingTo: url)
      defer { try? handle.close() }
      try handle.seekToEnd()
      try handle.write(contentsOf: data)
    }

    /// Writes into the same file, as a copy over it does. An atomic write makes a new one.
    func overwrite(_ data: Data, at offset: Int = 0, cutAfter: Bool = true) throws {
      let handle = try FileHandle(forWritingTo: url)
      defer { try? handle.close() }
      try handle.seek(toOffset: UInt64(offset))
      try handle.write(contentsOf: data)
      if cutAfter { try handle.truncate(atOffset: UInt64(offset + data.count)) }
    }
  }

  private static func asking(_ askID: String = "a1", model: String = "sonnet") -> NodLog {
    var log = NodLog()
    log.session(model: model, engine: "claude")
    log.turn(1)
    log.ask(askID, subject: "swift package resolve", reason: "network")
    return log
  }

  private static func said(_ count: Int, of size: Int, in log: inout NodLog) {
    let text = String(repeating: "x", count: size)
    for index in 0..<count {
      log.add(
        "assistantText", ["turn": 1, "messageID": "m\(index)", "delta": text, "final": true])
    }
  }

  @Test
  func whatWasReadIsNotReadAgain() throws {
    var log = Self.asking()
    Self.said(20, of: 1000, in: &log)
    let file = try LogFile(log.jsonLines)
    #expect(file.fold.openAsks.map(\.askID) == ["a1"])

    let ask = try #require(log.jsonLines.range(of: Data("permissionAsked".utf8)))
    try file.overwrite(
      Data(repeating: UInt8(ascii: "?"), count: ask.count), at: ask.lowerBound, cutAfter: false)
    let known = log.jsonLines.count
    log.goalCheck(turn: 1, met: false, clauses: [("a", true, nil), ("b", false, nil)])
    try file.append(log.jsonLines.dropFirst(known))

    let fold = file.fold
    #expect(fold.openAsks.map(\.askID) == ["a1"])
    #expect(fold.goalProgress == NodGoalProgress(met: 1, total: 2))
  }

  @Test
  func whatALongRunAskedLongAgoStillCounts() throws {
    var log = Self.asking()
    Self.said(30, of: 100_000, in: &log)
    let file = try LogFile(log.jsonLines)
    #expect(log.jsonLines.count > 2 * NodSessionLog.tailBytes)
    let fold = file.fold
    #expect(fold.session?.model == "sonnet")
    #expect(fold.openAsks.map(\.askID) == ["a1"])
    #expect(fold == NodSessionFold(records: log.records))
  }

  /// Every look at a log that grows byte by byte says what a new reader of it says.
  @Test
  func aHalfWrittenLineCountsWhenItIsWhole() throws {
    var log = NodLog()
    log.session()
    let start = log.jsonLines.count
    log.turn(1)
    log.ask("ä1", subject: "echo grüße", reason: "network")
    let whole = log.jsonLines
    let file = try LogFile(whole.prefix(start))
    #expect(file.fold.presence == .idle)
    for end in start..<whole.count {
      try file.append(whole[end..<(end + 1)])
      let records = NodProtocol.records(fromJSONLines: whole.prefix(end + 1))
      #expect(file.fold == NodSessionFold(records: records))
    }
    #expect(file.fold.openAsks.map(\.askID) == ["ä1"])
  }

  /// A runtime that was killed in the middle of a line begins a new one when it starts again.
  @Test
  func aLineThatStaysHalfIsPassedOver() throws {
    var log = Self.asking()
    let file = try LogFile(log.jsonLines + Data(#"{"v":1,"seq":4,"at":"2026-"#.utf8))
    #expect(file.fold.presence == .awaitingInput)
    let known = log.jsonLines.count
    log.add("permissionResolved", ["askID": "a1", "decision": "allowOnce"])
    try file.append(Data("\n".utf8) + log.jsonLines.dropFirst(known))
    #expect(file.fold.presence == .busy)
  }

  @Test(arguments: [true, false])
  func aReplacedLogIsReadFromItsBeginning(asNewFile: Bool) throws {
    let file = try LogFile(Self.asking().jsonLines)
    #expect(file.fold.openAsks.count == 1)
    var other = NodLog()
    other.session(model: "opus", engine: "claude")
    Self.said(20, of: 1000, in: &other)
    if asNewFile {
      try other.jsonLines.write(to: file.url, options: .atomic)
    } else {
      try file.overwrite(other.jsonLines)
    }
    #expect(file.fold == NodSessionFold(records: other.records))
  }

  @Test
  func aReplacedLogOfTheSameLengthIsReadFromItsBeginning() throws {
    let file = try LogFile(Self.asking("a1").jsonLines)
    #expect(file.fold.openAsks.map(\.askID) == ["a1"])
    try file.overwrite(Self.asking("a2").jsonLines)
    #expect(file.fold.openAsks.map(\.askID) == ["a2"])
  }

  @Test
  func aShortenedLogIsReadFromItsBeginning() throws {
    var log = NodLog()
    log.session()
    let start = log.jsonLines
    log.turn(1)
    log.ask("a1", subject: "ls", reason: "")
    let file = try LogFile(log.jsonLines)
    #expect(file.fold.presence == .awaitingInput)
    try file.overwrite(start)
    #expect(file.fold.presence == .idle)

    // It grew past its old length between two looks.
    try file.overwrite(log.jsonLines)
    #expect(file.fold.presence == .awaitingInput)
    var longer = NodLog()
    longer.session()
    longer.turn(1)
    Self.said(3, of: 1000, in: &longer)
    try file.overwrite(longer.jsonLines)
    #expect(file.fold.presence == .busy)

    try FileManager.default.removeItem(at: file.url)
    #expect(file.fold == NodSessionFold())
    try start.write(to: file.url)
    #expect(file.fold.presence == .idle)
  }

  /// Only the run that goes on counts, and it may have a plan from the one before it.
  @Test
  func aRestartedRunBeginsAnew() throws {
    var log = Self.asking()
    log.add("planProposed", ["planID": "p1", "title": "Two steps", "steps": [], "files": []])
    let file = try LogFile(log.jsonLines)
    #expect(file.fold.openAsks.count == 1)
    let known = log.jsonLines.count
    log.add(
      "sessionStarted",
      ["engine": "claude", "model": "opus", "conversationID": "c-1", "resumed": true])
    try file.append(log.jsonLines.dropFirst(known))
    #expect(file.fold.openAsks.isEmpty)
    #expect(file.fold == NodSessionFold(records: log.records))
  }

  /// The summary is made of the same last part of the log as one made from the file at once.
  @Test
  func aSummaryOfAGrowingLogIsThatOfItsEnd() throws {
    var log = NodLog()
    log.session()
    let file = try LogFile(log.jsonLines)
    var known = log.jsonLines.count
    for turn in 1...12 {
      log.turn(turn)
      log.tool("c\(turn)", turn: turn, tool: "Read", title: "Read File\(turn).swift")
      log.say(
        "Step \(turn) is done. " + String(repeating: "é", count: 90_000), turn: turn, id: "m\(turn)"
      )
      log.add("turnEnded", ["turn": turn, "filesChanged": 0, "added": 0, "removed": 0])
      let whole = log.jsonLines
      try file.append(whole.dropFirst(known))
      known = whole.count

      let bytes = 500_000
      let end = SummaryBeatBuilder.tailLines(of: file.url, bytes: bytes)
      let records = end.compactMap {
        try? NodProtocol.makeDecoder().decode(NodEventRecord.self, from: $0)
      }
      let read = NodLogReadings.shared.narration(of: file.url, last: bytes)
      #expect(read == records.filter { NodSessionLog.isNarration($0.event) })
      #expect(!read.isEmpty)
    }
  }

  @Test
  func manyLooksAtOnceAgree() async throws {
    var log = Self.asking()
    Self.said(50, of: 20_000, in: &log)
    let file = try LogFile(log.jsonLines)
    let id = file.nodeID
    let expected = NodSessionFold(records: log.records)
    let same = await withTaskGroup(of: Bool.self) { group in
      for _ in 0..<16 { group.addTask { NodSessionLog.fold(forNodeID: id) == expected } }
      return await group.allSatisfy { $0 }
    }
    #expect(same)
    #expect(file.fold == expected)
  }
}

@MainActor
@Suite
struct NodLiveCardReadingTests {
  @Test
  func aCardNeverReadsOnTheMainThread() async throws {
    let node = NodGraphLayerFixture.me
    let url = NodRuntimeLocator.eventsFile(forNodeID: node.id)
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    var log = NodLog()
    log.session()
    try log.jsonLines.write(to: url)
    let onMain = LockIsolated<[Bool]>([])
    let live = NodLiveCardState(
      fold: { _ in
        onMain.withValue { $0.append(Thread.isMainThread) }
        return NodCardState(goalProgress: NodGoalProgress(met: 1, total: 2))
      })
    for _ in 0..<200 where live.cardDetail(for: node) == nil {
      try await Task.sleep(for: .milliseconds(5))
    }
    #expect(live.cardDetail(for: node)?.goalMet == 1)
    #expect(!onMain.value.isEmpty && !onMain.value.contains(true))
  }
}
