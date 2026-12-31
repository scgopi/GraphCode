#if os(macOS)
  import Foundation

  /// Where a chat asks graphcoded for the plan: `nod-plan.sock`. One line of JSON each way at a
  /// time, one chat for each connection, and the chat's key lives as long as the connection.
  /// Signing in and out is not offered here.
  final class PlanDesk: PlanDoor {
    struct Rules: Sendable {
      var isNod: @Sendable (_ descriptor: Int32) -> Bool = PlanPeer.isNod
      var isChat: @Sendable (UUID) async -> Bool
      var account: @Sendable () async throws -> ChatGPTAccount?
      var tokenLimit: @Sendable () -> Int
    }

    private struct Asked: Decodable {
      var account: Bool?
      var chat: UUID?
      var run: Bool?
    }

    private struct Reply: Encodable {
      var account: ChatGPTState?
      var pass: PlanPass?
      var notice: PlanNotice?
    }

    private struct ChatGPTState: Encodable {
      var isSignedIn: Bool
      var canUsePlan: Bool
    }

    private let socket: PlanSocket

    init(path: String, relay: any PlanRelaying, rules: Rules) throws {
      socket = try PlanSocket(path: path, admits: rules.isNod) { line in
        var key: String?
        for await data in line.received {
          guard let asked = try? JSONDecoder().decode(Asked.self, from: data) else { break }
          if asked.account == true {
            let account = try? await rules.account()
            line.send(
              Reply(
                account: .init(
                  isSignedIn: account != nil, canUsePlan: account?.canUsePlan ?? false)))
          } else if asked.run == true, let key {
            await relay.beginRun(key, limit: rules.tokenLimit())
          } else if let chat = asked.chat, key == nil {
            let reply = await Self.open(chat, relay, rules) { line.send(Reply(notice: $0)) }
            key = reply.pass?.key
            line.send(reply)
          } else {
            break
          }
        }
        if let key { await relay.close(key) }
      }
    }

    /// Ends every chat's key with it.
    func close() { socket.close() }

    private static func open(
      _ chat: UUID, _ relay: any PlanRelaying, _ rules: Rules,
      notify: @escaping @Sendable (PlanNotice) -> Void
    ) async -> Reply {
      guard await rules.isChat(chat) else {
        return Reply(notice: PlanNotice(problem: .refused, code: "not_a_chat"))
      }
      do {
        guard let account = try await rules.account() else {
          return Reply(notice: PlanNotice(problem: .signedOut))
        }
        guard account.canUsePlan else { return Reply(notice: PlanNotice(problem: .noPlan)) }
        return Reply(pass: try await relay.open(limit: rules.tokenLimit(), notify: notify))
      } catch let error as ChatGPTError {
        return Reply(notice: PlanNotice(error))
      } catch {
        return Reply(notice: PlanNotice(problem: .unavailable, code: "relay"))
      }
    }
  }
#endif
