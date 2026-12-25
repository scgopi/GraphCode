import Foundation

#if os(Windows)
  import WinSDK
#endif

/// The one directory graphcode keeps all of its own state in: `~/.graphcode`.
///
/// Everything lives here — per-project graphs, the recents and open-projects indexes,
/// terminal layouts, the daemon's socket and logs, and the `zmx`/`graphcode` binaries
/// `make install-*` drops in `bin/`. Nothing is ever written inside a project folder a
/// human opened.
///
/// **Why a dotfile rather than `~/Library/Application Support/graphcode`**, which is the
/// macOS convention this used to follow:
///
/// - graphcode is a developer tool with a first-class CLI (`graphcode status …`), and its
///   state is plain JSON people will want to `cat`, `jq`, and script against. `~/.graphcode`
///   sits where a developer already looks, next to `~/.claude` and `~/.ssh`.
/// - The daemon's socket path gets meaningfully shorter, and `sockaddr_un.sun_path` is a
///   hard 104 bytes on Darwin. `~/Library/Application Support/graphcode/graphcoded.sock`
///   is 64 bytes for a short username and grows with it; `~/.graphcode/graphcoded.sock`
///   is 37. That headroom is real, not theoretical — a long username plus a longer socket
///   name would have silently failed to bind.
///
/// The cost, recorded so it isn't rediscovered the hard way: **this choice is incompatible
/// with sandboxing.** If graphcode is ever distributed through the App Store, or otherwise
/// sandboxed, `~/.graphcode` is unreachable and the container's Application Support path
/// is the only writable option. That would mean moving back — and, because
/// `migrateFromLegacyLocationIfNeeded()` only ever moves in one direction, writing the
/// mirror of it.
public enum SupportDirectory {
  /// Names a directory to use instead of `~/.graphcode`, for running a second graphcode
  /// beside an installed one.
  ///
  /// Without this, a build run from Xcode and the copy in `/Applications` share every
  /// piece of state there is — the same graphs, the same terminal layouts, and therefore
  /// the same `zmx` session names, since a surface's session is named after its id. Two
  /// apps then attach to one session and fight over it, which surfaces as
  /// `session "graphcode-…" does not exist` when one of them has already taken it down.
  ///
  /// A relative value is resolved against the home directory, so
  /// `GRAPHCODE_SUPPORT_DIR=.graphcode.dev` does the obvious thing. The **daemon reads
  /// this too**, and its socket lives inside the directory — so a second app needs a
  /// second `graphcoded` started with the same value, or it will sit there unconnected.
  public static let environmentKey = "GRAPHCODE_SUPPORT_DIR"

  /// `~/.graphcode` — the default workspace's directory, whatever the override says.
  ///
  /// Deliberately *not* affected by `GRAPHCODE_SUPPORT_DIR`: `Workspace` discovers the
  /// other workspaces by scanning this directory's siblings, and a scan root that moved
  /// with the override would leave every named workspace unable to see any of the others.
  public static var defaultURL: URL {
    URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
      .appendingPathComponent(".graphcode", isDirectory: true)
  }

