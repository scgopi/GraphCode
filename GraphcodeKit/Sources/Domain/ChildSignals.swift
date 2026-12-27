import Foundation

#if canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

extension Process {
  /// `run()`, for every process graphcode starts on Linux. `Tools/linux/tests/process-launch.test.sh`
  /// refuses the plain one.
  ///
  /// Foundation resets nothing for the child on Linux. A child started from a Swift task or a
  /// Dispatch queue has their mask, with HUP, INT, TERM and CHLD blocked: a shell never hears
  /// that its own child ended and waits for ever.
  public func runWithOpenSignals() throws {
    #if os(Linux)
      var open = sigset_t()
      var mask = sigset_t()
      sigemptyset(&open)
      // The mask belongs to the thread, so nothing may suspend before it is back.
      pthread_sigmask(SIG_SETMASK, &open, &mask)
      defer { pthread_sigmask(SIG_SETMASK, &mask, nil) }
      freeOnceEnded()
    #endif
    try run()
  }

  #if os(Linux)
    /// Foundation on Linux lets go of an ended process, its environment included, only in
    /// `waitUntilExit()`. It returns at once there: the handler is called after the end. A
    /// process without a handler is left to its caller, who waits: two at a time would race.
    private func freeOnceEnded() {
      guard let handler = terminationHandler else { return }
      terminationHandler = { process in
        handler(process)
        process.waitUntilExit()
      }
    }
  #endif
}

public enum ChildSignals {
  /// Ignores a signal in this process, and on Linux not in its children: they inherit an
  /// ignored signal, but one with a handler starts at its default.
  public static func ignoreHere(_ number: Int32) {
    #if os(Linux)
      signal(number) { _ in }
    #elseif !os(Windows)
      signal(number, SIG_IGN)
    #endif
  }
}
