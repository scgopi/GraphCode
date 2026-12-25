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

  /// After a failure the file may hold all of `data`, some of it or none.
  static func append(_ data: Data, to url: URL) throws {
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: data)
    try flush(handle)
  }

  static func sync(_ url: URL) throws {
    let handle = try FileHandle(forUpdating: url)
    defer { try? handle.close() }
    try flush(handle)
  }

  private static func flush(_ handle: FileHandle) throws {
    #if os(Windows)
      try handle.synchronize()
    #else
      guard flush(handle.fileDescriptor) else {
        throw Failure(description: "could not flush: \(String(cString: strerror(errno)))")
      }
    #endif
  }

  #if !os(Windows)
    /// On macOS `fsync`, which is also what `FileHandle.synchronize` calls, stops at the
    /// drive's own cache, and a power cut empties that. Some volumes, network ones mostly,
    /// do not support the full flush.
    private static func flush(_ descriptor: Int32) -> Bool {
      #if canImport(Darwin)
        if fcntl(descriptor, F_FULLFSYNC) == 0 { return true }
      #endif
      return fsync(descriptor) == 0
    }
  #endif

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
      guard flush(descriptor) else { throw failure("sync", url) }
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
