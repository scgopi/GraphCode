#if os(macOS)
  import Foundation

  /// Where GraphCode signs the person in to ChatGPT and out again: `chatgpt.sock`. graphcoded
  /// does it, because a Keychain item opens without a question only for the program that made it.
  /// Only the app may ask. What it hears is the page to open and whose account it is, no token.
  final class AccountDesk: PlanDoor {
    struct Asked: Codable {
      var account: Bool?
      var signIn: Bool?
      var asNew: Bool?
      var signOut: Bool?
    }

    struct Reply: Codable {
      var page: URL?
      var account: Account?
      /// Whether OpenAI confirmed that the sign-in ended.
      var isRevoked: Bool?
      var problem: String?
      var code: String?
    }

    struct Account: Codable {
      var isSignedIn: Bool
      var email: String?
      var canUsePlan: Bool
    }

    static var path: String {
      SupportDirectory.url.appendingPathComponent("chatgpt.sock").path
    }

    private let socket: PlanSocket

    init(
      path: String, session: ChatGPTSession,
      isApp: @escaping @Sendable (Int32) -> Bool = PlanPeer.isApp
    ) throws {
      socket = try PlanSocket(path: path, admits: isApp) { line in
        var work: Task<Void, Never>?
        for await data in line.received {
          // One thing for each connection: a second word ends it, and a sign-in with it.
          guard work == nil, let asked = try? JSONDecoder().decode(Asked.self, from: data) else {
            break
          }
          work = Task {
            line.send(await Self.answer(asked, session) { line.send(Reply(page: $0)) })
          }
        }
        work?.cancel()
      }
    }

    func close() { socket.close() }

    private static func answer(
      _ asked: Asked, _ session: ChatGPTSession, open: @escaping @Sendable (URL) -> Void
    ) async -> Reply {
      do {
        if asked.signIn == true {
          return Reply(
            account: Account(try await session.signIn(asNew: asked.asNew ?? false, open: open)))
        }
        if asked.signOut == true {
          return Reply(isRevoked: try await session.signOut() == .revoked)
        }
        if asked.account == true { return Reply(account: Account(try await session.account())) }
        return Reply(ChatGPTError.refused("question"))
      } catch let error as ChatGPTError {
        return Reply(error)
      } catch {
        return Reply(.unreachable)
      }
    }
  }

  extension AccountDesk.Account {
    init(_ account: ChatGPTAccount?) {
      self.init(
        isSignedIn: account != nil, email: account?.email, canUsePlan: account?.canUsePlan ?? false)
    }

    var value: ChatGPTAccount? {
      isSignedIn ? ChatGPTAccount(email: email, canUsePlan: canUsePlan) : nil
    }
  }

  extension AccountDesk.Reply {
    init(_ error: ChatGPTError) {
      switch error {
      case .signedOut: problem = "signedOut"
      case .ended: problem = "ended"
      case .declined: problem = "declined"
      case .timedOut: problem = "timedOut"
      case .anotherAccount: problem = "anotherAccount"
      case .unreachable: problem = "unreachable"
      case .busy: problem = "busy"
      case .noService: problem = "noService"
      case .refused(let reason): (problem, code) = ("refused", reason)
      case .keychain(let status): (problem, code) = ("keychain", String(status))
      }
    }

    var error: ChatGPTError? {
      switch problem {
      case nil: return nil
      case "signedOut": return .signedOut
      case "ended": return .ended
      case "declined": return .declined
      case "timedOut": return .timedOut
      case "anotherAccount": return .anotherAccount
      case "unreachable": return .unreachable
      case "busy": return .busy
      case "noService": return .noService
      case "keychain": return .keychain(code.flatMap(OSStatus.init) ?? errSecInternalError)
      default: return .refused(code ?? "")
      }
    }
  }
#endif
