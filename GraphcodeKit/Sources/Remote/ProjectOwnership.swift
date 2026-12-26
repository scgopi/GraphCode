import Foundation

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

/// Who owns one project on a host: the Mac, or the host's own daemon.
///
/// Kept on the host in `~/.graphcode/ownership/<SHA-256 of the project's real path>.json`,
/// so that every Mac and the host's daemon read the same answer. Only `HostSetupScript`
/// writes it, under a lock, and only when the writer read the number that is there now. A
/// project that was never handed over has no record, and nothing about it changes.
public struct ProjectOwnership: Codable, Equatable, Sendable {
  public enum Owner: String, Codable, Sendable {
    case mac
    case host
  }

  public enum Verdict: Equatable, Sendable {
    case mine
    case theirs(Owner)
    /// The Mac's copy of the project is from before the last handover.
    case outdated(number: Int)
    /// A record that existed is gone or cannot be read. Nobody acts until a person has
    /// looked, since either side may be the owner.
    case unknown(String)

    public var mayAct: Bool { self == .mine }
  }

  public enum ReadError: Error, Equatable {
    case damaged(String)
  }

  public let number: Int
  public let owner: Owner
  /// With every symlink resolved, as the host sees it.
  public let path: String
  /// Which attempt wrote the record. Only in an answer of the host's setup script, and nil
  /// there too when the script is older.
  public var attempt: UUID?

  private enum CodingKeys: CodingKey { case number, owner, path }

  static let directoryName = "ownership"

  public static func directory(in supportDirectory: URL = SupportDirectory.url) -> URL {
    supportDirectory.appendingPathComponent(directoryName, isDirectory: true)
  }

  static func fileName(forRealPath path: String) -> String {
    GraphcodeSHA256.hex(Data(path.utf8)) + ".json"
  }

  /// `nil` when the project was never handed over.
  public static func read(
    path: String, in supportDirectory: URL = SupportDirectory.url
  ) throws -> ProjectOwnership? {
    let directory = directory(in: supportDirectory)
    guard FileManager.default.fileExists(atPath: directory.path) else { return nil }
    guard let path = realPath(path) else { throw ReadError.damaged("the folder is not there") }
    let data: Data
    do {
      data = try Data(contentsOf: directory.appendingPathComponent(fileName(forRealPath: path)))
    } catch CocoaError.fileReadNoSuchFile {
      return nil
    } catch {
      throw ReadError.damaged("unreadable")
    }
    guard let record = try? JSONDecoder().decode(Self.self, from: data) else {
      throw ReadError.damaged("not an ownership record")
    }
    guard record.number > 0, record.path == path else {
      throw ReadError.damaged("not this project's record")
    }
    return record
  }

  /// Whether the host's own daemon may launch loops of the project or change its graph.
  public static func hostVerdict(
    path: String, in supportDirectory: URL = SupportDirectory.url
  ) -> Verdict {
    do {
      guard let record = try read(path: path, in: supportDirectory) else { return .mine }
      return record.owner == .host ? .mine : .theirs(.mac)
    } catch {
      return .unknown("\(error)")
    }
  }

  /// Whether a Mac may, given what the host answered and the last number this Mac saw
  /// itself (0 for a project it never handed over or took back).
  public static func macVerdict(_ record: ProjectOwnership?, lastSeen: Int) -> Verdict {
    guard let record else {
      return lastSeen == 0 ? .mine : .unknown("the host has no record of the project any more")
    }
    guard record.owner == .mac else { return .theirs(.host) }
    return record.number == lastSeen ? .mine : .outdated(number: record.number)
  }

  /// `macVerdict` for a remote script, decided in the shell that is about to act. Sets
  /// `gc_own` to 1 or 0. A host without records costs one test and behaves as it always did.
  ///
  /// `lastSeen` is nil when this Mac cannot read its own numbers. It then acts only on a
  /// project the host has no record of.
  static func macCheckFragment(remotePath: String, lastSeen: Int?) -> String {
    let quoted = RemoteProjectLocation.shellQuoted
    let record = #"{"by":"[0-9A-F-]*","number":\#(lastSeen ?? 0),"owner":"mac","path":".*"}"#
    let missing = (lastSeen ?? 0) == 0 ? "1" : "0"
    return "gc_own=\(missing); if [ -d ~/.graphcode/\(directoryName) ]; then "
      + "gc_or=~/.graphcode/\(directoryName)/$(printf %s \"$(readlink -f -- "
      + "\(quoted(remotePath)))\" | sha256sum | cut -d' ' -f1).json; "
      + "if [ -e \"$gc_or\" ]; then gc_own=0; "
      + "grep -qx \(quoted(record)) \"$gc_or\" 2>/dev/null && gc_own=1; fi; fi; "
  }

  public static func macCheckFragment(
    at location: RemoteProjectLocation, seen: SeenOwnership = SeenOwnership()
  ) -> String {
    macCheckFragment(
      remotePath: location.remotePath, lastSeen: try? seen.number(ofMacName: location.projectPath))
  }

  /// Runs `otherwise` only for a project whose record does not say that this Mac runs it. No
  /// record is no reason, whatever this Mac remembers.
  static func anotherOwnerFragment(
    remotePath: String, lastSeen: Int?, otherwise: String
  ) -> String {
    macCheckFragment(remotePath: remotePath, lastSeen: lastSeen)
      + "[ \"$gc_own\" = 1 ] || [ ! -e \"$gc_or\" ] || { \(otherwise); }; "
  }

  public static func anotherOwnerFragment(
    at location: RemoteProjectLocation, seen: SeenOwnership = SeenOwnership(), otherwise: String
  ) -> String {
    anotherOwnerFragment(
      remotePath: location.remotePath,
      lastSeen: try? seen.number(ofMacName: location.projectPath), otherwise: otherwise)
  }

  /// `command` behind a check of its own, made after everything slow in the script is done:
  /// the project may have been handed over since the script began. Fails without running it.
  static func ifStillOwner(
    _ command: String, at location: RemoteProjectLocation, otherwise: String
  ) -> String {
    "{ \(macCheckFragment(at: location))if [ \"$gc_own\" = 1 ]; then \(command); "
      + "else \(otherwise); false; fi; }"
  }

  static func realPath(_ path: String) -> String? {
    #if os(Windows)
      return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    #else
      guard let pointer = realpath(path, nil) else { return nil }
      defer { free(pointer) }
      return String(cString: pointer)
    #endif
  }
}
