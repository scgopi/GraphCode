import Foundation

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

#if canImport(Darwin) || canImport(Glibc)
  /// A wait for a client, on a thread of its own: a quiet client is waited for as long as it is
  /// connected, and the shared dispatch pool has 64 threads for the whole program.
  enum ReaderThread {
    /// A frame is read into the heap, so the thread needs far less than the usual 512 KB.
    static let stackBytes = 128 * 1024

    static func run<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
      try await withCheckedThrowingContinuation { continuation in
        let thread = Thread { continuation.resume(with: Result { try body() }) }
        thread.stackSize = stackBytes
        thread.name = "graphcode.client"
        thread.start()
      }
    }
  }

  extension FramedMessageIO {
    public static func nextFrame(from fileDescriptor: Int32) async throws -> Data {
      try await ReaderThread.run { try readFrame(from: fileDescriptor) }
    }
  }

  /// How many clients a daemon serves at a time. launchd gives it 256 open files, and its loops
  /// need some of them too.
  public final class ClientPlaces: @unchecked Sendable {
    public static let most = 128

    private let most: Int
    private let lock = NSLock()
    private var taken = 0

    public init(most: Int = ClientPlaces.most) { self.most = most }

    /// Nil when every place is taken.
    public func take() -> Place? {
      lock.withLock {
        guard taken < most else { return nil }
        taken += 1
        return Place(self)
      }
    }

    private func giveBack() { lock.withLock { taken -= 1 } }

    /// Given back once, however often that is asked.
    public final class Place: @unchecked Sendable {
      private let lock = NSLock()
      private var places: ClientPlaces?

      fileprivate init(_ places: ClientPlaces) { self.places = places }

      public func leave() {
        let held = lock.withLock {
          defer { places = nil }
          return places
        }
        held?.giveBack()
      }

      deinit { leave() }
    }

    private var refused: [Int32] = []

    /// Tells a client that there is no place. A new socket takes these few bytes without a wait.
    ///
    /// The line is closed a second later: a client whose question meets a closed one fails before
    /// it reads why. In a flood the oldest goes at once, so that these cost no more than 16 files.
    public func refuse(_ fileDescriptor: Int32) {
      let event = DaemonEvent.errorOccurred(
        "graphcoded already serves \(most) clients. Nothing was applied; close some of them and "
          + "try again.")
      if let frame = try? JSONEncoder().encode(event) {
        try? FramedMessageIO.writeFrame(frame, to: fileDescriptor)
      }
      let oldest = lock.withLock {
        refused.append(fileDescriptor)
        return refused.count > 16 ? refused.removeFirst() : nil
      }
      if let oldest { close(oldest) }
      DispatchQueue.global().asyncAfter(deadline: .now() + 1) { self.hangUp(on: fileDescriptor) }
    }

    /// A number that was closed as the oldest may be another client's by now.
    private func hangUp(on fileDescriptor: Int32) {
      let isOpen = lock.withLock {
        guard let index = refused.firstIndex(of: fileDescriptor) else { return false }
        refused.remove(at: index)
        return true
      }
      if isOpen { close(fileDescriptor) }
    }
  }
#endif
