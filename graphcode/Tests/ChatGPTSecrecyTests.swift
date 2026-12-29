import Foundation
import Network
import Security
import Testing
import os

@testable import GraphcodeKit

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
    let paths = OSAllocatedUnfairLock(initialState: [String]())
    let listener = try NWListener(using: .tcp)
    listener.newConnectionHandler = { connection in
      connection.start(queue: .global())
      connection.receive(minimumIncompleteLength: 1, maximumLength: 9000) { data, _, _, _ in
        let path = String(decoding: data ?? Data(), as: UTF8.self).split(separator: " ")[1]
        paths.withLock { $0.append(String(path)) }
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
    #expect(paths.withLock { $0 } == ["/token"])
  }
}
