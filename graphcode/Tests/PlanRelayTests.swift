import Darwin
import Foundation
import Network
import Testing

@testable import GraphcodeKit

/// OpenAI as the relay sees it. Each request is answered by `answer`.
private final class StandInOpenAI: @unchecked Sendable {
  struct Request: Sendable {
    var head: PlanRequestHead
    var body: Data
  }

  typealias Answer = @Sendable (Request, Int, NWConnection) async -> Void

  private let lock = NSLock()
  private var seen: [Request] = []
  private var gone = 0
  private var listener: PlanListener?
  private let answer: Answer

  var requests: [Request] { lock.withLock { seen } }
  var left: Int { lock.withLock { gone } }

  init(_ answer: @escaping Answer) { self.answer = answer }

  func start() async throws -> URL {
    let listener = try await PlanListener.start { [weak self] connection in
      Task { await self?.serve(connection) }
    }
    self.listener = listener
    return try #require(URL(string: "http://127.0.0.1:\(listener.port)"))
  }

  deinit { listener?.cancel() }

  private func serve(_ connection: NWConnection) async {
    connection.start(queue: .global())
    var data = Data()
    while true {
      guard let more = await connection.read() else { return connection.cancel() }
      data += more
      guard let (head, rest) = try? PlanRequestHead.parse(data), rest.count >= head.length else {
        continue
      }
      let request = Request(head: head, body: rest)
      let number = lock.withLock {
        seen.append(request)
        return seen.count
      }
      connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in
        self.lock.withLock { self.gone += 1 }
      }
      return await answer(request, number, connection)
    }
  }
}

extension NWConnection {
  fileprivate func read() async -> Data? {
    await withCheckedContinuation { continuation in
      receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
        continuation.resume(returning: data)
      }
    }
  }

  fileprivate func write(_ text: String) async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      send(
        content: Data(text.utf8), completion: .contentProcessed { _ in continuation.resume() })
    }
  }

  fileprivate func answer(
    _ status: Int, _ body: String, type: String = "application/json", more: String = ""
  ) async {
    await write(
      "HTTP/1.1 \(status) Whatever\r\nContent-Type: \(type)\r\n\(more)"
        + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)")
    cancel()
  }

  fileprivate func events(_ tokens: Int) async {
    await answer(
      200,
      "data: {\"type\":\"response.output_text.delta\",\"delta\":\"hi\"}\n\n"
        + "data: {\"type\":\"response.completed\",\"response\":"
        + "{\"usage\":{\"total_tokens\":\(tokens)}}}\n\n", type: "text/event-stream")
  }
}

/// Collects what a callback says.
private final class Heard<Value: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private var values: [Value] = []
  var all: [Value] { lock.withLock { values } }
  func add(_ value: Value) { lock.withLock { values.append(value) } }
}

private func until(_ words: String, _ isTrue: () async -> Bool) async throws {
  for _ in 0..<1000 {
    if await isTrue() { return }
    try await Task.sleep(for: .milliseconds(10))
  }
  Issue.record("never happened: \(words)")
}

private func error(_ code: String, _ more: String = "") -> String {
  "{\"error\":{\"code\":\"\(code)\",\"message\":\"m\"\(more)}}"
}

private let model = "gpt-5.6-luna"

private struct Rig {
  let openAI: StandInOpenAI
  let relay: PlanRelay
  let pass: PlanPass
  let notices = Heard<PlanNotice>()
  let refreshes: Heard<String>

  init(
    limit: Int = 0, limits: PlanRelay.Limits = .init(), _ answer: @escaping StandInOpenAI.Answer
  ) async throws {
    openAI = StandInOpenAI(answer)
    let refreshes = Heard<String>()
    self.refreshes = refreshes
    relay = PlanRelay(
      token: { rejected in
        guard let rejected else { return ChatGPTSecret("the-token") }
        refreshes.add(rejected.value)
        return ChatGPTSecret("fresh-token")
      }, models: [model], service: try await openAI.start(), limits: limits)
    let notices = notices
    pass = try await relay.open(limit: limit) { notices.add($0) }
  }

  var port: UInt16 { UInt16(URL(string: pass.address)?.port ?? 0) }

  func text(
    _ target: String = "POST /v1/responses", key: String? = nil, body: String? = nil,
    more: String = ""
  ) -> String {
    let body = body ?? "{\"model\":\"\(model)\",\"input\":\"hello\"}"
    return "\(target) HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer \(key ?? pass.key)\r\n\(more)"
      + "Content-Length: \(body.utf8.count)\r\n\r\n\(body)"
  }

