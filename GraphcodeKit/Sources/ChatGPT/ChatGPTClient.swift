#if os(macOS)
  import Foundation

  /// The app's side of `AccountDesk`.
  public struct ChatGPTClient: Sendable {
    public var account: @Sendable () async throws -> ChatGPTAccount?
    /// `open` shows OpenAI's page. Cancelling the task ends the sign-in.
    public var signIn:
      @Sendable (_ asNew: Bool, _ open: @escaping @Sendable (URL) async -> Void) async throws ->
        ChatGPTAccount
    public var signOut: @Sendable () async throws -> ChatGPTSignOut

    public init(
      account: @escaping @Sendable () async throws -> ChatGPTAccount?,
      signIn:
        @escaping @Sendable (Bool, @escaping @Sendable (URL) async -> Void) async throws ->
        ChatGPTAccount,
      signOut: @escaping @Sendable () async throws -> ChatGPTSignOut
    ) {
      self.account = account
      self.signIn = signIn
      self.signOut = signOut
    }

    public static var live: ChatGPTClient { at(AccountDesk.path) }

    static func at(_ path: String) -> ChatGPTClient {
      ChatGPTClient(
        account: { try await ask(.init(account: true), at: path).account?.value },
        signIn: { asNew, open in
          let reply = try await ask(.init(signIn: true, asNew: asNew), at: path, open: open)
          guard let account = reply.account?.value else { throw ChatGPTError.signedOut }
          return account
        },
        signOut: {
          try await ask(.init(signOut: true), at: path).isRevoked == true
            ? .revoked : .notConfirmed
        })
    }

    private static func ask(
      _ asked: AccountDesk.Asked, at path: String,
      open: @escaping @Sendable (URL) async -> Void = { _ in }
    ) async throws -> AccountDesk.Reply {
      guard let descriptor = PlanSocket.connect(to: path) else { throw ChatGPTError.noService }
      let line = PlanLine(descriptor, longest: 32_768)
      defer { line.close() }
      line.send(asked)
      return try await withTaskCancellationHandler {
        for await data in line.received {
          guard let reply = try? JSONDecoder().decode(AccountDesk.Reply.self, from: data) else {
            break
          }
          if let page = reply.page {
            guard page.scheme == "https", page.host() == ChatGPTService.authorize.host() else {
              break
            }
            await open(page)
            continue
          }
          if let error = reply.error { throw error }
          return reply
        }
        try Task.checkCancellation()
        throw ChatGPTError.noService
      } onCancel: {
        line.close()
      }
    }
  }
#endif
