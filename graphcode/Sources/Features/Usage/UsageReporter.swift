import Foundation
import GraphcodeKit

/// Sends at most one `UsageReport` per UTC day for this Mac account, whatever number of
/// workspaces and windows are open.
///
/// **Never twice, sometimes not at all.** A report carries nothing the server could recognise
/// a repeat by, so when an answer is lost nobody can tell whether it was counted. The day is
/// therefore written down as sent *before* the request goes out, and taken back only when the
/// request certainly was not counted. A timeout, a lost connection or a crash in between loses
/// that report; the totals can be too low and never too high.
struct UsageReporter: Sendable {
  enum Outcome: Equatable {
    case inactive, notAllowed, busy, alreadyReported
    case sent(UsageReport)
    case unknown
    case failed
  }

  /// Nil until the Worker is deployed, and then nothing asks, counts or sends. The steps to
  /// switch it on are in `Tools/usage-worker/README.md`.
  static let liveEndpoint: URL? = nil

  var endpoint: URL?
  var isBlocked: Bool
  /// Holds the consent and the ledger for the whole account, not for one workspace.
  var home: URL
  var workspaces: @Sendable () -> [URL]
  var version: String
  var os: String
  var channel: @Sendable () -> UpdateChannel
  var now: @Sendable () -> Date
  /// Returns the HTTP status.
  var send: @Sendable (URLRequest) async throws -> Int

  func reportIfDue() async -> Outcome {
    guard let endpoint else { return .inactive }
    guard !isBlocked else {
      clearCounts()
      return .notAllowed
    }
    guard isAllowed else { return .notAllowed }
    guard Self.isReportable(version: version) else { return .notAllowed }
    guard let lock = UsageLock(in: home) else { return .busy }
    defer { lock.release() }

    let before = UsageLedger.load(from: home)
    let period = UsagePeriod(now())
    guard before.day != period.day, before.refusedDay != period.day else {
      return .alreadyReported
    }
    let counts = currentCounts()
    let report = report(for: period, counts: counts, ledger: before)
    let after = UsageLedger(
      day: period.day, week: period.week, month: period.month, reported: counts)
    guard let body = try? report.json(), (try? after.save(to: home)) != nil else { return .failed }

    // Asked again: it may have been turned off since the top of this function.
    guard isAllowed else {
      try? before.save(to: home)
      return .notAllowed
    }
    do {
      let status = try await send(Self.request(to: endpoint, body: body))
      if status == 204 { return .sent(report) }
      var retry = before
      // A refusal will not change within the day; an overloaded server may recover in an hour.
      if status != 429, status < 500 { retry.refusedDay = period.day }
      try? retry.save(to: home)
      return .failed
    } catch {
      guard Self.wasNeverSent(error) else { return .unknown }
      try? before.save(to: home)
      return .failed
    }
  }

  /// What the next report would say, for Settings.
  func preview() -> UsageReport {
    report(for: UsagePeriod(now()), counts: currentCounts(), ledger: UsageLedger.load(from: home))
  }

  func clearCounts() {
    for directory in workspaces() { UsageCounts.clear(in: directory) }
  }

  private var isAllowed: Bool { UsageConsent.load(from: home)?.allowsCounts == true }

  private func currentCounts() -> [String: UsageCounts] {
    var counts: [String: UsageCounts] = [:]
    for directory in workspaces() {
      counts[directory.standardizedFileURL.path] = UsageCounts.load(from: directory)
    }
    return counts
  }

  private func report(
    for period: UsagePeriod, counts: [String: UsageCounts], ledger: UsageLedger
  ) -> UsageReport {
    var created: [CLISessionBackendKind: Int] = [:]
    for (workspace, total) in counts {
      let earlier = ledger.reported[workspace].flatMap { $0.since == total.since ? $0 : nil }
      for backend in CLISessionBackendKind.allCases {
        let new =
          (total.created[backend.rawValue] ?? 0) - (earlier?.created[backend.rawValue] ?? 0)
        created[backend, default: 0] += max(0, new)
      }
    }
    return UsageReport(
      v: version, os: os, channel: channel(),
      firstThisWeek: ledger.week != period.week, firstThisMonth: ledger.month != period.month,
      created: UsageReport.Created(created))
  }

  static func isReportable(version: String) -> Bool {
    version.wholeMatch(of: /[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}(-beta[0-9]{1,3})?/) != nil
  }

  static func request(to endpoint: URL, body: Data) -> URLRequest {
    var request = URLRequest(url: endpoint)
    request.httpMethod = "POST"
    request.httpBody = body
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    // Left alone, these name the macOS build and the person's languages.
    request.setValue("GraphCode", forHTTPHeaderField: "User-Agent")
    request.setValue("en", forHTTPHeaderField: "Accept-Language")
    return request
  }

  /// Whether the request failed before any of it could have reached the server.
  static func wasNeverSent(_ error: Error) -> Bool {
    guard let code = (error as? URLError)?.code else { return false }
    let beforeSending: Set<URLError.Code> = [
      .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
      .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
      .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot, .dataNotAllowed,
      .internationalRoamingOff, .appTransportSecurityRequiresSecureConnection,
    ]
    return beforeSending.contains(code)
  }
}

extension UsageReporter {
  static var live: UsageReporter {
    let version =
      Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    return UsageReporter(
      endpoint: liveEndpoint,
      isBlocked: UsageBlock.current != nil,
      home: SupportDirectory.defaultURL,
      workspaces: { Workspace.all().map(\.url) },
      version: version,
      os: "macos-\(ProcessInfo.processInfo.operatingSystemVersion.majorVersion)",
      channel: {
        UpdateChannel.channel(
          for: version, override: UserDefaults.standard.string(forKey: "updateChannel"))
      },
      now: { Date() },
      send: { request in
        // No cookies, cache or credentials are kept between two reports.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        configuration.httpShouldSetCookies = false
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (_, response) = try await session.data(for: request, delegate: RefusesRedirects())
        return (response as? HTTPURLResponse)?.statusCode ?? 0
      })
  }

  private final class RefusesRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
      _ session: URLSession, task: URLSessionTask,
      willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest
    ) async -> URLRequest? { nil }
  }
}

/// What has been reported, in `~/.graphcode/usage-ledger.json`. It never leaves the Mac.
struct UsageLedger: Codable, Equatable {
  var day: String?
  var week: String?
  var month: String?
  /// The server refused that day's report; the next try is on another day.
  var refusedDay: String?
  /// Each workspace's totals as of the last report.
  var reported: [String: UsageCounts] = [:]

  static func url(in home: URL) -> URL { home.appendingPathComponent("usage-ledger.json") }

  static func load(from home: URL) -> UsageLedger {
    (try? Data(contentsOf: url(in: home)))
      .flatMap { try? JSONDecoder().decode(UsageLedger.self, from: $0) } ?? UsageLedger()
  }

  func save(to home: URL) throws {
    try JSONEncoder().encode(self).write(to: Self.url(in: home), options: .atomic)
  }
}

/// Keeps two app instances, one per workspace, from both sending the day's report.
private struct UsageLock {
  private let descriptor: Int32

  init?(in home: URL) {
    let path = home.appendingPathComponent("usage-ledger.lock").path
    descriptor = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { return nil }
    guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
      close(descriptor)
      return nil
    }
  }

  func release() { close(descriptor) }
}