  /// Everything the relay says until it closes.
  func say(_ text: String) async -> String {
    let connection = connect()
    await connection.write(text)
    var all = Data()
    while let data = await connection.read() { all += data }
    connection.cancel()
    return String(decoding: all, as: UTF8.self)
  }

  func connect() -> NWConnection {
    let connection = NWConnection(
      host: "127.0.0.1", port: .init(rawValue: port) ?? .any, using: .tcp)
    connection.start(queue: .global())
    return connection
  }

  func ask(_ target: String = "POST /v1/responses", more: String = "") async -> String {
    await say(text(target, more: more))
  }
}

@Suite
struct PlanRequestTests {
  private func parse(_ text: String) throws -> PlanRequestHead? {
    try PlanRequestHead.parse(Data(text.utf8))?.head
  }

  @Test
  func aRequestIsReadAsItIs() throws {
    let text = "POST /v1/responses HTTP/1.1\r\nX-One: a: b \r\nContent-Length: 3\r\n\r\nabcd"
    let found = try #require(try PlanRequestHead.parse(Data(text.utf8)))
    #expect(found.head.method == "POST" && found.head.path == "/v1/responses")
    #expect(found.head["x-one"] == "a: b")
    #expect(found.head.length == 3)
    #expect(found.rest == Data("abcd".utf8))
    #expect(try parse("POST /v1/responses HTTP/1.1\r\nX-One: a") == nil)
  }

  @Test(arguments: [
    ("GET / HTTP/1.1\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\n", 400),
    ("GET / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n", 411),
    ("GET / HTTP/1.1\r\nContent-Length: -1\r\n\r\n", 400),
    ("GET / HTTP/1.1\r\nContent-Length: \r\n\r\n", 400),
    ("GET / HTTP/1.1\r\nContent-Length: 99999999999999999999999\r\n\r\n", 413),
    ("GET / HTTP/1.1\r\nContent-Length: 33554433\r\n\r\n", 413),
    ("GET / HTTP/1.1\r\nno colon\r\n\r\n", 400),
    ("GET / HTTP/1.1\r\nBad Name: 1\r\n\r\n", 400),
    ("GET / HTTP/1.1\r\nA: b\nAuthorization: c\r\n\r\n", 400),
    ("GET / HTTP/1.0\r\n\r\n", 400), ("GET  / HTTP/1.1\r\n\r\n", 400), ("\r\n\r\n", 400),
  ])
  func whatIsNotPlainIsRefused(text: String, status: Int) {
    #expect(throws: PlanRequestHead.Refusal(status: status)) { try parse(text) }
  }

