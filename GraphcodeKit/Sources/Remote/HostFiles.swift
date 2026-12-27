import Foundation

/// Where the Linux files come from. The Mac fetches and checks them; the host needs no
/// internet access of its own.
public protocol HostFiles: Sendable {
  /// The version these files belong to, without a leading `v`.
  var version: String { get }
  func contents(of name: String) async throws -> Data
  /// The checked archive for one kind of machine.
  func archive(for machine: HostCheck.Machine) async throws -> HostArchive
}

extension HostFiles {
  public func archive(for machine: HostCheck.Machine) async throws -> HostArchive {
    try await HostArchive.fetch(from: self, machine: machine)
  }
}

/// A folder holding what `Tools/linux/package-artifacts.sh` made. For tests and trials.
public struct FolderHostFiles: HostFiles {
  public let version: String
  private let folder: URL

  public init(folder: URL, version: String) {
    self.folder = folder
    self.version = version
  }

  public func contents(of name: String) async throws -> Data {
    do {
      return try Data(contentsOf: folder.appendingPathComponent(name))
    } catch {
      throw HostSetupError.filesUnavailable("\(name) is not in \(folder.path)")
    }
  }
}

/// The files attached to the GitHub release of exactly this version.
///
/// Fetched with the system's `curl`: URLSession would make the Linux daemon itself depend on
/// libcurl, which a clean host does not have.
public struct ReleaseHostFiles: HostFiles {
  static let largestBytes = 300_000_000

  public let version: String
  private let runner: any ProcessRunner

  public init(
    version: String, runner: any ProcessRunner = FoundationProcessRunner()
  ) {
    self.version = version
    self.runner = runner
  }

  /// Stable releases are tagged `v0.1.91`, betas `0.1.91-beta3`.
  static func url(of name: String, version: String) -> URL? {
    guard HostArchive.isSafe(version), version.first?.isNumber == true else { return nil }
    let tag = version.contains("-") ? version : "v\(version)"
    return URL(string: "https://github.com/scgopi/GraphCode/releases/download/\(tag)/\(name)")
  }

  private static var curl: URL {
    #if os(Windows)
      return URL(fileURLWithPath: "C:\\Windows\\System32\\curl.exe")
    #else
      return URL(fileURLWithPath: "/usr/bin/curl")
    #endif
  }

  static let tooSlow = HostSetupError.filesUnavailable(
    "the connection is too slow to download them in 10 minutes")

  /// Without the person's `.curlrc`, and only over https, redirects included.
  static func arguments(for url: URL) -> [String] {
    [
      "-q", "-fsSL", "--proto", "=https", "--connect-timeout", "20", "--max-time", "600",
      // A connection that died while the Mac slept.
      "--speed-limit", "1000", "--speed-time", "30",
      "--max-filesize", String(largestBytes), "--", url.absoluteString,
    ]
  }

  public func contents(of name: String) async throws -> Data {
    guard let url = Self.url(of: name, version: version) else {
      throw HostSetupError.filesUnavailable("this build of GraphCode is not a release")
    }
    let result: ProcessResult
    do {
      result = try await runner.run(
        ProcessRequest(executable: Self.curl, arguments: Self.arguments(for: url)),
        timeout: .seconds(660))
    } catch {
      throw HostSetupError.filesUnavailable("the download did not finish")
    }
    switch result.exitCode {
    case 0: return result.standardOutput
    case 22: throw HostSetupError.filesUnavailable("release \(version) has no \(name)")
    default:
      let detail = String(decoding: result.standardError.prefix(300), as: UTF8.self)
      // The whole time limit. A connection that never came, or died, has other words.
      if result.exitCode == 28, detail.contains("Operation timed out after") { throw Self.tooSlow }
      throw HostSetupError.filesUnavailable(detail.trimmingCharacters(in: .whitespacesAndNewlines))
    }
  }
}

/// The checked archive for one kind of machine, and the name its version gets on the host.
public struct HostArchive: Equatable, Sendable {
  let id: String
  let sha256: String
  let data: Data

  /// Nil when the version cannot be a directory name on the host.
  init?(version: String, sha256: String, data: Data) {
    // The digest is part of the name, so files built twice under one version never mix.
    id = "\(version)-\(sha256.prefix(8))"
    self.sha256 = sha256
    self.data = data
    guard Self.isSafe(id) else { return nil }
  }

  static func fetch(
    from files: any HostFiles, machine: HostCheck.Machine
  ) async throws -> HostArchive {
    let name = "graphcode-linux-\(machine.rawValue).tar.gz"
    let sums = String(decoding: try await files.contents(of: "SHA256SUMS"), as: UTF8.self)
    guard let expected = checksum(of: name, in: sums) else {
      throw HostSetupError.filesUnavailable("SHA256SUMS does not list \(name)")
    }
    let data = try await files.contents(of: name)
    guard GraphcodeSHA256.hex(data) == expected else {
      throw HostSetupError.filesDamaged(name)
    }
    guard let archive = HostArchive(version: files.version, sha256: expected, data: data) else {
      throw HostSetupError.filesUnavailable("version \(files.version)")
    }
    return archive
  }

  static func checksum(of name: String, in sums: String) -> String? {
    for line in sums.split(whereSeparator: \.isNewline) {
      let fields = line.split(separator: " ", omittingEmptySubsequences: true)
      guard fields.count == 2, fields[1] == name || fields[1] == "*\(name)" else { continue }
      let digest = fields[0].lowercased()
      guard digest.count == 64, digest.allSatisfy(\.isHexDigit) else { return nil }
      return digest
    }
    return nil
  }

  /// The same rule as `valid_id` in `HostSetupScript`: this becomes a directory name there.
  static func isSafe(_ id: String) -> Bool {
    (1...80).contains(id.utf8.count) && !id.hasPrefix(".")
      && id.utf8.allSatisfy {
        (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
          || $0 == 45 || $0 == 46
      }
  }
}
