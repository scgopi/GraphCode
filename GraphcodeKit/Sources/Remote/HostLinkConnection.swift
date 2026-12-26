import Foundation

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

/// The Mac's end of one framed connection to a host's daemon.
///
/// A read blocks for as long as the host has nothing to say, on a thread of its own. The
/// descriptor is therefore only shut down while someone is using it, and closed by whoever
/// leaves last: its number could otherwise be reused under a reader that is still in
/// `read(2)`.
final class HostLinkConnection: @unchecked Sendable {
  private let descriptor: Int32
  private let writes = DispatchQueue(label: "dev.graphcode.host-link.writes")
  private let lock = NSLock()
  private var users = 0
  private var isClosing = false
  private var isClosed = false

  #if os(Windows)
    init(socket: URL, writeLimit: TimeInterval = 10) throws {
      throw FramedMessageIO.IOError.connectionClosed
    }

    func send(_ frame: Data, whenDone: @escaping @Sendable (Bool) -> Void) { whenDone(false) }
    func receive() async throws -> Data { throw FramedMessageIO.IOError.connectionClosed }
    func close() {}
  #else
    init(socket url: URL, writeLimit: TimeInterval = 10) throws {
      #if canImport(Darwin)
        descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
      #else
        descriptor = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
      #endif
      guard descriptor >= 0 else { throw FramedMessageIO.IOError.connectionClosed }
      var address = sockaddr_un()
      address.sun_family = sa_family_t(AF_UNIX)
      let fits = withUnsafeMutableBytes(of: &address.sun_path) { field -> Bool in
        guard url.path.utf8.count < field.count else { return false }
        field.copyBytes(from: url.path.utf8)
        return true
      }
      let connected =
        fits
        && withUnsafePointer(to: &address) {
          $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
          }
        }
      guard connected else {
        Self.closeDescriptor(descriptor)
        isClosed = true
        throw FramedMessageIO.IOError.connectionClosed
      }
      _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
      var limit = timeval(tv_sec: Int(writeLimit), tv_usec: 0)
      _ = setsockopt(
        descriptor, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
      #if canImport(Darwin)
        var noSignal: Int32 = 1
        _ = setsockopt(
          descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
      #endif
    }

    deinit { close() }

    /// Frames go out in the order this is called. `whenDone` says whether all of it went.
    func send(_ frame: Data, whenDone: @escaping @Sendable (Bool) -> Void) {
      guard enter() else { return whenDone(false) }
      writes.async { [self] in
        let sent = (try? FramedMessageIO.writeFrame(frame, to: descriptor)) != nil
        leave()
        whenDone(sent)
      }
    }

    func receive() async throws -> Data {
      guard enter() else { throw FramedMessageIO.IOError.connectionClosed }
      defer { leave() }
      return try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global().async { [descriptor] in
          continuation.resume(with: Result { try FramedMessageIO.readFrame(from: descriptor) })
        }
      }
    }

    /// Ends every read and write in progress. Safe to call more than once.
    func close() {
      let closeNow = lock.withLock { () -> Bool in
        guard !isClosing else { return false }
        isClosing = true
        guard !isClosed else { return false }
        _ = shutdown(descriptor, Int32(SHUT_RDWR))
        isClosed = users == 0
        return isClosed
      }
      if closeNow { Self.closeDescriptor(descriptor) }
    }

    private func enter() -> Bool {
      lock.withLock {
        guard !isClosing else { return false }
        users += 1
        return true
      }
    }

    private func leave() {
      let closeNow = lock.withLock { () -> Bool in
        users -= 1
        guard isClosing, users == 0, !isClosed else { return false }
        isClosed = true
        return true
      }
      if closeNow { Self.closeDescriptor(descriptor) }
    }

    private static func closeDescriptor(_ descriptor: Int32) {
      #if canImport(Darwin)
        _ = Darwin.close(descriptor)
      #else
        _ = Glibc.close(descriptor)
      #endif
    }
  #endif
}
