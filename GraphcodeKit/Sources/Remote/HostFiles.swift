import Foundation

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// Where the Linux files come from. The Mac fetches and checks them; the host needs no
/// internet access of its own.
public protocol HostFiles: Sendable {
  /// The version these files belong to, without a leading `v`.
  var version: String { get }
  func contents(of name: String) async throws -> Data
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
public struct ReleaseHostFiles: HostFiles {
  public let version: String

  public init(version: String = DaemonIdentity.version) {
    self.version = version
  }

  /// Stable releases are tagged `v0.1.91`, betas `0.1.91-beta3`.
  static func url(of name: String, version: String) -> URL? {
    guard HostArchive.isSafe(version), version.first?.isNumber == true else { return nil }
    let tag = version.contains("-") ? version : "v\(version)"
    return URL(string: "https://github.com/scgopi/GraphCode/releases/download/\(tag)/\(name)")
  }

  public func contents(of name: String) async throws -> Data {
    guard let url = Self.url(of: name, version: version) else {
      throw HostSetupError.filesUnavailable("this build of GraphCode is not a release")
    }
    let request = URLRequest(url: url, timeoutInterval: 300)
    let (data, response): (Data, URLResponse)
    do {
      (data, response) = try await URLSession.shared.data(for: request)
    } catch {
      throw HostSetupError.filesUnavailable(error.localizedDescription)
    }
    guard (response as? HTTPURLResponse)?.statusCode == 200 else {
      throw HostSetupError.filesUnavailable("release \(version) has no \(name)")
    }
    return data
  }
}

/// The checked archive for one kind of machine, and the name its version gets on the host.
struct HostArchive: Equatable {
  let id: String
  let sha256: String
  let data: Data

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
    // The digest is part of the name, so files built twice under one version never mix.
    let id = "\(files.version)-\(expected.prefix(8))"
    guard isSafe(id) else { throw HostSetupError.filesUnavailable("version \(files.version)") }
    return HostArchive(id: id, sha256: expected, data: data)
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
