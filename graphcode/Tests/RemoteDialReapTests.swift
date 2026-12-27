import Foundation
import Testing

@testable import GraphcodeKit

/// A remote read must not outlive its limit or its caller (issue #480).
///
/// A Codespace dial is `gh codespace ssh`, and against a codespace that is starting gh
/// polls the Codespaces API for up to five minutes before ssh even runs. Presence reads
/// were already reaped by `GraphStore`'s deadline; activity and summary reads had no
/// limit, so one starting codespace held the poll tick and spent calls the whole time.
/// The dial here is a local `sh` that records its pid and sleeps: what is being proven
/// is the process lifetime, and that needs no host.
@Suite
struct RemoteDialReapTests {
  private static let limit = Duration.milliseconds(500)

  private struct DidNotStart: Error, CustomStringConvertible {
    let took: Duration
    var description: String { "the dial did not start: it was back after \(took)" }
  }

  private func sleeper() throws -> (invocation: [String], pidFile: URL) {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("remote-dial-reap-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let pidFile = directory.appendingPathComponent("pid")
    let script = "echo $$ > \(RemoteProjectLocation.shellQuoted(pidFile.path)); exec sleep 60"
    return (["/bin/sh", "-c", script], pidFile)
  }

  private func pid(in file: URL) async throws -> pid_t {
    for _ in 0..<100 {
      if let text = try? String(contentsOf: file, encoding: .utf8),
        let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines))
      {
        return pid
      }
      try await Task.sleep(for: .milliseconds(50))
    }
    throw CocoaError(.fileReadNoSuchFile)
  }

  /// Runs `body` until its dial has said who it is, and returns that. A slow machine may reach
  /// the limit first, and a dial that was killed before it did anything proves nothing. One that
  /// is back before its limit was not killed: it never started, and that is not tried again.
  private func dialed(_ body: ([String]) async -> Void) async throws -> pid_t {
    for attempt in 1...5 {
      let (invocation, pidFile) = try sleeper()
      let started = ContinuousClock.now
      await body(invocation)
      let took = ContinuousClock.now - started
      guard took >= Self.limit else { throw DidNotStart(took: took) }
      if let pid = try? await pid(in: pidFile) { return pid }
      print("note: dial \(attempt) was killed after \(took), before it had written its pid")
    }
    throw CocoaError(.fileReadNoSuchFile)
  }

  private func isGone(_ pid: pid_t, within limit: Duration = .seconds(5)) async -> Bool {
    let clock = ContinuousClock()
    let end = clock.now + limit
    while clock.now < end {
      if kill(pid, 0) != 0 { return true }
      try? await Task.sleep(for: .milliseconds(50))
    }
    return kill(pid, 0) != 0
  }

  @Test
  func aTranscriptProbeIsKilledAtItsOwnLimit() async throws {
    let pid = try await dialed { invocation in
      let started = ContinuousClock.now
      let reply = await RemoteTranscriptProbe.run(invocation, timeout: Self.limit)
      #expect(reply == .nothing)
      #expect(ContinuousClock.now - started < .seconds(10))
    }
    #expect(await isGone(pid))
  }

  @Test
  func aReadAbandonedByADeadlineStillTakesItsDialDown() async throws {
    let pid = try await dialed { invocation in
      let answer = await withDeadline(Self.limit) {
        await RemoteTranscriptProbe.run(invocation, timeout: .seconds(60))
      }
      #expect(answer == nil)
    }
    #expect(await isGone(pid))
  }

  @Test
  func aRemoteReadPastItsOwnLimitIsKilled() async throws {
    let pid = try await dialed { invocation in
      let started = ContinuousClock.now
      let result = await ZmxSessionLauncher.collectRemoteOutput(
        invocation, timeout: Self.limit)
      #expect(result.succeeded == false)
      #expect(ContinuousClock.now - started < .seconds(10))
    }
    #expect(await isGone(pid))
  }

  @Test
  func aRemoteReadInsideItsLimitKeepsItsOutput() async {
    let result = await ZmxSessionLauncher.collectRemoteOutput(
      ["/bin/sh", "-c", "echo gc-reap-ok"], timeout: .seconds(10))

    #expect(result.succeeded)
    #expect(result.output.contains("gc-reap-ok"))
  }

  @Test
  func everyRemoteReadIsBoundedBelowThePresenceDeadline() {
    // The read must be reaped by its own limit before `GraphStore` stops waiting for it,
    // or the store's 45s deadline abandons a dial that is still running.
    #expect(ZmxSessionLauncher.remoteReadTimeout < .seconds(45))
  }
}
