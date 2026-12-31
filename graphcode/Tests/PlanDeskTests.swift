import Darwin
import Foundation
import Testing

@testable import GraphcodeKit

private final class StandInRelay: PlanRelaying, @unchecked Sendable {
  private let lock = NSLock()
  private var said: [String] = []
  private var notify: (@Sendable (PlanNotice) -> Void)?
  var calls: [String] { lock.withLock { said } }

  func open(limit: Int, notify: @escaping @Sendable (PlanNotice) -> Void) async throws -> PlanPass {
    lock.withLock {
      said.append("open \(limit)")
      self.notify = notify
    }
    return PlanPass(address: "http://127.0.0.1:1/v1", key: "k")
  }
  func beginRun(_ key: String, limit: Int) async {
    lock.withLock { said.append("run \(key) \(limit)") }
  }
  func close(_ key: String) async { lock.withLock { said.append("close \(key)") } }
  func tell(_ notice: PlanNotice) { lock.withLock { notify }?(notice) }
}

/// A chat at the other end of the socket.
private final class Chat: Sendable {
  private let descriptor: Int32

  init?(_ path: String) {
    descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8)) }
    var patience = timeval(tv_sec: 5, tv_usec: 0)
    var noSignal: Int32 = 1
    setsockopt(
      descriptor, SOL_SOCKET, SO_RCVTIMEO, &patience, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(
      descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
    let isOpen = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
      }
    }
    if !isOpen {
      close(descriptor)
      return nil
    }
  }

  func write(_ text: String) {
    let data = Data(text.utf8)
    _ = data.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
  }

  /// The next answer, "" when the other side closed, `nil` when it says nothing for 5 seconds.
  /// Waits on a thread of its own: the desk needs the shared ones.
  func read() async -> String? {
    let descriptor = descriptor
    return await withCheckedContinuation { continuation in
      Thread.detachNewThread {
        var bytes = [UInt8](repeating: 0, count: 4096)
        let count = Darwin.read(descriptor, &bytes, bytes.count)
        let isSilent = count < 0 && errno == EAGAIN
        continuation.resume(
          returning: isSilent ? nil : String(decoding: bytes.prefix(max(count, 0)), as: UTF8.self))
      }
    }
  }

  func ask(_ text: String) async -> String? {
    write(text + "\n")
    return await read()
  }

  func end() { close(descriptor) }
}

private func socketPath() -> String {
  FileManager.default.temporaryDirectory
    .appendingPathComponent("p\(UInt32.random(in: .min ... .max)).sock").path
}

private func until(_ words: String, _ isTrue: () -> Bool) async throws {
  for _ in 0..<500 {
    if isTrue() { return }
    try await Task.sleep(for: .milliseconds(10))
  }
  Issue.record("never happened: \(words)")
}

@Suite(.timeLimit(.minutes(1)))
struct PlanDeskTests {
  private static let chat = UUID()

  private func desk(
    _ relay: StandInRelay, at path: String, isNod: Bool = true,
    account: ChatGPTAccount? = ChatGPTAccount(email: "a@b.c", canUsePlan: true)
  ) throws -> PlanDesk {
    try PlanDesk(
      path: path, relay: relay,
      rules: .init(
        isNod: { _ in isNod }, isChat: { $0 == Self.chat }, account: { account },
        tokenLimit: { 42 }))
  }

  private var ask: String { "{\"chat\":\"\(Self.chat.uuidString)\"}" }

  @Test
  func aKeyLivesAsLongAsItsConnection() async throws {
    let (relay, path) = (StandInRelay(), socketPath())
    let desk = try desk(relay, at: path)
    defer { desk.close() }
    let chat = try #require(Chat(path))
    #expect(await chat.ask(ask)?.contains("\"key\":\"k\"") == true)
    chat.write("{\"run\":true}\n")
    try await until("a new run") { relay.calls == ["open 42", "run k 42"] }
    relay.tell(PlanNotice(problem: .usedUp, until: Date(timeIntervalSince1970: 0)))
    let notice = try #require(await chat.read())
    #expect(notice.contains("usedUp") && notice.contains("1970-01-01T00:00:00Z"))
    chat.end()
    try await until("the key ends") { relay.calls.last == "close k" }
  }

  @Test
  func anotherProgramGetsNothing() async throws {
    let (relay, path) = (StandInRelay(), socketPath())
    let desk = try desk(relay, at: path, isNod: false)
    defer { desk.close() }
    let chat = try #require(Chat(path))
    #expect(await chat.ask(ask) == "")
    #expect(relay.calls.isEmpty)
    chat.end()
  }

