import Foundation

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// Where `GraphcodeSettings` lives: `~/.graphcode/settings.json`.
///
/// A file rather than `UserDefaults`, because the **daemon** is what builds a session's
/// launch command and it is a different process with a different domain — settings kept in
/// the app's defaults would be invisible to the thing they configure.
///
/// The file is checked on every use and decoded again only once it has changed: the daemon's
/// polls ask several times a minute for each loop, and a setting changed in the app or by hand
/// still applies to the very next use without restarting anything.
public enum GraphcodeSettingsStore {
  public static var url: URL {
    SupportDirectory.url.appendingPathComponent("settings.json")
  }

  /// Never throws and never returns nothing. A missing file is the first launch; a
  /// corrupt one is someone's hand-edit or a half-written save. Both mean "use the
  /// defaults" — refusing to start sessions because a preferences file didn't parse
  /// would be a far worse failure than quietly ignoring it.
  ///
  /// On a machine whose daemon runs another's projects, the settings that one sent count
  /// over this file (`HostSettingsFile`).
  public static func load(from url: URL = GraphcodeSettingsStore.url) -> GraphcodeSettings {
    HostSettingsFile(directory: url.deletingLastPathComponent()).applied(to: loadOwn(from: url))
  }

  /// Where a person changes `setting`, for the end of a refusal. A host goes by the Mac's.
  static func place(of setting: String, in directory: URL = SupportDirectory.url) -> String {
    RemoteDaemons.isHost(directory: directory)
      ? "on the Mac that shows this project" : "(\(setting) in ~/.graphcode/settings.json)"
  }

  /// This machine's own file alone, for whoever is about to write it back.
  public static func loadOwn(from url: URL = GraphcodeSettingsStore.url) -> GraphcodeSettings {
    decoded.value(at: url) ?? GraphcodeSettings()
  }

  private static let decoded = DecodedFileCache {
    try? JSONDecoder().decode(GraphcodeSettings.self, from: $0)
  }

  /// Changes one setting on disk, reading and writing in one step.
  ///
  /// Exists because the app's live `SettingsModel` is a singleton whose first touch in a
  /// freshly launched instance may be the very effect trying to write through it — the
  /// new-workspace starter's, which asks which agent runs this workspace's loops before
  /// anything else has read a setting. Going straight to the file removes that ordering
  /// from the answer: the pick lands whether or not anything has looked at settings yet,
  /// and the caller syncs the live model afterwards.
  @discardableResult
  public static func setDefaultBackend(
    _ backend: CLISessionBackendKind, to url: URL = GraphcodeSettingsStore.url
  ) -> Bool {
    var settings = loadOwn(from: url)
    settings.defaultBackend = backend
    return save(settings, to: url)
  }

  @discardableResult
  public static func save(
    _ settings: GraphcodeSettings, to url: URL = GraphcodeSettingsStore.url
  ) -> Bool {
    let encoder = JSONEncoder()
    // Sorted and indented because this file is meant to be readable — and editable — by
    // the person whose machine it is.
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let data = try? encoder.encode(settings) else { return false }
    do {
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try data.write(to: url, options: .atomic)
      return true
    } catch {
      return false
    }
  }
}

/// The decoded content of small files, each kept until its file changes. A file that is
/// missing or does not decode is tried again on every call.
final class DecodedFileCache<Value: Sendable>: @unchecked Sendable {
  private struct Stamp: Equatable {
    var changed: Int64
    var size: Int64
    var inode: UInt64
  }

  private let decode: @Sendable (Data) -> Value?
  private let lock = NSLock()
  private var entries: [String: (stamp: Stamp, value: Value)] = [:]

  init(decode: @escaping @Sendable (Data) -> Value?) { self.decode = decode }

  func value(at url: URL) -> Value? {
    // Taken before the read: a change in between costs a second read, never a stale value.
    let stamp = Self.stamp(url.path)
    if let stamp, let entry = lock.withLock({ entries[url.path] }), entry.stamp == stamp {
      return entry.value
    }
    let value = (try? Data(contentsOf: url)).flatMap(decode)
    lock.withLock {
      if let stamp, let value {
        entries[url.path] = (stamp, value)
      } else {
        entries[url.path] = nil
      }
    }
    return value
  }

  private static func stamp(_ path: String) -> Stamp? {
    #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
      var info = stat()
      guard stat(path, &info) == 0 else { return nil }
      // Not the modification time, which a `chmod` leaves alone and a copy can carry over.
      #if canImport(Darwin)
        let changed = info.st_ctimespec
      #else
        let changed = info.st_ctim
      #endif
      return Stamp(
        changed: Int64(changed.tv_sec) * 1_000_000_000 + Int64(changed.tv_nsec),
        size: Int64(info.st_size), inode: UInt64(info.st_ino))
    #else
      // Describes a link itself and not the file behind it, so a link is never kept.
      guard let info = try? FileManager.default.attributesOfItem(atPath: path),
        info[.type] as? FileAttributeType == .typeRegular,
        let changed = info[.modificationDate] as? Date
      else { return nil }
      return Stamp(
        changed: Int64(changed.timeIntervalSince1970 * 1e9),
        size: (info[.size] as? NSNumber)?.int64Value ?? 0,
        inode: (info[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0)
    #endif
  }
}