  /// `~/.graphcode`, unless `GRAPHCODE_SUPPORT_DIR` says otherwise.
  public static var url: URL {
    url(
      environment: ProcessInfo.processInfo.environment,
      homeDirectory: URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true))
  }

  /// Resolves an injected environment without changing the process environment.
  ///
  /// Foundation's `URL(fileURLWithPath:)` only recognizes POSIX absolute paths on
  /// Darwin. On Windows, drive-letter and UNC paths must be classified before URL
  /// construction or an override such as `C:\GraphCode` is appended to the user's
  /// home directory. The override is trimmed once; Windows environment keys are
  /// case-insensitive, while Darwin preserves exact-key behavior.
  public static func url(environment: [String: String], homeDirectory: URL) -> URL {
    let configured = configuredURL(environment: environment, homeDirectory: homeDirectory)
    #if os(Windows)
      return resolvedWindowsURL(configured)
    #else
      return configured
    #endif
  }

  /// Resolves an injected environment without following an existing Windows
  /// junction or other reparse point. This is used when a child process must
  /// retain the caller's configured path in its environment.
  static func configuredURL(environment: [String: String], homeDirectory: URL) -> URL {
    let home = homeDirectory
    guard let value = overrideValue(in: environment) else {
      return home.appendingPathComponent(".graphcode", isDirectory: true)
    }

    let expanded = expandTilde(value, homeDirectory: home)
    guard isAbsolutePath(expanded) else {
      return home.appendingPathComponent(expanded, isDirectory: true)
    }
    return URL(fileURLWithPath: expanded, isDirectory: true)
  }

  #if os(Windows)
    private static func resolvedWindowsURL(_ url: URL) -> URL {
      var widePath = Array(url.path.utf16)
      widePath.append(0)
      let handle = widePath.withUnsafeBufferPointer {
        CreateFileW(
          $0.baseAddress,
          DWORD(FILE_READ_ATTRIBUTES),
          DWORD(FILE_SHARE_READ) | DWORD(FILE_SHARE_WRITE) | DWORD(FILE_SHARE_DELETE),
          nil,
          DWORD(OPEN_EXISTING),
          DWORD(FILE_FLAG_BACKUP_SEMANTICS),
          nil)
      }
      guard let handle, handle != INVALID_HANDLE_VALUE else {
        return url
      }
      defer { _ = CloseHandle(handle) }

      var buffer = [WCHAR](repeating: 0, count: 260)
      while true {
        let length = buffer.withUnsafeMutableBufferPointer {
          GetFinalPathNameByHandleW(
            handle,
            $0.baseAddress,
            DWORD($0.count),
            DWORD(VOLUME_NAME_DOS))
        }
        guard length > 0 else { return url }
        if Int(length) < buffer.count {
          let resolved = String(decoding: buffer.prefix(Int(length)), as: UTF16.self)
            .replacingOccurrences(of: "/", with: "\\")
          let uncPrefix = "\\\\?\\UNC\\"
          if resolved.range(of: uncPrefix, options: [.caseInsensitive, .anchored]) != nil {
            return URL(
              fileURLWithPath: "\\\\" + String(resolved.dropFirst(uncPrefix.count)),
              isDirectory: true)
          }
          let devicePrefix = "\\\\?\\"
          if resolved.range(of: devicePrefix, options: [.caseInsensitive, .anchored]) != nil {
            return URL(
              fileURLWithPath: String(resolved.dropFirst(devicePrefix.count)),
              isDirectory: true)
          }
          return URL(fileURLWithPath: resolved, isDirectory: true)
        }
        buffer = [WCHAR](repeating: 0, count: Int(length) + 1)
      }
    }
  #endif

  /// Where graphcode kept its state before this moved. Read only by the migration below.
  static var legacyURL: URL {
    legacyURL(
      applicationSupportDirectories: FileManager.default.urls(
        for: .applicationSupportDirectory,
        in: .userDomainMask),
      fallback: defaultURL)
  }

  static func legacyURL(
    applicationSupportDirectories: [URL],
    fallback: URL
  ) -> URL {
    guard let applicationSupport = applicationSupportDirectories.first else {
      return fallback
    }
    return applicationSupport.appendingPathComponent("graphcode", isDirectory: true)
  }

  public static var binDirectory: URL {
    url.appendingPathComponent("bin", isDirectory: true)
  }

  /// Call once at startup, before anything reads or writes. Migrates a pre-existing
  /// Application Support directory, then makes sure the directory exists.
  ///
  /// Both the daemon and the app call this, and both may start first, so it has to be
  /// safe to run concurrently and repeatedly — hence "move only when the destination is
  /// entirely absent" rather than any kind of merge.
  public static func prepare() {
    let environment = ProcessInfo.processInfo.environment
    let homeDirectory = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    prepare(
      environment: environment,
      homeDirectory: homeDirectory,
      legacy: legacyURL)
    ZmxLocator.warm()
  }

  /// The injectable startup path used by tests and by the process-wide entry point.
  static func prepare(
    environment: [String: String],
    homeDirectory: URL,
    legacy: URL
  ) {
    // No migration when someone has named the directory themselves: moving the legacy
    // Application Support folder into `~/.graphcode.dev` would empty the real location
    // into a scratch one, which is the opposite of what asking for a separate directory
    // means. Such a directory just starts empty.
    let overridden = overrideValue(in: environment) != nil
    let destination = url(environment: environment, homeDirectory: homeDirectory)
    prepare(destination: destination, legacy: overridden ? destination : legacy)
  }

  /// The real work, with both paths injected.
  ///
  /// Split out because the alternative is a test that calls the production entry point
  /// and moves the developer's actual `~/.graphcode` — which is not a hypothetical: an
  /// earlier version of the tests did exactly that, against a live daemon.
  static func prepare(destination: URL, legacy: URL) {
    migrateIfNeeded(from: legacy, to: destination)
    try? FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
  }

  /// Moves the old directory across, once, and only when there is nothing at the new
  /// path to conflict with.
  ///
  /// A move rather than a copy: two live copies of a graph, with a daemon writing one and
  /// a human reading the other, is a worse failure than either location alone. And it
  /// bails the moment `~/.graphcode` exists at all — a merge would have to decide which
  /// copy of a project's graph wins, and guessing wrong silently discards someone's
  /// loops.
  @discardableResult
  static func migrateIfNeeded(from source: URL, to destination: URL) -> Bool {
    let fileManager = FileManager.default

    guard !fileManager.fileExists(atPath: destination.path),
      fileManager.fileExists(atPath: source.path)
    else { return false }

    do {
      try fileManager.moveItem(at: source, to: destination)
      return true
    } catch {
      // Nothing useful to do from here — the daemon has no UI, and `prepare()` will
      // create an empty directory next, so graphcode starts clean rather than refusing
      // to run. The old directory is left untouched for a human to move by hand.
      return false
    }
  }

  private static func overrideValue(in environment: [String: String]) -> String? {
    let rawValue: String?
    #if os(Windows)
      if let exact = environment[environmentKey] {
        rawValue = exact
      } else {
        rawValue = environment
          .keys
          .sorted()
          .first(where: { $0.caseInsensitiveCompare(environmentKey) == .orderedSame })
          .flatMap { environment[$0] }
      }
    #else
      rawValue = environment[environmentKey]
    #endif

    guard let rawValue else { return nil }
    let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
    return value.isEmpty ? nil : value
  }

  private static func isAbsolutePath(_ path: String) -> Bool {
    if path.hasPrefix("/") {
      return true
    }
    #if os(Windows)
      if path.hasPrefix("\\") {
        return true
      }
      guard path.count >= 3 else { return false }
      let characters = Array(path)
      return characters[1] == ":" && (characters[2] == "\\" || characters[2] == "/")
    #else
      return false
    #endif
  }

  private static func expandTilde(_ path: String, homeDirectory: URL) -> String {
    guard path == "~" || path.hasPrefix("~/") || path.hasPrefix("~\\") else {
      return (path as NSString).expandingTildeInPath
    }
    let suffix = String(path.dropFirst()).trimmingCharacters(in: CharacterSet(charactersIn: "/\\"))
    return suffix.isEmpty
      ? homeDirectory.path
      : homeDirectory.appendingPathComponent(suffix, isDirectory: true).path
  }
}
