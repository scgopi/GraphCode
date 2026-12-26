import Dispatch
import Foundation

@testable import GraphcodeKit

#if os(Linux)
  import Glibc

  private let report = Report()

  final class Report: @unchecked Sendable {
    private let lock = NSLock()
    private var failures = 0

    func check(_ name: String, _ isGood: Bool, _ detail: String = "") {
      lock.withLock { if !isGood { failures += 1 } }
      print("child-signals: \(isGood ? "ok  " : "FAIL") \(name) \(detail)")
    }

    func finish() -> Never {
      let count = lock.withLock { failures }
      print("child-signals: \(count == 0 ? "PASS" : "\(count) failed")")
      exit(count == 0 ? 0 : 1)
    }
  }

  /// The signals a loop must be able to get: HUP, INT, PIPE, TERM and CHLD.
  private let wanted: UInt64 = [SIGHUP, SIGINT, SIGPIPE, SIGTERM, SIGCHLD]
    .reduce(0) { $0 | 1 << UInt64($1 - 1) }

  private func field(_ name: String, in status: String) -> UInt64? {
    status.split(separator: "\n").first { $0.hasPrefix(name) }
      .flatMap { UInt64($0.split(whereSeparator: \.isWhitespace).last ?? "", radix: 16) }
  }

  private func threadMask() -> UInt64 {
    let status = (try? String(contentsOfFile: "/proc/thread-self/status", encoding: .utf8)) ?? ""
    return field("SigBlk", in: status) ?? .max
  }

  private func childIsOpen(from place: String) {
    let process = Process()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath: "/bin/cat")
    process.arguments = ["/proc/self/status"]
    process.standardOutput = output
    let before = threadMask()
    guard (try? process.runWithOpenSignals()) != nil else {
      return report.check("a child started from \(place)", false, "did not start")
    }
    let after = threadMask()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let status = String(decoding: data, as: UTF8.self)
    let blocked = (field("SigBlk", in: status) ?? .max) & wanted
    let ignored = (field("SigIgn", in: status) ?? .max) & wanted
    report.check(
      "a child started from \(place)", blocked == 0 && ignored == 0,
      "blocked=\(String(blocked, radix: 16)) ignored=\(String(ignored, radix: 16))")
    report.check(
      "\(place) keeps its own mask", before == after, String(before, radix: 16))
  }

  /// The shell around ssh sees its child end, so a broken tunnel is noticed.
  private func dialEnds() async {
    do {
      let dial = try SupervisedDial(["sh", "-c", "sleep 1; exit 7"])
      let status = await withDeadline(.seconds(10)) { await dial.exit() }
      report.check(
        "a supervised dial ends", status == 7, "status=\(status.map(String.init) ?? "none")")
    } catch {
      report.check("a supervised dial ends", false, "\(error)")
    }
  }

  private func openDescriptors() -> Int {
    (try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd").count) ?? .max
  }

  /// A child may be over before the call that starts it returns. A typing whose end is
  /// missed holds up every message behind it.
  private func everyEndIsSeen() async {
    let before = openDescriptors()
    let unseen = Heard()
    let wrong = Heard()
    await withTaskGroup(of: Void.self) { group in
      for worker in 0..<8 {
        group.addTask {
          for round in 0..<500 where unseen.total < 5 {
            let text = round.isMultiple(of: 2) ? "last \(worker) \(round)" : ""
            guard
              let session = try? PTYProcessSession(
                executable: text.isEmpty ? "/bin/true" : "/bin/echo",
                arguments: text.isEmpty ? [] : [text])
            else { return wrong.add() }
            let result = await withDeadline(.seconds(5)) { await session.waitCollectingOutput() }
            guard let result else {
              unseen.add()
              continue
            }
            let isWhole = text.isEmpty || result.output.contains(text)
            if !result.succeeded || !isWhole { wrong.add() }
          }
        }
      }
    }
    report.check("every child's end is seen", unseen.total == 0, "unseen=\(unseen.total) of 4000")
    report.check("with its last output", wrong.total == 0, "wrong=\(wrong.total)")
    let after = openDescriptors()
    report.check("no descriptor is left open", after < before + 20, "\(before) then \(after)")
  }

  private func openThreads() -> Int {
    (try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/task").count) ?? .max
  }

  private func each(_ rounds: Int, _ body: @escaping @Sendable (Int) async -> Void) async {
    await withTaskGroup(of: Void.self) { group in
      for worker in 0..<12 {
        group.addTask { for round in 0..<rounds { await body(worker * 1000 + round) } }
      }
    }
  }

  private func shortDial(_ round: Int) -> SupervisedDial? {
    try? SupervisedDial([
      "sh", "-c", "echo \(HostTunnelDial.marker)ready; sleep 0.0\(round % 9)",
    ])
  }

  /// What a daemon does when a link is cut: children start and end while terminals are
  /// stopped or dropped and dials break off. A crash ends the probe with a signal.
  private func survivesManyEnds() async {
    await each(400) { round in
      switch round % 4 {
      case 0:
        let session = try? PTYProcessSession(executable: "/bin/echo", arguments: ["x"])
        usleep(UInt32(round % 40) * 50)
        session?.terminate()
      case 1:
        let session = try? PTYProcessSession(executable: "/bin/true", arguments: [])
        usleep(UInt32(round % 40) * 50)
        withExtendedLifetime(session) {}
      default:
        guard let dial = shortDial(round) else { return }
        _ = await dial.answer(within: .seconds(5))
        if round % 4 == 2 { await dial.stop(grace: .milliseconds(20)) }
      }
    }
    report.check("the process survives many ends at once", true)
  }

  /// Foundation never frees a process here, so a pipe nobody closes stays open for good.
  private func nothingStaysOpen(
    after name: String, _ body: @escaping @Sendable (Int) async -> Void
  ) async {
    let before = (openDescriptors(), openThreads())
    await each(25, body)
    var after = (openDescriptors(), openThreads())
    let limit = Date().addingTimeInterval(10)
    while after.0 > before.0 + 20, Date() < limit {
      try? await Task.sleep(for: .milliseconds(100))
      after = (openDescriptors(), openThreads())
    }
    report.check(
      "\(name) leaves nothing open", after.0 <= before.0 + 20 && after.1 <= before.1 + 40,
      "descriptors \(before.0) then \(after.0), threads \(before.1) then \(after.1)")
  }

  private func residentBytes() -> Int {
    let status = (try? String(contentsOfFile: "/proc/self/status", encoding: .utf8)) ?? ""
    let line = status.split(separator: "\n").first { $0.hasPrefix("VmRSS") } ?? ""
    return (Int(line.split(whereSeparator: \.isWhitespace).dropFirst().first ?? "") ?? 0) * 1024
  }

  /// A daemon starts thousands of children a day and runs for weeks.
  private func memoryIsGivenBack(
    after name: String, _ body: @escaping @Sendable (Int) async -> Void
  ) async {
    await each(170, body)
    try? await Task.sleep(for: .seconds(1))
    let before = residentBytes()
    await each(340, body)
    try? await Task.sleep(for: .seconds(1))
    let perChild = (residentBytes() - before) / (12 * 340)
    report.check("\(name) gives its memory back", perChild < 400, "\(perChild) bytes per child")
  }

  private func memoryIsGivenBack() async {
    await memoryIsGivenBack(after: "a terminal child") { _ in
      _ = await (try? PTYProcessSession(executable: "/bin/true", arguments: []))?
        .waitUntilFinished()
    }
    await memoryIsGivenBack(after: "a listing") { _ in
      _ = await ZmxSessionLauncher.runCollectingOutput(URL(fileURLWithPath: "/bin/true"), [])
    }
    await memoryIsGivenBack(after: "a goal check") { _ in
      _ = await ShellPredicateEvaluator.evaluate(ShellPredicate(command: "true"))
    }
  }

  /// Foundation hears of an end when a socket closes that every descendant inherits. One that
  /// let go of it holds nothing up, though it still has the terminal; one that kept it delays
  /// the end until it is over itself.
  private func grandchildrenHoldNothingUp() async {
    let letGo = """
      for open in /proc/$BASHPID/fd/*; do open=${open##*/}; \
      [ $open -le 2 ] || eval "exec $open>&-"; done 2>/dev/null
      """
    for (name, script) in [
      ("only the terminal", "(\(letGo); exec sleep 20) &"), ("everything", "sleep 1 &"),
    ] {
      let missed = Heard()
      await each(10) { round in
        let session = try? PTYProcessSession(
          executable: "/bin/bash", arguments: ["-c", "trap '' HUP; \(script) echo last \(round)"])
        let result = await withDeadline(.seconds(10)) { await session?.waitCollectingOutput() }
        if (result ?? nil)?.output.contains("last \(round)") != true { missed.add() }
      }
      report.check(
        "a grandchild with \(name) loses no end", missed.total == 0,
        "missed=\(missed.total) of 120")
    }
  }

  private func nothingStaysOpen() async {
    await nothingStaysOpen(after: "a dial that ended") { round in
      _ = await shortDial(round)?.exit()
    }
    await nothingStaysOpen(after: "a dial that was stopped") { round in
      await shortDial(round)?.stop(grace: .milliseconds(20))
    }
    await nothingStaysOpen(after: "a dial that was dropped") { round in
      _ = await shortDial(round)?.answer(within: .seconds(5))
    }
    await nothingStaysOpen(after: "a goal check") { _ in
      _ = await ShellPredicateEvaluator.evaluate(ShellPredicate(command: "true"))
    }
    await nothingStaysOpen(after: "a listing") { _ in
      _ = await ZmxSessionLauncher.runCollectingOutput(URL(fileURLWithPath: "/bin/true"), [])
    }
  }

  private final class Heard: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func add() { lock.withLock { count += 1 } }
    var total: Int { lock.withLock { count } }
  }

  /// A TERM that arrives while children are being started must still reach this process.
  private func everyTermIsHeard(_ heard: Heard) async {
    let rounds = 300
    let isOver = Heard()
    // Not tasks: these block, and would leave the pool no thread for anything else.
    for _ in 0..<4 {
      DispatchQueue.global().async {
        while isOver.total == 0 {
          let process = Process()
          process.executableURL = URL(fileURLWithPath: "/bin/true")
          guard (try? process.runWithOpenSignals()) != nil else { return }
          process.waitUntilExit()
        }
      }
    }
    var lost = 0
    for _ in 0..<rounds {
      let before = heard.total
      kill(getpid(), SIGTERM)
      let limit = Date().addingTimeInterval(1)
      while heard.total == before, Date() < limit {
        try? await Task.sleep(for: .milliseconds(2))
      }
      if heard.total == before { lost += 1 }
      if lost > 5 { break }
    }
    isOver.add()
    report.check(
      "every TERM is heard while children start", lost == 0,
      "lost=\(lost) heard=\(heard.total)")
  }

  setvbuf(stdout, nil, _IOLBF, 0)
  private let heard = Heard()
  ChildSignals.ignoreHere(SIGPIPE)
  // As graphcoded does it.
  private let shutdown = [SIGTERM, SIGINT].map { number in
    signal(number, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
    source.setEventHandler { heard.add() }
    source.resume()
    return source
  }

  childIsOpen(from: "the main thread")
  Task.detached {
    childIsOpen(from: "a task")
    await withCheckedContinuation { continuation in
      DispatchQueue.global().async {
        childIsOpen(from: "a dispatch queue")
        continuation.resume()
      }
    }
    await dialEnds()
    await everyEndIsSeen()
    await nothingStaysOpen()
    await memoryIsGivenBack()
    await grandchildrenHoldNothingUp()
    await survivesManyEnds()
    await everyTermIsHeard(heard)
    withExtendedLifetime(shutdown) { report.finish() }
  }
  DispatchQueue.global().asyncAfter(deadline: .now() + 480) {
    report.check("the probe ends in time", false)
    report.finish()
  }
  dispatchMain()
#else
  print("child-signals: only Linux passes its signal mask on")
#endif