  @Test
  func aHeadHasLimits() throws {
    let many = (0...100).map { "A\($0): b\r\n" }.joined()
    #expect(throws: PlanRequestHead.Refusal(status: 431)) {
      try parse("GET / HTTP/1.1\r\n\(many)\r\n")
    }
    let endless = "GET / HTTP/1.1\r\nA: " + String(repeating: "x", count: 65_536)
    #expect(throws: PlanRequestHead.Refusal(status: 431)) { try parse(endless) }
    #expect(throws: PlanRequestHead.Refusal(status: 431)) { try parse(endless + "\r\n\r\n") }
  }

  @Test
  func noBytesEndTheProcess() {
    var random = SystemRandomNumberGenerator()
    let real = Array(
      "POST /v1/responses HTTP/1.1\r\nHost: a\r\nContent-Length: 12\r\n\r\n{\"model\":\"x\"}".utf8)
    for round in 0..<20_000 {
      var bytes = real
      if round % 4 == 0 {
        bytes = (0..<Int.random(in: 0...200, using: &random)).map { _ in UInt8.random(in: 0...255) }
      } else {
        for _ in 0..<Int.random(in: 1...6, using: &random) {
          bytes[Int.random(in: 0..<bytes.count, using: &random)] = .random(in: 0...255)
        }
        bytes = Array(bytes.prefix(Int.random(in: 0...bytes.count, using: &random)))
      }
      let data = Data([0] + bytes).dropFirst()
      _ = try? PlanRequestHead.parse(data)
      _ = PlanJSON.topKeys(of: data)
      _ = PlanJSON.model(of: data)
    }
  }

  @Test
  func theModelIsTheOneOpenAIReads() {
    func model(_ text: String) -> String? { PlanJSON.model(of: Data(text.utf8)) }
    #expect(
      model(#"{"a":[{"model":"no"}],"model":"x","b":{"model":"no"},"c":"\"model\":"}"#) == "x")
    #expect(model(#"{"model":"x","model":"y"}"#) == nil)
    #expect(model(#"{"model":"x","mod\u0065l":"y"}"#) == nil)
    #expect(model(#"{"model":1}"#) == nil)
    #expect(model(#"[{"model":"x"}]"#) == nil)
    #expect(model("") == nil)
    #expect(
      PlanJSON.model(of: Data(#"{"model":"x"}"#.utf16.flatMap { [UInt8($0 & 255), 0] })) == nil)
  }

  @Test
  func aTimeIsTakenOnlyWhenItMakesSense() {
    let now = Date(timeIntervalSince1970: 1_000_000)
    func until(_ error: [String: Any], _ header: String? = nil) -> Date? {
      var error = error
      error["code"] = "subscription_sharing_usage_limit_exceeded"
      return PlanJSON.notice(status: 429, error: error, retryAfter: header, now: now)?.until
    }
    #expect(until(["resets_at": 1_000_060]) == now.addingTimeInterval(60))
    #expect(until(["resets_in_seconds": 90]) == now.addingTimeInterval(90))
    #expect(until([:], "30") == now.addingTimeInterval(30))
    for nonsense in ["-1", "nan", "inf", "1e300", "soon"] { #expect(until([:], nonsense) == nil) }
    #expect(until(["resets_at": 5]) == nil)
  }
}

@Suite(.timeLimit(.minutes(1)))
struct PlanRelayTests {
  @Test
  func theSignInIsPutOnAndTheRestStays() async throws {
    let rig = try await Rig { _, _, connection in await connection.events(7) }
    let body = "{\"model\": \"\(model)\",\n \"input\":\"é\"}"
    let said = await rig.say(
      rig.text(
        body: body,
        more: "User-Agent: graphcode_nod/1\r\noriginator: graphcode_nod\r\nCookie: a=b\r\n"))
    #expect(said.hasPrefix("HTTP/1.1 200 OK\r\n") && said.contains("\"delta\":\"hi\""))
    #expect(said.hasSuffix("0\r\n\r\n"))
    let request = try #require(rig.openAI.requests.first)
    #expect(request.head["authorization"] == "Bearer the-token")
    #expect(request.head["user-agent"] == "graphcode_nod/1")
    #expect(request.head["originator"] == "graphcode_nod")
    #expect(request.head["cookie"] == nil)
    #expect(request.body == Data(body.utf8))
    #expect(!request.head.headers.contains { $0.value.contains(rig.pass.key) })
    #expect(!said.contains("the-token"))
  }

  @Test
  func whatIsNotForThePlanNeverReachesOpenAI() async throws {
    let rig = try await Rig { _, _, connection in await connection.events(1) }
    let ask = rig.text(key: "wrong")
    #expect(await rig.say(ask).hasPrefix("HTTP/1.1 401"))
    for target in [
      "POST /v1/files", "GET /v1/responses", "POST /v1/responses?x=1", "POST /v1/../v1/responses",
      "DELETE /v1/models", "POST http://elsewhere/v1/responses",
    ] {
      #expect(await rig.ask(target).hasPrefix("HTTP/1.1 404"), "\(target)")
    }
    #expect(await rig.say(rig.text(body: "{\"model\":\"o9\"}")).hasPrefix("HTTP/1.1 400"))
    #expect(await rig.ask(more: "Content-Encoding: zstd\r\n").hasPrefix("HTTP/1.1 415"))
    #expect(rig.openAI.requests.isEmpty)
  }

  @Test
  func anAnswerComesAsItIsWritten() async throws {
    let rig = try await Rig { _, _, connection in
      await connection.write(
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n"
          + "data: one\n\n")
      try? await Task.sleep(for: .seconds(30))
      connection.cancel()
    }
    let began = ContinuousClock.now
    let connection = rig.connect()
    await connection.write(rig.text())
    var said = ""
    while !said.contains("data: one"), let data = await connection.read() {
      said += String(decoding: data, as: UTF8.self)
    }
    #expect(said.contains("data: one") && ContinuousClock.now - began < .seconds(15))
    connection.cancel()
    try await until("OpenAI hears that Codex went away") { rig.openAI.left == 1 }
  }

  @Test
  func anAnswerThatBreaksOffHasNoEnd() async throws {
    let rig = try await Rig { _, _, connection in
      await connection.write(
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: 500\r\n\r\n"
          + "data: one\n\n")
      try? await Task.sleep(for: .milliseconds(300))
      connection.cancel()
    }
    let said = await rig.ask()
    #expect(said.contains("data: one") && !said.hasSuffix("0\r\n\r\n"))
    #expect(rig.notices.all.map(\.problem) == [.unreachable])
  }

  @Test
  func aRefusedTokenIsRenewedOnce() async throws {
    let rig = try await Rig { request, _, connection in
      if request.head["authorization"] == "Bearer fresh-token" {
        await connection.events(1)
      } else {
        await connection.answer(401, error("expired"))
      }
    }
    #expect(await rig.ask().hasPrefix("HTTP/1.1 200"))
    #expect(rig.refreshes.all == ["the-token"])
    #expect(rig.openAI.requests.count == 2)
    #expect(rig.notices.all.isEmpty)
  }

  @Test(arguments: [
    (401, "subscription_sharing_invalid_user", PlanNotice.Problem.signedOut, 2),
    (403, "subscription_sharing_user_not_eligible", .notEligible, 1),
    (403, "chatpass_v2_scope_not_authorized", .noPlan, 1),
    (429, "subscription_sharing_usage_limit_exceeded", .usedUp, 1),
  ])
  func aLastWordIsNotAskedAgainInThisRun(
    status: Int, code: String, problem: PlanNotice.Problem, requests: Int
  ) async throws {
    let rig = try await Rig { _, _, connection in
      await connection.answer(status, error(code, ",\"resets_in_seconds\":60"))
    }
    for _ in 0..<4 { #expect(await rig.ask().hasPrefix("HTTP/1.1 \(status)")) }
    #expect(rig.openAI.requests.count == requests)
    #expect(rig.notices.all.map(\.problem) == [problem])
    #expect(rig.notices.all.first?.code == code)
    #expect(rig.notices.all.first?.until != nil)
    await rig.relay.beginRun(rig.pass.key, limit: 0)
    _ = await rig.ask()
    #expect(rig.openAI.requests.count == requests * 2)
  }

  @Test
  func aRefusalAfterTheStartIsHeardToo() async throws {
    let rig = try await Rig { _, _, connection in
      await connection.answer(
        200,
        "data: {\"type\":\"response.failed\",\"response\":"
          + error("subscription_sharing_usage_limit_exceeded") + "}\n\n",
        type: "text/event-stream")
    }
    #expect(await rig.ask().contains("response.failed"))
    #expect(rig.notices.all.map(\.problem) == [.usedUp])
    #expect(await rig.ask().hasPrefix("HTTP/1.1 429"))
    #expect(rig.openAI.requests.count == 1)
  }

  @Test
  func aRedirectIsNotFollowed() async throws {
    let elsewhere = StandInOpenAI { _, _, connection in await connection.events(1) }
    let address = try await elsewhere.start()
    let rig = try await Rig { _, _, connection in
      await connection.answer(307, "", more: "Location: \(address)/v1/responses\r\n")
    }
    let said = await rig.ask()
    #expect(said.hasPrefix("HTTP/1.1 502") && !said.contains("Location"))
    #expect(elsewhere.requests.isEmpty)
  }

  @Test
  func theTokenLimitHoldsForARun() async throws {
    let rig = try await Rig(limit: 100) { _, _, connection in await connection.events(60) }
    #expect(await rig.ask().hasPrefix("HTTP/1.1 200"))
    #expect(await rig.ask().hasPrefix("HTTP/1.1 200"))
    #expect(await rig.ask().hasPrefix("HTTP/1.1 429"))
    #expect(rig.openAI.requests.count == 2)
    #expect(rig.notices.all.map(\.problem) == [.tokenLimit])
    await rig.relay.beginRun(rig.pass.key, limit: 100)
    #expect(await rig.ask().hasPrefix("HTTP/1.1 200"))
  }

  @Test
  func whatNobodyCountedStillCounts() async throws {
    let rig = try await Rig(limit: 100) { _, _, connection in
      await connection.answer(200, "data: nothing\n\n", type: "text/event-stream")
    }
    let long = String(repeating: "x", count: 800)
    _ = await rig.say(rig.text(body: "{\"model\":\"\(model)\",\"input\":\"\(long)\"}"))
    #expect(await rig.ask().hasPrefix("HTTP/1.1 429"))
  }

  @Test
  func onlySoManyRequestsAtOnce() async throws {
    var limits = PlanRelay.Limits()
    limits.requestsPerChat = 2
    let rig = try await Rig(limits: limits) { _, _, _ in
      try? await Task.sleep(for: .seconds(30))
    }
    let waiting = [rig.connect(), rig.connect()]
    for connection in waiting { await connection.write(rig.text()) }
    try await until("both are under way") { rig.openAI.requests.count == 2 }
    #expect(await rig.ask().hasPrefix("HTTP/1.1 429"))
    for connection in waiting { connection.cancel() }
    try await until("both are over") { rig.openAI.left == 2 }
  }

  @Test
  func aKeyEndsWithItsChatAlsoInTheMiddleOfAnAnswer() async throws {
    let rig = try await Rig { _, _, connection in
      await connection.write(
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\ndata: one\n\n")
      try? await Task.sleep(for: .seconds(30))
    }
    // Another chat keeps the relay there.
    let other = try await rig.relay.open(limit: 0) { _ in }
    let open = Task { await rig.ask() }
    try await until("the answer began") { rig.openAI.requests.count == 1 }
    let began = ContinuousClock.now
    await rig.relay.close(rig.pass.key)
    #expect(!(await open.value).hasSuffix("0\r\n\r\n"))
    #expect(ContinuousClock.now - began < .seconds(5))
    try await until("OpenAI hears of it") { rig.openAI.left == 1 }
    #expect(await rig.ask().hasPrefix("HTTP/1.1 401"))
    #expect(rig.openAI.requests.count == 1)
    await rig.relay.close(other.key)
  }

  @Test
  func anOpenAIThatSaysNothingIsGivenUp() async throws {
    var limits = PlanRelay.Limits()
    limits.toBegin = .milliseconds(300)
    let rig = try await Rig(limits: limits) { _, _, _ in try? await Task.sleep(for: .seconds(30)) }
    let began = ContinuousClock.now
    #expect(await rig.ask().hasPrefix("HTTP/1.1 502"))
    #expect(ContinuousClock.now - began < .seconds(15))
    #expect(rig.notices.all.map(\.problem) == [.unreachable])
  }

  /// Said at once, without the body that was announced.
  @Test
  func aStrangerIsNotListenedToForLong() async throws {
    let rig = try await Rig { _, _, connection in await connection.events(1) }
    let announced =
      "POST /v1/responses HTTP/1.1\r\nAuthorization: Bearer no\r\nContent-Length: 9\r\n\r\n"
    #expect(await rig.say(announced).hasPrefix("HTTP/1.1 401"))
  }

  @Test
  func whoSaysNothingIsLeft() async throws {
    var limits = PlanRelay.Limits()
    limits.toRead = .milliseconds(300)
    let rig = try await Rig(limits: limits) { _, _, connection in await connection.events(1) }
    let silent = rig.connect()
    await silent.write("POST")
    #expect(await silent.read() == nil)
    try await until("it is gone") { await rig.relay.connectionCount == 0 }
  }

  @Test
  func onlySoManyConnectionsAtOnce() async throws {
    var limits = PlanRelay.Limits()
    limits.connections = 1
    let rig = try await Rig(limits: limits) { _, _, connection in await connection.events(1) }
    let silent = rig.connect()
    await silent.write("POST")
    try await until("the silent one is there") { await rig.relay.connectionCount == 1 }
    #expect(await rig.ask() == "")
    silent.cancel()
    try await until("it is gone") { await rig.relay.connectionCount == 0 }
    #expect(await rig.ask().hasPrefix("HTTP/1.1 200"))
  }

  @Test
  func aChatThatIsOverIsNotAdmitted() async throws {
    let rig = try await Rig { _, _, connection in await connection.events(1) }
    let isAdmitted = await rig.relay.admit(UUID(), key: "another", bytes: 1) {}
    guard case .no(let failure) = isAdmitted else {
      Issue.record("it was admitted")
      return
    }
    #expect(failure.status == 401)
  }

  @Test
  func aTokenThatStaysTheSameIsNotTriedAgain() async throws {
    let openAI = StandInOpenAI { _, _, connection in await connection.answer(401, error("no")) }
    let relay = PlanRelay(
      token: { _ in ChatGPTSecret("same") }, models: [model], service: try await openAI.start())
    let pass = try await relay.open(limit: 0) { _ in }
    var request = URLRequest(url: try #require(URL(string: pass.address + "/responses")))
    request.httpMethod = "POST"
    request.setValue("Bearer \(pass.key)", forHTTPHeaderField: "Authorization")
    request.httpBody = Data("{\"model\":\"\(model)\"}".utf8)
    let (_, response) = try await URLSession.shared.data(for: request)
    #expect((response as? HTTPURLResponse)?.statusCode == 401)
    #expect(openAI.requests.count == 1)
    await relay.close(pass.key)
  }

  @Test
  func onlyThisMacReachesIt() async throws {
    let rig = try await Rig { _, _, connection in await connection.events(1) }
    #expect(canConnect(to: rig.port))
    for address in otherAddresses() { #expect(!canConnect(to: rig.port, at: address)) }
  }

  @Test
  func itListensOnlyWhileThereIsAChat() async throws {
    let rig = try await Rig { _, _, connection in await connection.events(1) }
    #expect(await rig.relay.isListening)
    await rig.relay.close(rig.pass.key)
    #expect(await !rig.relay.isListening)
    let port = rig.port
    try await until("nothing answers there") { !canConnect(to: port) }
    let next = try await rig.relay.open(limit: 0) { _ in }
    #expect(next.key != rig.pass.key)
    await rig.relay.close(next.key)
  }

  @Test
  func brokenConnectionsLeaveNothingBehind() async throws {
    var limits = PlanRelay.Limits()
    limits.toRead = .milliseconds(500)
    let rig = try await Rig(limits: limits) { _, _, connection in await connection.events(1) }
    _ = await rig.ask()
    let before = descriptors()
    var random = SystemRandomNumberGenerator()
    for round in 0..<500 {
      let connection = rig.connect()
      let whole = Data(rig.text().utf8)
      let part = whole.prefix(Int.random(in: 0..<whole.count, using: &random))
      let junk = Data((0..<300).map { _ in UInt8.random(in: 0...255, using: &random) })
      await connection.write(String(decoding: round % 3 == 0 ? junk : Data(part), as: UTF8.self))
      if round % 5 == 0 { connection.forceCancel() } else { connection.cancel() }
    }
    try await until("they are all closed") { descriptors() <= before + 100 }
    #expect(await rig.ask().hasPrefix("HTTP/1.1 200"))
  }

  @Test
  func theLogHoldsNothingOfIt() async throws {
    let heard = Heard<String>()
    let tap = DaemonLog.shared.tap { heard.add($0) }
    defer { DaemonLog.shared.untap(tap) }
    let rig = try await Rig { _, number, connection in
      if number == 1 { return await connection.events(1) }
      await connection.answer(403, error("secret-words here"))
    }
    _ = await rig.say(rig.text(body: "{\"model\":\"\(model)\",\"input\":\"marked-question\"}"))
    _ = await rig.ask()
    try await until("both are logged") {
      heard.all.filter { $0.contains("plan") && $0.contains("status=") }.count >= 2
    }
    let log = heard.all.joined()
    for secret in ["the-token", rig.pass.key, "marked-question", "secret-words", "delta"] {
      #expect(!log.contains(secret), "\(secret)")
    }
  }

  private func canConnect(to port: UInt16, at host: String = "127.0.0.1") -> Bool {
    let descriptor = socket(AF_INET, SOCK_STREAM, 0)
    defer { close(descriptor) }
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr.s_addr = inet_addr(host)
    return withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
      }
    }
  }

  /// The addresses under which others see this Mac.
  private func otherAddresses() -> [String] {
    var first: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&first) == 0 else { return [] }
    defer { freeifaddrs(first) }
    return sequence(first: first, next: { $0?.pointee.ifa_next }).compactMap { entry in
      guard let address = entry?.pointee.ifa_addr, address.pointee.sa_family == AF_INET else {
        return nil
      }
      let number = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
        $0.pointee.sin_addr
      }
      let text = String(cString: inet_ntoa(number))
      return text.hasPrefix("127.") ? nil : text
    }
  }

  private func descriptors() -> Int {
    (0..<4096).filter { fcntl($0, F_GETFD) >= 0 }.count
  }
}
