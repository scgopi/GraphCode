import Foundation
import GraphcodeKit

/// Everything a usage report contains. The Worker (`Tools/usage-worker`) refuses a report with
/// any other field, and `UsageReportTests` fails when one is added here.
///
/// System metadata only. Nothing a person or an agent wrote may ever be added, nor anything
/// that tells one install from another. What is sent changes only with a new
/// `UsageConsent.currentNotice`.
struct UsageReport: Encodable, Equatable, Sendable {
  let v: String
  let os: String
  let channel: UpdateChannel
  let firstThisWeek: Bool
  let firstThisMonth: Bool
  let created: Created

  struct Created: Encodable, Equatable, Sendable {
    /// The Worker refuses a larger count, so that one report cannot move a day's total far.
    static let limit = 1000

    private let counts: [CLISessionBackendKind: Int]

    init(_ counts: [CLISessionBackendKind: Int]) {
      self.counts = counts.filter { $0.value > 0 }.mapValues { min($0, Self.limit) }
    }

    subscript(backend: CLISessionBackendKind) -> Int { counts[backend] ?? 0 }

    private struct Key: CodingKey {
      let stringValue: String
      var intValue: Int? { nil }
      init(_ backend: CLISessionBackendKind) { stringValue = backend.rawValue }
      init?(stringValue: String) { nil }
      init?(intValue: Int) { nil }
    }

    func encode(to encoder: Encoder) throws {
      var container = encoder.container(keyedBy: Key.self)
      for (backend, count) in counts { try container.encode(count, forKey: Key(backend)) }
    }
  }

  private enum CodingKeys: String, CodingKey, CaseIterable {
    case v, os, channel, firstThisWeek, firstThisMonth, created
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(v, forKey: .v)
    try container.encode(os, forKey: .os)
    try container.encode(channel.rawValue, forKey: .channel)
    try container.encode(firstThisWeek, forKey: .firstThisWeek)
    try container.encode(firstThisMonth, forKey: .firstThisMonth)
    try container.encode(created, forKey: .created)
  }

  func json(pretty: Bool = false) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = pretty ? [.sortedKeys, .prettyPrinted] : [.sortedKeys]
    return try encoder.encode(self)
  }
}

/// The UTC day, ISO week and month a report counts for.
struct UsagePeriod: Equatable {
  let day: String
  let week: String
  let month: String

  init(_ date: Date) {
    var calendar = Calendar(identifier: .iso8601)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let parts = calendar.dateComponents(
      [.year, .month, .day, .yearForWeekOfYear, .weekOfYear], from: date)
    month = String(format: "%04d-%02d", parts.year!, parts.month!)
    day = month + String(format: "-%02d", parts.day!)
    week = String(format: "%04d-W%02d", parts.yearForWeekOfYear!, parts.weekOfYear!)
  }
}
