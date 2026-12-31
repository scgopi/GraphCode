#if os(macOS)
  import Foundation

  /// What a chat gets to use the person's plan with. Never the sign-in itself.
  struct PlanPass: Codable, Equatable, Sendable {
    var address: String
    var key: String
  }

  /// Why the plan does not answer a chat.
  struct PlanNotice: Codable, Equatable, Sendable {
    enum Problem: String, Codable, Sendable {
      case signedOut, noPlan, notEligible, usedUp, tokenLimit, unavailable, unreachable, refused
    }
    var problem: Problem
    /// OpenAI's own word for it.
    var code: String?
    /// When the plan answers again, if OpenAI said so.
    var until: Date?
  }

  /// All that a chat needs of the relay, so that it can move into a process of its own.
  protocol PlanRelaying: Sendable {
    /// `limit` counts tokens, and 0 is none.
    func open(limit: Int, notify: @escaping @Sendable (PlanNotice) -> Void) async throws -> PlanPass
    /// The person started something new: tokens count from zero, and what failed is tried again.
    func beginRun(_ key: String, limit: Int) async
    func close(_ key: String) async
  }

  /// The start of a request, read so that no bytes at all can end this process.
  struct PlanRequestHead: Equatable, Sendable {
    struct Refusal: Error, Equatable {
      var status: Int
    }

    var method: String
    var path: String
    var headers: [(name: String, value: String)]
    var length: Int

    static let largestHead = 64 * 1024
    static let mostHeaders = 100
    static let largestBody = 32 * 1024 * 1024

    static func == (one: Self, other: Self) -> Bool {
      one.method == other.method && one.path == other.path && one.length == other.length
        && one.headers.elementsEqual(other.headers, by: ==)
    }

    /// The first value of a header, by its name in lower case.
    subscript(name: String) -> String? { headers.first { $0.name == name }?.value }

    /// `nil` while the head is not complete.
    static func parse(_ data: Data) throws -> (head: Self, rest: Data)? {
      guard let end = data.range(of: Data("\r\n\r\n".utf8)) else {
        if data.count > largestHead { throw Refusal(status: 431) }
        return nil
      }
      let bytes = data[data.startIndex..<end.lowerBound]
      guard bytes.count <= largestHead else { throw Refusal(status: 431) }
      guard let text = String(bytes: bytes, encoding: .utf8) else { throw Refusal(status: 400) }
      var lines = text.components(separatedBy: "\r\n")
      let request = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: false)
      guard request.count == 3, request[2] == "HTTP/1.1", isPlain(String(request[1])) else {
        throw Refusal(status: 400)
      }
      guard lines.count <= mostHeaders else { throw Refusal(status: 431) }
      let headers = try lines.map { line in
        let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, isName(parts[0]) else { throw Refusal(status: 400) }
        let value = parts[1].trimmingCharacters(in: .whitespaces)
        guard isPlain(value) else { throw Refusal(status: 400) }
        return (name: parts[0].lowercased(), value: value)
      }
      var head = Self(
        method: String(request[0]), path: String(request[1]), headers: headers, length: 0)
      guard head["transfer-encoding"] == nil else { throw Refusal(status: 411) }
      let lengths = headers.filter { $0.name == "content-length" }
      guard lengths.count <= 1 else { throw Refusal(status: 400) }
      if let length = lengths.first?.value {
        guard !length.isEmpty, length.allSatisfy({ $0.isASCII && $0.isNumber }) else {
          throw Refusal(status: 400)
        }
        guard length.count < 10, let count = Int(length), count <= largestBody else {
          throw Refusal(status: 413)
        }
        head.length = count
      }
      return (head, Data(data[end.upperBound...]))
    }

    static func isName(_ text: some StringProtocol) -> Bool {
      !text.isEmpty
        && text.utf8.allSatisfy {
          (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0)
            || $0 == 0x2D || $0 == 0x5F
        }
    }

    static func isPlain(_ text: String) -> Bool {
      text.utf8.allSatisfy { $0 == 0x09 || ($0 >= 0x20 && $0 != 0x7F) }
    }
  }

  enum PlanJSON {
    static func object(_ data: Data) -> [String: Any]? {
      (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// The model a request asks for. `nil` also when it names one twice, because OpenAI could
    /// then read the other name than the one that was checked.
    static func model(of body: Data) -> String? {
      guard let model = object(body)?["model"] as? String, topKeys(of: body).count("model") == 1
      else { return nil }
      return model
    }

    /// The keys of the outer object of valid JSON, each as often as it is there.
    static func topKeys(of body: Data) -> [String] {
      var keys: [String] = []
      var depth = 0
      var isInString = false
      var isEscaped = false
      var began = 0
      var last: Range<Int>?
      let start = body.startIndex
      body.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
        for (index, byte) in bytes.enumerated() {
          if isInString {
            if isEscaped {
              isEscaped = false
            } else if byte == UInt8(ascii: "\\") {
              isEscaped = true
            } else if byte == UInt8(ascii: "\"") {
              isInString = false
              if depth == 1 { last = began..<index + 1 }
            }
            continue
          }
          switch byte {
          case UInt8(ascii: "\""):
            isInString = true
            began = index
          case UInt8(ascii: "{"), UInt8(ascii: "["): depth += 1
          case UInt8(ascii: "}"), UInt8(ascii: "]"): depth -= 1
          case UInt8(ascii: ":"):
            if depth == 1, let found = last {
              let name = body[start + found.lowerBound..<start + found.upperBound]
              keys.append((try? JSONDecoder().decode(String.self, from: name)) ?? "")
            }
            last = nil
          default: break
          }
        }
      }
      return keys
    }

    /// A number that came from outside, held to what can be added up.
    static func tokens(_ value: Any?) -> Int? {
      guard let number = value as? NSNumber, number.doubleValue.isFinite, number.doubleValue >= 0
      else { return nil }
      return Int(min(number.doubleValue, 100_000_000))
    }

    static func notice(status: Int, error: [String: Any]?, retryAfter: String?, now: Date)
      -> PlanNotice?
    {
      let code = (error?["code"] as? String).map(ChatGPTSession.code)
      let problem: PlanNotice.Problem
      switch code {
      case "subscription_sharing_usage_limit_exceeded": problem = .usedUp
      case "subscription_sharing_user_not_eligible": problem = .notEligible
      case "chatpass_v2_scope_not_authorized", "chatpass_v2_invalid_authorization_context":
        problem = .noPlan
      case "subscription_sharing_invalid_user": problem = .signedOut
      case "subscription_sharing_usage_unavailable", "subscription_sharing_user_unavailable":
        problem = .unavailable
      case "subscription_sharing_unsupported_capability",
        "subscription_sharing_route_not_supported":
        problem = .refused
      default:
        switch status {
        case 401: problem = .signedOut
        case 403: problem = .refused
        case 429, 500...: problem = .unavailable
        default: return nil
        }
      }
      return PlanNotice(
        problem: problem, code: code, until: until(error, retryAfter: retryAfter, now: now))
    }

    private static func until(_ error: [String: Any]?, retryAfter: String?, now: Date) -> Date? {
      let month: Double = 32 * 24 * 3600
      if let at = (error?["resets_at"] as? NSNumber)?.doubleValue {
        let wait = at - now.timeIntervalSince1970
        if wait > 0, wait < month { return Date(timeIntervalSince1970: at) }
      }
      let wait = (error?["resets_in_seconds"] as? NSNumber)?.doubleValue ?? Double(retryAfter ?? "")
      guard let wait, wait > 0, wait < month else { return nil }
      return now.addingTimeInterval(wait)
    }
  }

  extension [String] {
    fileprivate func count(_ name: String) -> Int { filter { $0 == name }.count }
  }
#endif
