import Foundation

/// How this Mac stands with one machine whose daemon owns projects of its own.
public struct HostStatus: Codable, Equatable, Sendable {
  public enum State: Codable, Equatable, Sendable {
    case connecting
    case connected
    case away(since: Date, reason: String)
    /// Reachable, but it cannot be used as it is.
    case refused(reason: String)
  }

  public struct Project: Codable, Equatable, Sendable {
    /// As the Mac calls it, `ssh://host/path`.
    public var path: String
    /// How old the loops shown for it are, when the host is not telling.
    public var asOf: Date?
    /// Why the host would not open this one.
    public var refusal: String?

    public init(path: String, asOf: Date? = nil, refusal: String? = nil) {
      self.path = path
      self.asOf = asOf
      self.refusal = refusal
    }
  }

  /// An update of the host that nobody asked for. Older apps skip it.
  public struct Update: Codable, Equatable, Sendable {
    /// What the host is brought to.
    public var version: String
    /// Why that did not happen. Until then it is under way.
    public var failure: String?

    public init(version: String, failure: String? = nil) {
      self.version = version
      self.failure = failure
    }
  }

  /// As the projects' paths begin: `ssh://user@host:port`.
  public var host: String
  public var state: State
  /// Messages and posts saved on this Mac until the host takes them.
  public var waitingMessages: Int
  public var projects: [Project]
  /// The version of GraphCode it last said it runs. Absent from one that does not say.
  public var version: String?
  public var update: Update?

  public init(
    host: String, state: State, waitingMessages: Int = 0, projects: [Project] = [],
    version: String? = nil, update: Update? = nil
  ) {
    self.version = version
    self.update = update
    self.host = host
    self.state = state
    self.waitingMessages = waitingMessages
    self.projects = projects
  }

  /// The host without the way to reach it.
  public var displayName: String {
    host.range(of: "://").map { String(host[$0.upperBound...]) } ?? host
  }

  public func project(_ path: String) -> Project? { projects.first { $0.path == path } }

  /// Whether the host tells what happens in this project now.
  public func isLive(_ path: String) -> Bool {
    state == .connected && project(path)?.refusal == nil
  }

  /// One line for a person about one of its projects.
  public func summary(
    of path: String, now: Date = Date(), timeZone: TimeZone = .current
  ) -> String {
    func time(_ date: Date) -> String {
      var calendar = Calendar(identifier: .gregorian)
      calendar.timeZone = timeZone
      let formatter = DateFormatter()
      formatter.locale = Locale(identifier: "en_US_POSIX")
      formatter.timeZone = timeZone
      formatter.dateFormat =
        calendar.isDate(date, inSameDayAs: now) ? "HH:mm" : "yyyy-MM-dd HH:mm"
      return formatter.string(from: date)
    }
    let project = project(path)
    var parts: [String]
    switch state {
    case .connecting: parts = ["connecting"]
    case .connected:
      parts = [project?.refusal.map { "connected, but not this project (\($0))" } ?? "connected"]
    case .away(let since, let reason): parts = ["away since \(time(since)) (\(reason))"]
    case .refused(let reason): parts = ["cannot be used (\(reason))"]
    }
    if !isLive(path), let asOf = project?.asOf { parts.append("loops as of \(time(asOf))") }
    if waitingMessages > 0 {
      parts.append(waitingMessages == 1 ? "1 message waits" : "\(waitingMessages) messages wait")
    }
    // The reasons quote another machine, and this may go to a terminal.
    let line = "\(displayName): " + parts.joined(separator: " · ")
    return String(
      String.UnicodeScalarView(
        line.unicodeScalars.map {
          CharacterSet.controlCharacters.contains($0) || $0 == "\u{2028}" || $0 == "\u{2029}"
            ? " " : $0
        }))
  }
}
