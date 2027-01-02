import Foundation

/// What a person wrote before their chat had a session, kept in a file until an agent has it.
///
/// A terminal agent's launch takes the file itself and only then becomes the agent, so the words
/// are never typed into a shell and cannot be handed over twice.
public struct FirstMessage: Sendable {
  public let id: UUID
  private let folder: URL

  public init(chat id: UUID, in support: URL = SupportDirectory.url) {
    self.id = id
    folder = support.appendingPathComponent("first-messages", isDirectory: true)
  }

  public var file: URL { folder.appendingPathComponent("\(id.uuidString).txt") }
  /// Where the launch puts the file when it takes the words.
  var taken: URL { folder.appendingPathComponent("\(id.uuidString).taken") }
  /// Pictures that were pasted into it.
  public var pictures: URL { folder.appendingPathComponent(id.uuidString, isDirectory: true) }

  public var isWaiting: Bool { FileManager.default.fileExists(atPath: file.path) }

  public func write(_ data: Data) throws {
    try FileManager.default.createDirectory(
      at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try data.write(to: file, options: .atomic)
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
  }

  public func read() -> Data? { try? Data(contentsOf: file) }

  /// Whether no launch takes it, though its session is there. A daemon that ends right after it
  /// made the session leaves one in which no agent was ever started.
  func isLeftBehind(after patience: Duration = .seconds(10)) async -> Bool {
    let end = ContinuousClock.now + patience
    while isWaiting {
      guard ContinuousClock.now < end, !Task.isCancelled else { return !Task.isCancelled }
      try? await Task.sleep(for: .milliseconds(200))
    }
    return false
  }

  /// The agent has it.
  public func arrived() {
    for url in [file, taken] { try? FileManager.default.removeItem(at: url) }
  }

  /// Gives back what a launch took that never became a session.
  func giveBack() {
    guard !isWaiting else { return }
    try? FileManager.default.moveItem(at: taken, to: file)
  }

  public func remove() {
    arrived()
    try? FileManager.default.removeItem(at: pictures)
  }

  /// A first word such as "update" is a command to some agents, and a leading dash or @ means
  /// something to most. A blank in front makes each of them plain words.
  public static func words(_ text: String) -> String {
    let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let first = text.first, first != "/" else { return text }
    let isOneWord = !text.contains(where: \.isWhitespace)
    return first == "-" || first == "@" || isOneWord ? " " + text : text
  }

  /// `exec`s `launch`, a shell command ending in `"$@"`, with the words as its last argument, or
  /// without them when there are none to take.
  func script(launching launch: String, program: String, flag: String?) -> String {
    let (from, to) = (Self.quoted(file.path), Self.quoted(taken.path))
    let last = (flag.map { $0 + " " } ?? "") + "\"$m\""
    return "if whence -p -- \(program) >/dev/null && m=$(/bin/cat \(from) 2>/dev/null) "
      + "&& [ -n \"$m\" ] && /bin/mv -f \(from) \(to); "
      + "then \(launch) \(last); else \(launch); fi"
  }

  private static func quoted(_ path: String) -> String {
    "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }
}
