#if os(macOS)
  import Foundation
  import Security

  /// Where the sign-in is kept: one Keychain item, and a lock that all GraphCode processes
  /// of this person share, because each refresh ends the token before it.
  struct ChatGPTVault: Sendable {
    var read: @Sendable () throws -> Data?
    /// `isNew` makes the item anew instead of writing into the one that is there.
    var write: @Sendable (_ data: Data, _ isNew: Bool) throws -> Void
    var lockFile: URL

    static let live = ChatGPTVault.keychain(
      service: NodSettings.keychainService,
      lockFile: FileManager.default.homeDirectoryForCurrentUser
        .appending(path: "Library/Application Support/GraphCode/chatgpt.lock"))

    static func keychain(service: String, lockFile: URL) -> ChatGPTVault {
      let query: @Sendable () -> [CFString: Any] = {
        [
          kSecClass: kSecClassGenericPassword, kSecAttrService: service,
          kSecAttrAccount: "chatgpt",
        ]
      }
      return ChatGPTVault(
        read: {
          var search = query()
          search[kSecReturnData] = true
          var item: CFTypeRef?
          let status = SecItemCopyMatching(search as CFDictionary, &item)
          if status == errSecItemNotFound { return nil }
          guard status == errSecSuccess else { throw ChatGPTError.keychain(status) }
          return item as? Data
        },
        write: { data, isNew in
          if isNew {
            // Any program can leave an item of this name that everyone may read, and writing
            // into it would keep it open. An item of our own can be read by us alone.
            let deleted = SecItemDelete(query() as CFDictionary)
            guard deleted == errSecSuccess || deleted == errSecItemNotFound else {
              throw ChatGPTError.keychain(deleted)
            }
            var add = query()
            add[kSecValueData] = data
            add[kSecAttrLabel] = "GraphCode ChatGPT"
            add[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlock
            let added = SecItemAdd(add as CFDictionary, nil)
            guard added == errSecSuccess else { throw ChatGPTError.keychain(added) }
          } else {
            let updated = SecItemUpdate(
              query() as CFDictionary, [kSecValueData: data] as CFDictionary)
            guard updated == errSecSuccess else { throw ChatGPTError.keychain(updated) }
          }
        },
        lockFile: lockFile)
    }

    func record() throws -> ChatGPTRecord? {
      try read().flatMap { try? Self.decoder.decode(ChatGPTRecord.self, from: $0) }
    }

    func save(_ record: ChatGPTRecord, isNew: Bool = false) throws {
      try write(Self.encoder.encode(record), isNew)
    }

    /// Runs `body` while no other process changes the sign-in.
    func locked<T: Sendable>(
      patience: Duration = .seconds(90), _ body: @Sendable () async throws -> T
    ) async throws -> T {
      try FileManager.default.createDirectory(
        at: lockFile.deletingLastPathComponent(), withIntermediateDirectories: true)
      let descriptor = open(lockFile.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
      guard descriptor >= 0 else { throw ChatGPTError.busy }
      defer { close(descriptor) }
      let deadline = ContinuousClock.now + patience
      while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
        guard ContinuousClock.now < deadline else { throw ChatGPTError.busy }
        try await Task.sleep(for: .milliseconds(50))
      }
      return try await body()
    }

    private static let decoder = JSONDecoder()
    private static let encoder = JSONEncoder()
  }
#endif
