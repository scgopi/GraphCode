import Foundation

/// What version of itself a daemon is, for the `startup` line in its log — so version
/// skew between a client and the daemon answering it can be read off the two logs
/// rather than guessed (issue #289).
///
/// `graphcoded` is a bare executable: Tuist embeds its Info.plist in the binary, where
/// `Bundle.main` still finds it; a SwiftPM build carries none and says so. The
/// executable's inode identity is what `graphcoded` already watches to notice an
/// upgrade underneath itself, so it is logged beside the version as the tie-breaker.
public enum DaemonIdentity {
  public static var version: String {
    (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)
      ?? installed ?? "unversioned"
  }

  /// What other machines are told, and nobody while remote daemons are not in use.
  public static var announcedVersion: String? {
    RemoteDaemons.isServing ? readable(version) : nil
  }

  /// The version in the folder `HostSetup` installed this daemon into,
  /// `versions/<version>-<digest>`. A Linux program has no Info.plist to say it.
  static func installedVersion(executable: String) -> String? {
    let parts = executable.split(separator: "/")
    guard parts.count >= 3, parts[parts.count - 3] == "versions" else { return nil }
    let folder = parts[parts.count - 2]
    guard let dash = folder.lastIndex(of: "-") else { return nil }
    let digest = folder[folder.index(after: dash)...]
    guard digest.count == 8, digest.allSatisfy(\.isHexDigit) else { return nil }
    return readable(String(folder[..<dash]))
  }

  /// A version another machine may be shown, or nil when this is none.
  static func readable(_ version: String?) -> String? {
    guard let version, version.utf8.count <= 40, version.first?.isNumber == true,
      version.utf8.allSatisfy({
        (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
          || $0 == 45 || $0 == 46
      })
    else { return nil }
    return version
  }

  private static let installed: String? = {
    #if os(Linux)
      let program = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe")
      return program.flatMap(installedVersion(executable:))
    #else
      return nil
    #endif
  }()

  public static var build: String {
    (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "unversioned"
  }
}
