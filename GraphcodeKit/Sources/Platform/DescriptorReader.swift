#if !os(Windows)
  import Foundation

  #if canImport(Darwin)
    import Darwin
  #elseif canImport(Glibc)
    import Glibc
  #elseif canImport(Musl)
    import Musl
  #endif

  /// Owns a descriptor, passes on what arrives on it, and closes it once.
  ///
  /// On Linux it polls on a thread of its own. Neither `readabilityHandler` nor a Dispatch
  /// source is safe there: when the far end hangs up, Dispatch frees its record of the
  /// descriptor on the handler's queue, without a lock, while its manager thread may be
  /// using it. That kills the process.
  final class DescriptorReader: @unchecked Sendable {
    private let descriptor: Int32
    private let companion: Int32
    // Recursive: the handler may stop its own reader, or drop the last owner that does.
    private let lock = NSRecursiveLock()
    private var isStopped = false
    private var onData: ((Data) -> Void)?
    #if canImport(Darwin)
      private let handle: FileHandle
      private let closing = NSLock()
      private var isClosed = false
    #else
      private var wakeUp: [Int32] = [-1, -1]
      private var isPolled = false
    #endif

    init(owning descriptor: Int32, companion: Int32 = -1) {
      self.descriptor = descriptor
      self.companion = companion
      #if canImport(Darwin)
        handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
      #endif
    }

    /// Reads a copy, so `handle` can be closed at once.
    convenience init(copying handle: FileHandle) {
      self.init(owning: fcntl(handle.fileDescriptor, F_DUPFD_CLOEXEC, 0))
    }

    deinit { stop() }

    /// `onData` is not called after `finish()` or `stop()` returned. Whoever starts a reader
    /// stops it: until then it keeps itself.
    func start(_ onData: @escaping (Data) -> Void) {
      lock.withLock {
        guard !isStopped, self.onData == nil else { return }
        self.onData = onData
        #if canImport(Darwin)
          handle.readabilityHandler = { [weak self] handle in
            guard let self else { return }
            self.lock.withLock {
              guard !self.isStopped else { return }
              let data = handle.availableData
              if data.isEmpty { handle.readabilityHandler = nil } else { self.onData?(data) }
            }
          }
        #else
          guard pipe(&wakeUp) == 0 else { return }
          for end in wakeUp { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
          isPolled = true
          Thread { self.pollUntilStopped() }.start()
        #endif
      }
    }

    /// Passes on what is already there, without waiting for more, and stops.
    func finish() {
      lock.withLock {
        guard !isStopped else { return }
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        while case .data(let data) = readOnce() { onData?(data) }
        #if canImport(Darwin)
          isStopped = true
          onData = nil
        #else
          stop()
        #endif
      }
      #if canImport(Darwin)
        closeHandle()
      #endif
    }

    #if canImport(Darwin)
      func stop() {
        lock.withLock {
          isStopped = true
          onData = nil
        }
        closeHandle()
      }

      /// Through the handle, which knows then that its number is gone, and not under the
      /// lock: a handler that is still running may want it.
      private func closeHandle() {
        guard
          closing.withLock({
            defer { isClosed = true }
            return !isClosed
          })
        else { return }
        handle.readabilityHandler = nil
        try? handle.close()
        closeDescriptor(companion)
      }
    #else
      /// Only asks the reading thread, which closes: a number that is still polled must not
      /// become another file.
      func stop() {
        lock.withLock {
          guard !isStopped else { return }
          isStopped = true
          onData = nil
          if isPolled {
            _ = systemWrite(wakeUp[1])
          } else {
            closeDescriptor(descriptor)
            closeDescriptor(companion)
          }
        }
      }
    #endif

    /// Writes to the far end of a terminal. Not under the lock, as it can wait for its reader.
    func write(_ data: Data) {
      let copy = lock.withLock { isStopped ? -1 : fcntl(descriptor, F_DUPFD_CLOEXEC, 0) }
      guard copy >= 0 else { return }
      try? FileHandle(fileDescriptor: copy, closeOnDealloc: true).write(contentsOf: data)
    }

    private enum Step {
      case data(Data)
      case later
      case end
    }

    private func readOnce() -> Step {
      var buffer = [UInt8](repeating: 0, count: 8192)
      while true {
        let count = buffer.withUnsafeMutableBytes { systemRead(descriptor, $0) }
        if count > 0 { return .data(Data(buffer[0..<count])) }
        if count < 0, errno == EINTR { continue }
        // A terminal on Linux ends with EIO when its far end is gone.
        return count < 0 && errno == EAGAIN ? .later : .end
      }
    }

    #if !canImport(Darwin)
      private func pollUntilStopped() {
        var states = [
          pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0),
          pollfd(fd: wakeUp[0], events: Int16(POLLIN), revents: 0),
        ]
        while true {
          guard poll(&states, nfds_t(states.count), -1) > 0 else { continue }
          let isOver = lock.withLock { () -> Bool in
            guard !isStopped else { return true }
            guard states[0].revents != 0 else { return false }
            switch readOnce() {
            case .data(let data): onData?(data)
            case .later: break
            // Poll skips a negative number, so a hang-up is not reported again and again.
            case .end: states[0].fd = -1
            }
            return isStopped
          }
          if isOver { break }
        }
        closeDescriptor(descriptor)
        closeDescriptor(companion)
        for end in wakeUp { closeDescriptor(end) }
      }
    #endif
  }

  private func systemRead(_ descriptor: Int32, _ buffer: UnsafeMutableRawBufferPointer) -> Int {
    read(descriptor, buffer.baseAddress, buffer.count)
  }

  private func systemWrite(_ descriptor: Int32) -> Int { write(descriptor, "x", 1) }

  private func closeDescriptor(_ descriptor: Int32) {
    guard descriptor >= 0 else { return }
    _ = close(descriptor)
  }
#endif