  @Test
  func aChatThatIsGoneRaisesNoSignal() async throws {
    let path = socketPath()
    let desk = try PlanDesk(
      path: path, relay: StandInRelay(),
      rules: .init(
        isNod: { descriptor in
          var isQuiet: Int32 = 0
          var size = socklen_t(MemoryLayout<Int32>.size)
          getsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &isQuiet, &size)
          return isQuiet != 0
        }, isChat: { _ in true }, account: { nil }, tokenLimit: { 0 }))
    defer { desk.close() }
    let chat = try #require(Chat(path))
    #expect(await chat.ask("{\"account\":true}")?.contains("isSignedIn") == true)
    chat.end()
  }

  @Test
  func thisProgramIsNotNod() async throws {
    let path = socketPath()
    let desk = try PlanDesk(
      path: path, relay: StandInRelay(),
      rules: .init(isChat: { _ in true }, account: { nil }, tokenLimit: { 0 }))
    defer { desk.close() }
    let chat = try #require(Chat(path))
    #expect(await chat.ask(ask) == "")
    chat.end()
  }

  @Test(arguments: [
    "{\"signOut\":true}", "{\"signIn\":true}", "{}", "nonsense", "", "[1]", "{\"run\":true}",
    "{\"chat\":\"x\"}",
  ])
  func nothingElseIsOffered(message: String) async throws {
    let (relay, path) = (StandInRelay(), socketPath())
    let desk = try desk(relay, at: path)
    defer { desk.close() }
    let chat = try #require(Chat(path))
    #expect(await chat.ask(message) == "")
    #expect(relay.calls.isEmpty)
    chat.end()
  }

  @Test
  func aConnectionHasOneChat() async throws {
    let (relay, path) = (StandInRelay(), socketPath())
    let desk = try desk(relay, at: path)
    defer { desk.close() }
    let chat = try #require(Chat(path))
    _ = await chat.ask(ask)
    #expect(await chat.ask(ask) == "")
    try await until("the key ends") { relay.calls == ["open 42", "close k"] }
    chat.end()
  }

  @Test
  func whoCannotUseThePlanHearsWhy() async throws {
    let cases: [(ChatGPTAccount?, String, String)] = [
      (nil, ask, "signedOut"),
      (ChatGPTAccount(email: nil, canUsePlan: false), ask, "noPlan"),
      (nil, "{\"chat\":\"\(UUID().uuidString)\"}", "not_a_chat"),
      (nil, "{\"account\":true}", "\"isSignedIn\":false"),
    ]
    for (account, question, answer) in cases {
      let (relay, path) = (StandInRelay(), socketPath())
      let desk = try desk(relay, at: path, account: account)
      let chat = try #require(Chat(path))
      #expect(await chat.ask(question)?.contains(answer) == true, "\(answer)")
      #expect(relay.calls.isEmpty)
      chat.end()
      desk.close()
    }
  }

  @Test
  func tooLongALineEndsTheConnection() async throws {
    let path = socketPath()
    let desk = try desk(StandInRelay(), at: path)
    defer { desk.close() }
    let chat = try #require(Chat(path))
    chat.write(String(repeating: "x", count: 5000))
    #expect(await chat.read() == "")
    chat.end()
  }

  @Test
  func theSocketIsForThisPersonOnly() throws {
    let path = socketPath()
    let desk = try desk(StandInRelay(), at: path)
    var info = stat()
    #expect(stat(path, &info) == 0 && info.st_mode & 0o777 == 0o600)
    desk.close()
    #expect(!FileManager.default.fileExists(atPath: path))
  }

  @Test
  func theSwitchOpensAndClosesIt() async throws {
    let (relay, path) = (StandInRelay(), socketPath())
    let flag = URL(fileURLWithPath: path + ".on")
    defer { try? FileManager.default.removeItem(at: flag) }
    let made = StandInRelay()
    let service = PlanService(flag: flag) {
      Task { await made.beginRun("made", limit: 0) }
      return try self.desk(relay, at: path)
    }
    service.start(every: .milliseconds(20))
    defer { service.stop() }
    try await Task.sleep(for: .milliseconds(200))
    #expect(made.calls.isEmpty && Chat(path) == nil)

    #expect(FileManager.default.createFile(atPath: flag.path, contents: nil))
    try await until("it opens") { FileManager.default.fileExists(atPath: path) }
    let chat = try #require(Chat(path))
    _ = await chat.ask(ask)
    try FileManager.default.removeItem(at: flag)
    try await until("it closes") { relay.calls.last == "close k" }
    #expect(await chat.read() == "" && Chat(path) == nil)
    chat.end()
  }
}
