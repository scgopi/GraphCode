import Foundation

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif os(Windows)
  import WinSDK
#endif

/// File writes that are on the disk when they return, or throw.
enum DurableFile {
  struct Failure: Error, CustomStringConvertible {
    let description: String
  }

  /// Puts `data` at `url` in one step. The new bytes reach the disk before they take the
  /// name, so a crash leaves the old file or the new one, never a part of either.
  ///
  /// The temporary name is fixed: one writer per file, and a crash leaves at most one
  /// leftover, which the next write replaces.
  static func replace(_ url: URL, with data: Data) throws {
    let directory = url.deletingLastPathComponent()
    let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).partial")
    try data.write(to: temporary)
    try sync(temporary)
    try rename(temporary, to: url)
    try syncDirectory(directory)
  }

  static func append(_ data: Data, to url: URL) throws {
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    let end = try handle.seekToEnd()
    do {
      try handle.write(contentsOf: data)
      try handle.synchronize()
    } catch {
      // Left in place, half a record would run into the next one.
      try handle.truncate(atOffset: end)
      throw error
    }
  }

  static func sync(_ url: URL) throws {
    let handle = try FileHandle(forUpdating: url)
    defer { try? handle.close() }
    try handle.synchronize()
  }

  static func createDirectory(_ url: URL) throws {
    guard !FileManager.default.fileExists(atPath: url.path) else { return }
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    try syncDirectory(url.deletingLastPathComponent())
  }

  /// A rename is only as durable as the directory that records it. Windows has no such
  /// call; `MOVEFILE_WRITE_THROUGH` covers it there.
  static func syncDirectory(_ url: URL) throws {
    #if !os(Windows)
      let descriptor = open(url.path, O_RDONLY | O_CLOEXEC)
      guard descriptor >= 0 else { throw failure("open", url) }
      defer { close(descriptor) }
      guard fsync(descriptor) == 0 else { throw failure("sync", url) }
    #endif
  }

  private static func rename(_ source: URL, to destination: URL) throws {
    #if os(Windows)
      let moved = source.path.withCString(encodedAs: UTF16.self) { from in
        destination.path.withCString(encodedAs: UTF16.self) { to in
          MoveFileExW(from, to, DWORD(MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH))
        }
      }
      guard moved else {
        throw Failure(
          description: "could not replace \(destination.lastPathComponent): \(GetLastError())")
      }
    #elseif canImport(Darwin)
      guard Darwin.rename(source.path, destination.path) == 0 else {
        throw failure("replace", destination)
      }
    #else
      guard Glibc.rename(source.path, destination.path) == 0 else {
        throw failure("replace", destination)
      }
    #endif
  }

  #if !os(Windows)
    private static func failure(_ verb: String, _ url: URL) -> Failure {
      Failure(
        description:
          "could not \(verb) \(url.lastPathComponent): \(String(cString: strerror(errno)))")
    }
  #endif
}
