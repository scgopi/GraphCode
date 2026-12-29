import CryptoKit
import Foundation
import Network
import Security
import Testing

@testable import GraphcodeKit

/// Stands in for OpenAI. Nothing in these tests leaves this Mac or knows a real account.
private actor StandIn {
  typealias Fields = [String: String]

  let clock: Box<Date>
  init(clock: Box<Date>) { self.clock = clock }

  private(set) var pages: [Fields] = []
  private(set) var exchanges: [Fields] = []
  private(set) var refreshes: [Fields] = []
  private(set) var revoked: [Fields] = []
  private var nonce = ""
  private var challenge = ""
  private var valid: Set<String> = []
  private var counter = 0

  var subject = "person-1"
  var code = "c0de"
  var claims: @Sendable (inout [String: Any]) -> Void = { _ in }
  var header: [String: String] = ["alg": "RS256", "kid": "k1"]
  var isForged = false
  var callback: @Sendable (inout Fields) -> Void = { _ in }
  var scope = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"
  var expiresIn = 3600.0
  /// The status and body of the next answers, instead of the usual ones.
  var troubles: [(path: String, status: Int, body: String)] = []
  var revocation = "https://auth.openai.com/api/accounts/oauth/revoke"
  var refreshDelay = Duration.zero

  private static let key = makeKey()
  private static let otherKey = makeKey()

  private static func makeKey() -> SecKey {
    let attributes: [CFString: Any] = [
      kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048,
    ]
    return SecKeyCreateRandomKey(attributes as CFDictionary, nil)!
  }

  func set(_ change: @Sendable (isolated StandIn) -> Void) { change(self) }

  /// The person agrees on OpenAI's page, and the browser goes back to GraphCode.
  func browse(_ page: URL) async throws {
    let fields = Self.fields(page.query() ?? "")
    pages.append(
      fields.merging(["at": page.absoluteString.prefix { $0 != "?" }.description]) { a, _ in a })
    nonce = fields["nonce"] ?? ""
    challenge = fields["code_challenge"] ?? ""
    var back = ["code": code, "state": fields["state"] ?? ""]
    if fields["client_id"] == "dynamic_agent_client" { back["client_id"] = "oaiapp_\(pages.count)" }
    callback(&back)
    var url = URLComponents(string: fields["redirect_uri"]!)!
    url.queryItems = back.map { .init(name: $0.key, value: $0.value) }
    _ = try await URLSession.shared.data(from: url.url!)
  }

  func answer(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
    let url = request.url!
    #expect(url.host() == "auth.openai.com" && url.scheme == "https")
    let fields = Self.fields(String(decoding: request.httpBody ?? Data(), as: UTF8.self))
    if let trouble = troubles.firstIndex(where: { url.path().hasSuffix($0.path) }) {
      let (_, status, body) = troubles.remove(at: trouble)
      if status == 0 { throw URLError(.notConnectedToInternet) }
      return Self.reply(url, status, Data(body.utf8))
    }
    switch url.path() {
    case "/.well-known/jwks.json":
      return Self.reply(url, 200, Self.jwks())
    case "/.well-known/openid-configuration":
      return Self.reply(url, 200, Data(#"{"revocation_endpoint":"\#(revocation)"}"#.utf8))
    case "/api/accounts/oauth/revoke":
      revoked.append(fields)
      return Self.reply(url, 200, Data())
    case "/api/accounts/oauth/token":
      if fields["grant_type"] == "authorization_code" {
        exchanges.append(fields)
        let made = Data(SHA256.hash(data: Data((fields["code_verifier"] ?? "").utf8))).base64URL
        guard made == challenge, fields["code"] == code else {
          return Self.reply(url, 400, Data(#"{"error":"invalid_grant"}"#.utf8))
        }
      } else {
        refreshes.append(fields)
        // As with OpenAI, each refresh token is good once.
        guard valid.remove(fields["refresh_token"] ?? "") != nil else {
          return Self.reply(url, 400, Data(#"{"error":{"code":"refresh_token_reused"}}"#.utf8))
        }
        try await Task.sleep(for: refreshDelay)
      }
      counter += 1
      valid.insert("refresh-\(counter)")
      let body: [String: Any] = [
        "access_token": "access-\(counter)", "refresh_token": "refresh-\(counter)",
        "id_token": idToken(audience: fields["client_id"] ?? ""), "token_type": "Bearer",
        "expires_in": expiresIn, "scope": scope,
      ]
      return Self.reply(url, 200, try JSONSerialization.data(withJSONObject: body))
    default:
      Issue.record("asked \(url.path())")
      return Self.reply(url, 404, Data())
    }
  }

  private func idToken(audience: String) -> String {
    let time = clock.value.timeIntervalSince1970
    var claims: [String: Any] = [
      "iss": "https://auth.openai.com", "sub": subject, "aud": audience, "exp": time + 3600,
      "iat": time, "nonce": nonce, "email": "a@example.com", "email_verified": true,
    ]
    self.claims(&claims)
    let parts = [header as [String: Any], claims].map {
      (try? JSONSerialization.data(withJSONObject: $0))!.base64URL
    }
    let signed = parts.joined(separator: ".")
    let signature =
      SecKeyCreateSignature(
        isForged ? Self.otherKey : Self.key, .rsaSignatureMessagePKCS1v15SHA256,
        Data(signed.utf8) as CFData, nil)! as Data
    return "\(signed).\(signature.base64URL)"
  }

  /// `SEQUENCE { INTEGER n, INTEGER e }` of a 2048 bit key: n after 9 bytes, e the last three.
  private static func jwks() -> Data {
    let der = SecKeyCopyExternalRepresentation(SecKeyCopyPublicKey(key)!, nil)! as Data
    let n = der.dropFirst(9).prefix(256)
    return Data(
      #"{"keys":[{"kty":"EC","kid":"k1"},{"kty":"RSA","kid":"k1","n":"\#(Data(n).base64URL)","e":"AQAB"}]}"#
        .utf8)
  }

  private static func reply(_ url: URL, _ status: Int, _ body: Data) -> (Data, HTTPURLResponse) {
    (body, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
  }

  private static func fields(_ text: String) -> Fields {
    var parts = URLComponents()
    parts.percentEncodedQuery = text
    return Dictionary(
      uniqueKeysWithValues: (parts.queryItems ?? []).map { ($0.name, $0.value ?? "") })
  }
}

private final class Box<Value: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: Value
  init(_ value: Value) { stored = value }
  var value: Value {
    get { lock.withLock { stored } }
    set { lock.withLock { stored = newValue } }
  }
}

private struct Rig {
  let openAI: StandIn
  let item = Box<Data?>(nil)
  let isFull = Box(false)
  let clock = Box(Date())
  let notes = Box<[String]>([])
  let vault: ChatGPTVault

  init() {
    let (item, isFull) = (item, isFull)
    openAI = StandIn(clock: clock)
    vault = ChatGPTVault(
      read: { item.value },
      write: { data, _ in
        if isFull.value { throw ChatGPTError.keychain(-1) }
        item.value = data
      },
      lockFile: FileManager.default.temporaryDirectory.appending(path: "chatgpt-\(UUID()).lock"))
  }

  /// Each is as another GraphCode process with the same Keychain.
  func session() -> ChatGPTSession {
    let (openAI, clock, notes) = (openAI, clock, notes)
    return ChatGPTSession(
      vault: vault, send: { try await openAI.answer($0) }, now: { clock.value }, pause: { _ in },
      note: { notes.value.append($0.map { "\($0)=\($1)" }.joined(separator: " ")) })
  }

  @discardableResult
  func signIn(_ session: ChatGPTSession, asNew: Bool = false) async throws -> ChatGPTAccount {
    let openAI = openAI
    return try await session.signIn(asNew: asNew, within: .seconds(10)) {
      try await openAI.browse($0)
    }
  }

  func pass(_ seconds: TimeInterval) { clock.value += seconds }
  var record: ChatGPTRecord? { try? vault.record() }
}

@Suite struct ChatGPTSignInTests {
  @Test func theFirstSignInRegistersAndIsKept() async throws {
    let rig = Rig()
    let session = rig.session()
    let account = try await rig.signIn(session)
    #expect(account == ChatGPTAccount(email: "a@example.com", canUsePlan: true))

    let page = try #require(await rig.openAI.pages.first)
    #expect(page["at"] == "https://auth.openai.com/api/accounts/authorize")
    #expect(page["client_id"] == "dynamic_agent_client")
    #expect(page["agent_name_hint"] == "GraphCode")
    #expect(page["ext_agent_host_id"]?.hasPrefix("urn:uuid:") == true)
    #expect(page["id_token_hint"] == nil)
    #expect(page["resource"] == "https://api.openai.com/v1")
    #expect(page["code_challenge_method"] == "S256")
    #expect(page["redirect_uri"]?.hasPrefix("http://127.0.0.1:") == true)
    #expect(page["redirect_uri"]?.hasSuffix("/auth/callback") == true)
    let exchange = try #require(await rig.openAI.exchanges.first)
    #expect(exchange["client_id"] == "oaiapp_1")
    #expect(exchange["redirect_uri"] == page["redirect_uri"])
    #expect(try await rig.session().accessToken().value == "access-1")
  }

  @Test func aClockThatIsHalfAMinuteSlowIsGoodEnough() async throws {
    let rig = Rig()
    await rig.openAI.set { $0.claims = { $0["iat"] = Date().timeIntervalSince1970 + 30 } }
    try await rig.signIn(rig.session())
    #expect(rig.record?.session != nil)
  }

  @Test func aLaterSignInKeepsTheClientAndTheMac() async throws {
    let rig = Rig()
    try await rig.signIn(rig.session())
    try await rig.signIn(rig.session())
    let pages = await rig.openAI.pages
    #expect(pages[1]["client_id"] == "oaiapp_1")
    #expect(pages[1]["agent_name_hint"] == nil)
    #expect(pages[1]["id_token_hint"] != nil)
    #expect(pages[1]["ext_agent_host_id"] == pages[0]["ext_agent_host_id"])
    #expect(pages[1]["state"] != pages[0]["state"] && pages[1]["nonce"] != pages[0]["nonce"])

    _ = try await rig.session().signOut()
    try await rig.signIn(rig.session())
    let last = try #require(await rig.openAI.pages.last)
    #expect(last["client_id"] == "oaiapp_1" && last["id_token_hint"] == nil)
  }

  private static let refused = (
    path: "/token", status: 400, body: #"{"error":"invalid_grant","error_description":"s3cret"}"#
  )

  @Test func aRefusedFirstCodeIsTriedAgainWithTheIssuedClient() async throws {
    let rig = Rig()
    await rig.openAI.set { $0.troubles = [Self.refused] }
    try await rig.signIn(rig.session())
    let pages = await rig.openAI.pages
    #expect(pages.map { $0["client_id"] } == ["dynamic_agent_client", "oaiapp_1"])
    #expect(pages[1]["agent_name_hint"] == nil && pages[1]["id_token_hint"] == nil)
    #expect(pages[1]["ext_agent_host_id"] == pages[0]["ext_agent_host_id"])
    for name in ["state", "nonce", "code_challenge"] { #expect(pages[1][name] != pages[0][name]) }
    #expect(rig.record?.registration?.clientID == "oaiapp_1")
    #expect(rig.record?.pendingClientID == nil)
    #expect(
      rig.notes.value == [
        "signin=started client=new", "signin=failed step=exchange code=invalid_grant",
        "signin=started client=issued", "signin=done plan=yes",
      ])
  }

  @Test func aSecondRefusalStopsWithTheReason() async throws {
    let rig = Rig()
    await rig.openAI.set { $0.troubles = [Self.refused, Self.refused, Self.refused] }
    await #expect(throws: ChatGPTError.refused("invalid_grant")) {
      try await rig.signIn(rig.session())
    }
    #expect(await rig.openAI.pages.count == 2)
    #expect(rig.record?.pendingClientID == nil && rig.record?.session == nil)
    let host = try #require(rig.record?.hostID)
    await rig.openAI.set { $0.troubles = [] }
    try await rig.signIn(rig.session())
    let last = try #require(await rig.openAI.pages.last)
    #expect(last["client_id"] == "dynamic_agent_client" && last["ext_agent_host_id"] == host)
  }

  @Test func anotherRefusalIsNotTriedAgainByItself() async throws {
    let rig = Rig()
    await rig.openAI.set {
      $0.troubles = [("/token", 400, #"{"error":{"code":null,"type":"invalid_request_error"}}"#)]
    }
    await #expect(throws: ChatGPTError.refused("invalid_request_error")) {
      try await rig.signIn(rig.session())
    }
    #expect(await rig.openAI.pages.count == 1)
    #expect(rig.record?.pendingClientID == "oaiapp_1")
    // A no in the browser says nothing against the client.
    await rig.openAI.set {
      $0.callback = { $0 = ["error": "access_denied", "state": $0["state"]!] }
    }
    await #expect(throws: ChatGPTError.declined) { try await rig.signIn(rig.session()) }
    #expect(rig.record?.pendingClientID == "oaiapp_1")
    await rig.openAI.set { $0.callback = { _ in } }
    try await rig.signIn(rig.session())
    #expect(await rig.openAI.pages.last?["client_id"] == "oaiapp_1")
  }

  @Test func aFailedSignInToAnotherAccountKeepsTheOneBefore() async throws {
    let rig = Rig()
    try await rig.signIn(rig.session())
    let before = rig.record
    await rig.openAI.set { $0.troubles = [Self.refused, Self.refused] }
    await #expect(throws: ChatGPTError.refused("invalid_grant")) {
      try await rig.signIn(rig.session(), asNew: true)
    }
    #expect(rig.record == before)
    #expect(try await rig.session().accessToken().value == "access-1")
  }

  @Test func theLogNamesTheStepAndNoValue() async throws {
    let rig = Rig()
    await rig.openAI.set {
      $0.callback = { $0 = ["error": "access_denied", "state": $0["state"]!] }
    }
    await #expect(throws: ChatGPTError.declined) { try await rig.signIn(rig.session()) }
    await rig.openAI.set {
      $0.callback = { _ in }
      $0.isForged = true
    }
    await #expect(throws: ChatGPTError.refused("signature")) {
      try await rig.signIn(rig.session())
    }
    await rig.openAI.set { $0.isForged = false }
    rig.isFull.value = true
    await #expect(throws: ChatGPTError.keychain(-1)) { try await rig.signIn(rig.session()) }
    #expect(
      rig.notes.value.filter { $0.contains("failed") } == [
        "signin=failed step=callback code=declined",
        "signin=failed step=identity code=signature",
        "signin=failed step=keychain code=keychain -1",
      ])
    let log = rig.notes.value.joined()
    for value in ["oaiapp", "c0de", "access-", "refresh-", "example.com", "http", "urn:"] {
      #expect(!log.contains(value), "\(value)")
    }
  }

  @Test func anotherAccountIsTakenOnlyWhenAskedFor() async throws {
    let rig = Rig()
    try await rig.signIn(rig.session())
    let before = rig.record
    await rig.openAI.set { $0.subject = "person-2" }
    await #expect(throws: ChatGPTError.anotherAccount) { try await rig.signIn(rig.session()) }
    #expect(rig.record == before)

    try await rig.signIn(rig.session(), asNew: true)
    #expect(rig.record?.registration?.subject == "person-2")
    #expect(rig.record?.registration?.clientID == "oaiapp_3")
    #expect(await rig.openAI.revoked.map { $0["client_id"] } == ["oaiapp_1"])
    #expect(await rig.openAI.pages.last?["id_token_hint"] == nil)
  }

  @Test func aCodeArrivesAsItWasGiven() async throws {
    let rig = Rig()
    await rig.openAI.set { $0.code = "a&b=c d%+/é" }
    try await rig.signIn(rig.session())
  }

  @Test(arguments: [
    #"{"access_token":"a","refresh_token":"r","id_token":"i","token_type":"mac","expires_in":9}"#,
    #"{"access_token":"","refresh_token":"r","id_token":"i","token_type":"Bearer","expires_in":9}"#,
    "<html>",
  ])
  func anAnswerWithoutAUsableTokenIsRefused(body: String) async throws {
    let rig = Rig()
    await rig.openAI.set { $0.troubles = [("/token", 200, body)] }
    await #expect(throws: ChatGPTError.refused("unreadable answer")) {
      try await rig.signIn(rig.session())
    }
  }

  @Test func onlyThisMacReachesTheCallback() async throws {
    let callback = try await ChatGPTCallback.listen(state: "s")
    defer { callback.close() }
    let page = try #require(URL(string: callback.redirectURI))
    let (_, reply) = try await URLSession.shared.data(from: page)
    #expect((reply as? HTTPURLResponse)?.statusCode == 404)
    // Listening on every address would answer here too.
    let other = try #require(URL(string: "http://[::1]:\(page.port ?? 0)/auth/callback"))
    await #expect(throws: URLError.self) { try await URLSession.shared.data(from: other) }
  }

  @Test func aSignInWithoutThePlanSaysSo() async throws {
    let rig = Rig()
    await rig.openAI.set { $0.scope = "openid profile email offline_access" }
    #expect(try await rig.signIn(rig.session()).canUsePlan == false)
  }

  @Test func aNoInTheBrowserKeepsNothing() async throws {
    let rig = Rig()
    await rig.openAI.set {
      $0.callback = {
        $0["code"] = nil
        $0["error"] = "access_denied"
      }
    }
    await #expect(throws: ChatGPTError.declined) { try await rig.signIn(rig.session()) }
    #expect(await rig.openAI.exchanges.isEmpty)
    #expect(rig.record?.session == nil && rig.record?.registration == nil)
  }

  @Test func anAnswerThatIsNotForUsIsNotHeard() async throws {
    let rig = Rig()
    await rig.openAI.set { $0.callback = { $0["state"] = "someone else's" } }
    let openAI = rig.openAI
    await #expect(throws: ChatGPTError.timedOut) {
      try await rig.session().signIn(within: .milliseconds(300)) { try await openAI.browse($0) }
    }
    #expect(await rig.openAI.exchanges.isEmpty)
    #expect(ChatGPTCallback.values(in: "/auth/callback?code=a&state=s", state: "s") != nil)
    for target in [
      "/callback?code=a&state=s", "/auth/callback?state=s", "/auth/callback?code=a",
      "/auth/callback?code=a&state=x&state=s", "/auth/callback?code=a&code=b&state=s",
    ] {
      #expect(ChatGPTCallback.values(in: target, state: "s") == nil, "\(target)")
    }
  }

  @Test func aClientThatIsNotOursIsRefused() async throws {
    let rig = Rig()
    await rig.openAI.set { $0.callback = { $0["client_id"] = nil } }
    await #expect(throws: ChatGPTError.refused("client")) { try await rig.signIn(rig.session()) }
    await rig.openAI.set { $0.callback = { $0["client_id"] = "dynamic_agent_client" } }
    await #expect(throws: ChatGPTError.refused("client")) { try await rig.signIn(rig.session()) }
    await rig.openAI.set { $0.callback = { _ in } }
    try await rig.signIn(rig.session())
    await rig.openAI.set { $0.callback = { $0["client_id"] = "oaiapp_other" } }
    await #expect(throws: ChatGPTError.refused("client")) { try await rig.signIn(rig.session()) }
  }

  @Test func anIdentityThatDoesNotHoldUpIsRefused() async throws {
    let cases: [(String, @Sendable (isolated StandIn) -> Void)] = [
      ("signature", { $0.isForged = true }),
      ("signature", { $0.header = ["alg": "RS256", "kid": "unknown"] }),
      ("signature kind", { $0.header = ["alg": "none"] }),
      ("signature kind", { $0.header = ["alg": "HS256", "kid": "k1"] }),
      ("issuer", { $0.claims = { $0["iss"] = "https://auth.example.com" } }),
      ("audience", { $0.claims = { $0["aud"] = "oaiapp_other" } }),
      ("audience", { $0.claims = { $0["aud"] = [$0["aud"]!, "oaiapp_other"] } }),
      ("time", { $0.claims = { $0["exp"] = Date().timeIntervalSince1970 - 90 } }),
      ("time", { $0.claims = { $0["iat"] = Date().timeIntervalSince1970 + 90 } }),
      ("nonce", { $0.claims = { $0["nonce"] = "old" } }),
      ("nonce", { $0.claims = { $0["nonce"] = nil } }),
      ("subject", { $0.claims = { $0["sub"] = "" } }),
    ]
    for (reason, change) in cases {
      let rig = Rig()
      await rig.openAI.set(change)
      await #expect(throws: ChatGPTError.refused(reason)) { try await rig.signIn(rig.session()) }
      #expect(rig.record?.session == nil && rig.record?.registration == nil)
    }
  }

  @Test func anEmailNobodyConfirmedIsNotShown() async throws {
    let rig = Rig()
    await rig.openAI.set { $0.claims = { $0["email_verified"] = false } }
    #expect(try await rig.signIn(rig.session()).email == nil)
  }
}

@Suite struct ChatGPTRefreshTests {
  @Test func manyAtOnceRefreshOnce() async throws {
    let rig = Rig()
    try await rig.signIn(rig.session())
    await rig.openAI.set { $0.refreshDelay = .milliseconds(100) }
    rig.pass(3400)
    let sessions = [rig.session(), rig.session(), rig.session()]
    let tokens = try await withThrowingTaskGroup(of: String.self) { group in
      for i in 0..<12 { group.addTask { try await sessions[i % 3].accessToken().value } }
      return try await group.reduce(into: Set<String>()) { $0.insert($1) }
    }
    #expect(tokens == ["access-2"])
    #expect(await rig.openAI.refreshes.count == 1)
    let refresh = try #require(await rig.openAI.refreshes.first)
    #expect(refresh["client_id"] == "oaiapp_1" && refresh["scope"] == nil)
    #expect(rig.record?.session?.refreshToken.value == "refresh-2")
  }

  @Test func aGoodTokenIsUsedAsItIs() async throws {
    let rig = Rig()
    let session = rig.session()
    try await rig.signIn(session)
    rig.pass(3200)
    #expect(try await session.accessToken().value == "access-1")
    #expect(await rig.openAI.refreshes.isEmpty)
  }

  @Test func aRejectedTokenIsReplacedOnce() async throws {
    let rig = Rig()
    let (one, two) = (rig.session(), rig.session())
    try await rig.signIn(one)
    let old = try await one.accessToken()
    #expect(try await one.accessToken(rejected: old).value == "access-2")
    #expect(try await two.accessToken(rejected: old).value == "access-2")
    #expect(await rig.openAI.refreshes.count == 1)
  }

  @Test func aCallerThatGoesAwayLosesNothing() async throws {
    let rig = Rig()
    let session = rig.session()
    try await rig.signIn(session)
    await rig.openAI.set { $0.refreshDelay = .milliseconds(200) }
    rig.pass(4000)
    let caller = Task { try await session.accessToken() }
    while await rig.openAI.refreshes.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
    caller.cancel()
    _ = try? await caller.value
    #expect(try await rig.session().accessToken().value == "access-2")
    #expect(await rig.openAI.refreshes.count == 1)
  }

  @Test func aRejectedTokenIsNotGivenAgain() async throws {
    let rig = Rig()
    let session = rig.session()
    try await rig.signIn(session)
    let old = try await session.accessToken()
    await rig.openAI.set { $0.troubles = [("/token", 503, "")] }
    await #expect(throws: ChatGPTError.unreachable) { try await session.accessToken(rejected: old) }
  }

  @Test func aLockThatStaysTakenIsNotWaitedForForever() async throws {
    let vault = Rig().vault
    let descriptor = open(vault.lockFile.path, O_CREAT | O_RDWR, 0o600)
    defer { close(descriptor) }
    #expect(flock(descriptor, LOCK_EX) == 0)
    await #expect(throws: ChatGPTError.busy) {
      try await vault.locked(patience: .milliseconds(120)) {}
    }
  }

  @Test func withoutAnswerAGoodTokenGoesOnAndNothingIsLost() async throws {
    let rig = Rig()
    let session = rig.session()
    try await rig.signIn(session)
    rig.pass(3400)
    for (status, body) in [(0, ""), (503, "{}"), (429, #"{"error":"invalid_grant"}"#)] {
      await rig.openAI.set { $0.troubles = [("/token", status, body)] }
      #expect(try await session.accessToken().value == "access-1")
    }
    rig.pass(300)
    await rig.openAI.set { $0.troubles = [("/token", 0, "")] }
    await #expect(throws: ChatGPTError.unreachable) { try await session.accessToken() }
    #expect(try await session.accessToken().value == "access-2")
  }

  @Test(arguments: [
    "invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired",
    "refresh_token_invalidated", "refresh_token_reused",
  ])
  func anEndedSignInIsForgottenButNotTheClient(code: String) async throws {
    let rig = Rig()
    let session = rig.session()
    try await rig.signIn(session)
    rig.pass(4000)
    await rig.openAI.set { $0.troubles = [("/token", 400, #"{"error":"\#(code)"}"#)] }
    await #expect(throws: ChatGPTError.ended) { try await session.accessToken() }
    #expect(rig.record?.session == nil)
    #expect(rig.record?.registration?.clientID == "oaiapp_1")
    await #expect(throws: ChatGPTError.signedOut) { try await session.accessToken() }
    #expect(try await session.account() == nil)
  }

  @Test func aRefusalThatIsNoEndKeepsTheSignIn() async throws {
    let rig = Rig()
    let session = rig.session()
    try await rig.signIn(session)
    rig.pass(4000)
    await rig.openAI.set {
      $0.troubles = [
        ("/token", 401, #"{"error":"invalid_client"}"#),
        ("/token", 400, #"{"error":"token refresh-1 is bad"}"#),
      ]
    }
    await #expect(throws: ChatGPTError.refused("invalid_client")) {
      try await session.accessToken()
    }
    await #expect(throws: ChatGPTError.refused("no reason given")) {
      try await session.accessToken()
    }
    #expect(try await session.accessToken().value == "access-2")
  }

  @Test(arguments: [
    (#""refresh_token_invalidated""#, " reason=refresh_token_invalidated"),
    (#""chatpass_v2_scope_not_authorized""#, " reason=chatpass_v2_scope_not_authorized"),
    (#""rt_AbCdEfGhIjKlMnOpQrStUvWxYz""#, " reason=withheld"),
    (#""rt_abcdefghijklmnopqrstuvwxyzabcd""#, " reason=withheld"),
    (#""ac_7f3k9q2m""#, " reason=withheld"),
    (#""rt_AbCdEfGh""#, " reason=withheld"),
    (#""eyJhbGciOiJSUzI1NiJ9.eyJzdWIiOiJwIn0.c2ln""#, " reason=withheld"),
    (#""invalid_gränt""#, " reason=withheld"),
    (#""the code c0de was used""#, " reason=withheld"), (#""""#, " reason=withheld"),
    ("7", ""), ("null", ""),
  ])
  func theReasonBesideARefusalIsLoggedButNoToken(sent: String, logged: String) async throws {
    let rig = Rig()
    await rig.openAI.set {
      $0.troubles = [("/token", 401, #"{"error":"invalid_client","error_reason":\#(sent)}"#)]
    }
    await #expect(throws: ChatGPTError.refused("invalid_client")) {
      try await rig.signIn(rig.session())
    }
    #expect(rig.notes.value.last == "signin=failed step=exchange code=invalid_client\(logged)")
  }

  @Test(arguments: ["rt_AbCdEfGhIjKlMnOpQrStUvWxYz", "ac_7f3k9q2m", "invalid__grant"])
  func aTokenInPlaceOfTheCodeIsNeitherShownNorLogged(sent: String) async throws {
    let rig = Rig()
    await rig.openAI.set { $0.troubles = [("/token", 400, #"{"error":"\#(sent)"}"#)] }
    await #expect(throws: ChatGPTError.refused("no reason given")) {
      try await rig.signIn(rig.session())
    }
    #expect(rig.notes.value.last == "signin=failed step=exchange code=no reason given")
  }

  @Test func aRefreshForSomeoneElseEndsTheSignIn() async throws {
    let rig = Rig()
    let session = rig.session()
    try await rig.signIn(session)
    rig.pass(4000)
    await rig.openAI.set { $0.subject = "person-2" }
    await #expect(throws: ChatGPTError.ended) { try await session.accessToken() }
    #expect(rig.record?.session == nil)
  }

  @Test func aRefreshTheKeychainDoesNotTakeIsKeptAndSavedLater() async throws {
    let rig = Rig()
    let session = rig.session()
    try await rig.signIn(session)
    rig.pass(4000)
    rig.isFull.value = true
    #expect(try await session.accessToken().value == "access-2")
    #expect(try await session.accessToken().value == "access-2")
    rig.isFull.value = false
    _ = try await session.accessToken()
    #expect(rig.record?.session?.refreshToken.value == "refresh-2")
  }
}

@Suite struct ChatGPTTwoProgramsTests {
  /// Another program renewed the sign-in, and the Keychain did not take it.
  private func aRefreshThatWasNotKept() async throws -> (
    Rig, app: ChatGPTSession, daemon: ChatGPTSession
  ) {
    let rig = Rig()
    let (app, daemon) = (rig.session(), rig.session())
    try await rig.signIn(app)
    rig.pass(4000)
    rig.isFull.value = true
    #expect(try await daemon.accessToken().value == "access-2")
    rig.isFull.value = false
    return (rig, app, daemon)
  }

  @Test func aSignOutInAnotherProgramStays() async throws {
    let (rig, app, daemon) = try await aRefreshThatWasNotKept()
    _ = try await app.signOut()
    #expect(try await daemon.account() == nil)
    await #expect(throws: ChatGPTError.signedOut) { try await daemon.accessToken() }
    #expect(rig.record != nil && rig.record?.session == nil)
    // The other program could not end this one: it did not know it.
    try await until("it ends at OpenAI") {
      await rig.openAI.revoked.contains { $0["token"] == "refresh-2" }
    }
  }

  @Test func anotherAccountIsNotReplacedByTheOldOne() async throws {
    let (rig, app, daemon) = try await aRefreshThatWasNotKept()
    await rig.openAI.set { $0.subject = "person-2" }
    try await rig.signIn(app, asNew: true)
    #expect(try await daemon.accessToken().value == "access-3")
    #expect(rig.record?.registration?.subject == "person-2")
  }

  @Test func aNewSignInToTheSameAccountIsNotEndedByTheOldOne() async throws {
    let (rig, app, daemon) = try await aRefreshThatWasNotKept()
    try await rig.signIn(app)
    #expect(try await daemon.accessToken().value == "access-3")
    try await Task.sleep(for: .milliseconds(50))
    #expect(await rig.openAI.revoked.isEmpty)
  }

  @Test func askingForTheAccountWritesNothing() async throws {
    let (rig, _, daemon) = try await aRefreshThatWasNotKept()
    let before = rig.item.value
    #expect(try await daemon.account() != nil)
    #expect(rig.item.value == before)
    #expect(try await daemon.accessToken().value == "access-2")
    #expect(rig.record?.session?.refreshToken.value == "refresh-2")
  }

  @Test func whatWasNotKeptIsRenewedAndStillNotLost() async throws {
    let (rig, _, daemon) = try await aRefreshThatWasNotKept()
    rig.isFull.value = true
    rig.pass(4000)
    #expect(try await daemon.accessToken().value == "access-3")
    rig.isFull.value = false
    #expect(try await daemon.accessToken().value == "access-3")
    #expect(rig.record?.session?.refreshToken.value == "refresh-3")
  }

  private func until(_ words: String, _ isTrue: () async -> Bool) async throws {
    for _ in 0..<500 {
      if await isTrue() { return }
      try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("never happened: \(words)")
  }
}

@Suite struct ChatGPTSignOutTests {
  @Test func signingOutEndsItThereAndHere() async throws {
    let rig = Rig()
    let session = rig.session()
    try await rig.signIn(session)
    #expect(try await session.signOut() == .revoked)
    let sent = try #require(await rig.openAI.revoked.first)
    #expect(
      sent == ["token": "refresh-1", "token_type_hint": "refresh_token", "client_id": "oaiapp_1"])
    #expect(rig.record?.session == nil && rig.record?.registration != nil)
    #expect(try await session.signOut() == .revoked)
    #expect(await rig.openAI.revoked.count == 1)
  }

  @Test func itIsTriedAgainAndThenSaidThatNobodyConfirmed() async throws {
    let rig = Rig()
    let session = rig.session()
    try await rig.signIn(session)
    await rig.openAI.set { $0.troubles = [("/revoke", 500, ""), ("/revoke", 0, "")] }
    #expect(try await session.signOut() == .revoked)

    try await rig.signIn(session)
    await rig.openAI.set {
      $0.troubles = Array(repeating: ("/revoke", 500, ""), count: 3)
    }
    #expect(try await session.signOut() == .notConfirmed)
    #expect(rig.record?.session == nil)
  }

  @Test(arguments: [
    "https://auth.example.com/revoke", "http://auth.openai.com/revoke",
    "https://auth.openai.com:8443/revoke", "https://a@auth.openai.com/revoke",
  ])
  func aTokenGoesToNoOtherAddress(address: String) async throws {
    let rig = Rig()
    let session = rig.session()
    try await rig.signIn(session)
    await rig.openAI.set { $0.revocation = address }
    #expect(try await session.signOut() == .notConfirmed)
    #expect(await rig.openAI.revoked.isEmpty)
  }
}

@Suite struct ChatGPTSecrecyTests {
  @Test func aPrintedTokenShowsNothing() throws {
    let secret = ChatGPTSecret("tok-123")
    let session = ChatGPTRecord.Session(
      accessToken: secret, refreshToken: secret, idToken: secret, expiresAt: .now, scopes: [])
    var dumped = ""
    dump(session, to: &dumped)
    for text in ["\(session)", String(reflecting: session), dumped, "\(secret)"] {
      #expect(!text.contains("tok-123"))
    }
    #expect(
      try JSONDecoder().decode(ChatGPTSecret.self, from: JSONEncoder().encode(secret)) == secret)
  }

  /// macOS sometimes does not hand out the access list of an item, whoever made it and however
  /// often it is asked. A new item then gets a look of its own; a list that was read always counts.
  @Test func theKeychainItemIsOursAlone() throws {
    for _ in 0..<10 {
      do { return try lookAtAnItemOfOurs() } catch is NoAccessList { continue }
    }
    Issue.record("macOS handed out no access list for ten items")
  }

  private struct NoAccessList: Error {}

  /// An item that any program can read is left there first, as a program could do it.
  private func lookAtAnItemOfOurs() throws {
    let service = "app.graphcode.nod.test-\(UUID())"
    let vault = ChatGPTVault.keychain(service: service, lockFile: URL(filePath: "/dev/null"))
    let query: [CFString: Any] = [
      kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: "chatgpt",
    ]
    defer { SecItemDelete(query as CFDictionary) }
    let planted = Process()
    planted.executableURL = URL(filePath: "/usr/bin/security")
    planted.arguments = ["add-generic-password", "-A", "-s", service, "-a", "chatgpt", "-w", "x"]
    try planted.run()
    planted.waitUntilExit()
    try #require(planted.terminationStatus == 0)
    let isPlantedOpen = try isOpenToAll(query)
    #expect(isPlantedOpen)

    let record = ChatGPTRecord(hostID: "urn:uuid:1")
    try vault.save(record, isNew: true)
    let isOursOpen = try isOpenToAll(query)
    #expect(!isOursOpen)
    #expect(try vault.record() == record)
    try vault.save(ChatGPTRecord(hostID: "urn:uuid:2"))
    #expect(try vault.record()?.hostID == "urn:uuid:2")
    let isOursOpenLater = try isOpenToAll(query)
    #expect(!isOursOpenLater)
  }

  private func isOpenToAll(_ query: [CFString: Any]) throws -> Bool {
    var search = query
    search[kSecReturnRef] = true
    var found: CFTypeRef?
    try #require(SecItemCopyMatching(search as CFDictionary, &found) == errSecSuccess)
    let reference = unsafeDowncast(try #require(found), to: SecKeychainItem.self)
    var access: SecAccess?
    let copied = SecKeychainItemCopyAccess(reference, &access)
    if copied == errSecNoAccessForItem { throw NoAccessList() }
    try #require(copied == errSecSuccess)
    let lists =
      SecAccessCopyMatchingACLList(try #require(access), kSecACLAuthorizationDecrypt) as? [SecACL]
    return try #require(lists).contains { list in
      var programs: CFArray?
      var words: CFString?
      var prompt = SecKeychainPromptSelector()
      SecACLCopyContents(list, &programs, &words, &prompt)
      return programs == nil
    }
  }

  @Test func aRedirectIsNotFollowed() async throws {
    let paths = Box<[String]>([])
    let listener = try NWListener(using: .tcp)
    listener.newConnectionHandler = { connection in
      connection.start(queue: .global())
      connection.receive(minimumIncompleteLength: 1, maximumLength: 9000) { data, _, _, _ in
        paths.value += [
          String(decoding: data ?? Data(), as: UTF8.self).split(separator: " ")[1].description
        ]
        let head =
          "HTTP/1.1 307 Moved\r\nLocation: /elsewhere\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        connection.send(
          content: Data(head.utf8), completion: .contentProcessed { _ in connection.cancel() })
      }
    }
    listener.start(queue: .global())
    defer { listener.cancel() }
    while listener.port == nil || listener.port == .any {
      try await Task.sleep(for: .milliseconds(10))
    }
    var request = URLRequest(url: URL(string: "http://127.0.0.1:\(listener.port!)/token")!)
    request.httpMethod = "POST"
    request.httpBody = Data("refresh_token=x".utf8)
    let (_, response) = try await ChatGPTSession.request(request)
    #expect(response.statusCode == 307)
    #expect(paths.value == ["/token"])
  }
}

@Suite(.timeLimit(.minutes(1))) struct AccountDeskTests {
  private func path() -> String {
    FileManager.default.temporaryDirectory
      .appendingPathComponent("a\(UInt32.random(in: .min ... .max)).sock").path
  }

  @Test func theAppSignsInAndOut() async throws {
    let (rig, path) = (Rig(), path())
    let desk = try AccountDesk(path: path, session: rig.session(), isApp: { _ in true })
    defer { desk.close() }
    let client = ChatGPTClient.at(path)
    #expect(try await client.account() == nil)

    let openAI = rig.openAI
    let account = try await client.signIn(false) { try? await openAI.browse($0) }
    #expect(account == ChatGPTAccount(email: "a@example.com", canUsePlan: true))
    #expect(try await client.account() == account)

    _ = try await client.signIn(true) { try? await openAI.browse($0) }
    #expect(
      await openAI.pages.map { $0["client_id"] }
        == Array(repeating: "dynamic_agent_client", count: 2))

    #expect(try await client.signOut() == .revoked)
    #expect(try await client.account() == nil)
    #expect(await openAI.revoked.count == 2)
  }

  @Test func anotherProgramMayNotAsk() async throws {
    let (rig, path) = (Rig(), path())
    try await rig.signIn(rig.session())
    let desk = try AccountDesk(path: path, session: rig.session(), isApp: { _ in false })
    defer { desk.close() }
    let client = ChatGPTClient.at(path)
    await #expect(throws: ChatGPTError.noService) { try await client.account() }
    await #expect(throws: ChatGPTError.noService) { try await client.signOut() }
    #expect(rig.record?.session != nil)
    #expect(await rig.openAI.revoked.isEmpty)
  }

  @Test func withoutGraphcodedItSaysSo() async {
    await #expect(throws: ChatGPTError.noService) { try await ChatGPTClient.at(path()).account() }
  }

  @Test func aNoInTheBrowserComesThrough() async throws {
    let (rig, path) = (Rig(), path())
    let desk = try AccountDesk(path: path, session: rig.session(), isApp: { _ in true })
    defer { desk.close() }
    let openAI = rig.openAI
    await openAI.set { $0.callback = { $0 = ["error": "access_denied", "state": $0["state"]!] } }
    let browse: @Sendable (URL) async -> Void = { try? await openAI.browse($0) }
    await #expect(throws: ChatGPTError.declined) {
      try await ChatGPTClient.at(path).signIn(false, browse)
    }
  }

  @Test func whoCancelsIsNotSignedIn() async throws {
    let (rig, path) = (Rig(), path())
    let desk = try AccountDesk(path: path, session: rig.session(), isApp: { _ in true })
    defer { desk.close() }
    let (openAI, opened) = (rig.openAI, Box<URL?>(nil))
    let signIn = Task { try await ChatGPTClient.at(path).signIn(false) { opened.value = $0 } }
    while opened.value == nil { try await Task.sleep(for: .milliseconds(5)) }
    signIn.cancel()
    await #expect(throws: CancellationError.self) { try await signIn.value }
    // graphcoded stops waiting for the browser too, so an answer finds nobody.
    for _ in 0..<100 {
      try await Task.sleep(for: .milliseconds(10))
      do { try await openAI.browse(opened.value!) } catch { break }
    }
    #expect(rig.record?.session == nil && rig.record?.registration == nil)
    await #expect(throws: URLError.self) { try await openAI.browse(opened.value!) }
  }

  @Test func aSecondQuestionEndsTheConnection() async throws {
    let (rig, path) = (Rig(), path())
    let desk = try AccountDesk(path: path, session: rig.session(), isApp: { _ in true })
    defer { desk.close() }
    let line = PlanLine(try #require(PlanSocket.connect(to: path)), longest: 32_768)
    line.send(AccountDesk.Asked(signIn: true))
    var heard = 0
    for await _ in line.received {
      heard += 1
      line.send(AccountDesk.Asked(account: true))
    }
    #expect(heard == 1)
  }

  @Test(arguments: ["http://auth.openai.com/x", "https://example.com/x", "file:///x"])
  func aPageThatIsNotOpenAIsStaysClosed(page: String) async throws {
    let path = path()
    let socket = try PlanSocket(
      path: path, admits: { _ in true },
      serve: { line in
        line.send(AccountDesk.Reply(page: URL(string: page)))
        for await _ in line.received {}
      })
    defer { socket.close() }
    let opened = Box(false)
    let open: @Sendable (URL) async -> Void = { _ in opened.value = true }
    await #expect(throws: ChatGPTError.noService) {
      try await ChatGPTClient.at(path).signIn(false, open)
    }
    #expect(!opened.value)
  }

  /// The app's own test build runs inside the app. Any other program is a stranger.
  @Test func onlyTheAppIsTheApp() async throws {
    let (rig, path) = (Rig(), path())
    let desk = try AccountDesk(path: path, session: rig.session())
    defer { desk.close() }
    let isHeard = await (try? ChatGPTClient.at(path).signOut()) != nil
    #expect(isHeard == (Bundle.main.bundleIdentifier == PlanPeer.app))
  }

  @Test func everyReasonSurvivesTheWay() throws {
    let all: [ChatGPTError] = [
      .signedOut, .ended, .declined, .timedOut, .anotherAccount, .unreachable, .busy, .noService,
      .refused("x"), .keychain(-25308),
    ]
    for error in all {
      let sent = try JSONEncoder().encode(AccountDesk.Reply(error))
      #expect(try JSONDecoder().decode(AccountDesk.Reply.self, from: sent).error == error)
    }
  }
}
