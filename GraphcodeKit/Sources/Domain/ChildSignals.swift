import Foundation

#if canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// What a child process gets of this process's signal handling.
///
/// Foundation's `Process` resets nothing on Linux. A child started from a Swift task or a
/// Dispatch queue has their mask, with HUP, INT, TERM and CHLD blocked: a shell never hears
/// that its own child ended and waits for ever. An ignored signal stays ignored too.
extension Process {
  /// `run()`, for every process graphcode starts. `Tools/linux/tests/process-launch.test.sh`
  /// refuses the plain one.
  public func runWithOpenSignals() throws {
    try run()
  }
}

public enum ChildSignals {
  /// Ignores a signal in this process only.
  public static func ignoreHere(_ number: Int32) {
    #if !os(Windows)
      signal(number, SIG_IGN)
    #endif
  }
}
