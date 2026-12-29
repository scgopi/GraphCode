#if os(macOS)
  import Foundation

  /// A token that stays out of logs: printing or dumping it shows nothing of it.
  public struct ChatGPTSecret: Codable, Equatable, Sendable, CustomStringConvertible,
    CustomDebugStringConvertible, CustomReflectable
  {
    public let value: String

    public init(_ value: String) { self.value = value }
    public init(from decoder: Decoder) throws {
      value = try decoder.singleValueContainer().decode(String.self)
    }
    public func encode(to encoder: Encoder) throws {
      var container = encoder.singleValueContainer()
      try container.encode(value)
    }

    public var description: String { "(secret)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: []) }
  }

  /// What the Keychain item holds, all of it in one piece so that no half of a refresh is kept.
  struct ChatGPTRecord: Codable, Equatable, Sendable {
    /// This Mac, as OpenAI tells it from the person's other computers. Not a secret.
    var hostID: String
    /// Kept after a sign-out: the next sign-in to the same account uses it again.
    var registration: Registration?
    /// The client OpenAI issued to a sign-in that has not succeeded yet. The next one goes on
    /// with it instead of registering GraphCode once more.
    var pendingClientID: String?
    var session: Session?

    struct Registration: Codable, Equatable, Sendable {
      var clientID: String
      var subject: String
      var email: String?
    }

    struct Session: Codable, Equatable, Sendable {
      var accessToken: ChatGPTSecret
      var refreshToken: ChatGPTSecret
      var idToken: ChatGPTSecret
      var expiresAt: Date
      var scopes: Set<String>
    }
  }

  /// What the person may see of their sign-in.
  public struct ChatGPTAccount: Equatable, Sendable {
    public var email: String?
    /// Whether they agreed that Nod uses their plan. A sign-in without it is of no use to Codex.
    public var canUsePlan: Bool

    public init(email: String?, canUsePlan: Bool) {
      self.email = email
      self.canUsePlan = canUsePlan
    }
  }

  public enum ChatGPTError: Error, Equatable, Sendable {
    /// Nobody signed in, or they signed out.
    case signedOut
    /// The sign-in is over and only a new one helps.
    case ended
    /// The person said no in the browser.
    case declined
    case timedOut
    /// They signed in with another account than the one this sign-in is for.
    case anotherAccount
    /// Nothing is lost; a later try may work.
    case unreachable
    /// OpenAI's answer is not one Nod can trust or read.
    case refused(String)
    case keychain(OSStatus)
    case busy
    /// graphcoded, which holds the sign-in, does not answer.
    case noService
  }

  public enum ChatGPTSignOut: Equatable, Sendable {
    case revoked
    /// Nod forgot the sign-in, but OpenAI did not confirm that it ended there too.
    case notConfirmed
  }

  /// OpenAI's addresses for open-source apps. Nothing in the environment, a setting or a
  /// project may change them, because the tokens go there.
  enum ChatGPTService {
    static let issuer = "https://auth.openai.com"
    static let authorize = URL(string: "https://auth.openai.com/api/accounts/authorize")!
    static let token = URL(string: "https://auth.openai.com/api/accounts/oauth/token")!
    static let discovery = URL(
      string: "https://auth.openai.com/.well-known/openid-configuration")!
    static let keys = URL(string: "https://auth.openai.com/.well-known/jwks.json")!
    static let resource = "https://api.openai.com/v1"
    static let planScope = "chatgpt.tokens.use.direct"
    static let scopes = "openid profile email offline_access resource.invoke \(planScope)"
    /// Stands for a client until the first sign-in has registered the person's own.
    static let newClient = "dynamic_agent_client"
    static let appName = "GraphCode"
    static let callbackPath = "/auth/callback"
  }
#endif
