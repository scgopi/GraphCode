#if os(macOS)
  import Foundation
  import Security

  /// The part of OpenAI's ID token that Nod looks at.
  struct ChatGPTIdentity: Equatable, Sendable {
    var subject: String
    var email: String?
  }

  enum ChatGPTIDToken {
    private struct Header: Decodable {
      var alg: String
      var kid: String?
    }

    private struct Claims: Decodable {
      var iss: String
      var sub: String
      var aud: Audience
      var azp: String?
      var exp: Double
      var iat: Double
      var nonce: String?
      var email: String?
      var emailVerified: Bool?

      enum CodingKeys: String, CodingKey {
        case iss, sub, aud, azp, exp, iat, nonce, email
        case emailVerified = "email_verified"
      }
    }

    private struct Audience: Decodable {
      var names: [String]
      init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        names = try (try? [container.decode(String.self)]) ?? container.decode([String].self)
      }
    }

    private struct KeySet: Decodable {
      struct Key: Decodable {
        var kty: String
        var kid: String?
        var n: String?
        var e: String?
      }
      var keys: [Key]
    }

    /// OpenAI's examples use five seconds. A Mac that sets its clock by hand is often further off.
    private static let clockSkew = 60.0

    static func verify(
      _ token: String, keys: Data, clientID: String, nonce: String, now: Date
    ) throws -> ChatGPTIdentity {
      let parts = token.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
      guard parts.count == 3, let head = Data(base64URL: parts[0]),
        let signature = Data(base64URL: parts[2]),
        let header = try? JSONDecoder().decode(Header.self, from: head)
      else { throw ChatGPTError.refused("unreadable identity") }
      // The token says itself how it is signed, and must not talk Nod into another way.
      guard header.alg == "RS256" else { throw ChatGPTError.refused("signature kind") }
      let candidates = ((try? JSONDecoder().decode(KeySet.self, from: keys))?.keys ?? [])
        .filter { $0.kty == "RSA" && (header.kid == nil || $0.kid == header.kid) }
      let signed = Data("\(parts[0]).\(parts[1])".utf8)
      let isSigned = candidates.contains { key in
        guard let n = key.n.flatMap(Data.init(base64URL:)),
          let e = key.e.flatMap(Data.init(base64URL:)),
          let publicKey = rsaKey(modulus: n, exponent: e)
        else { return false }
        return SecKeyVerifySignature(
          publicKey, .rsaSignatureMessagePKCS1v15SHA256, signed as CFData, signature as CFData, nil)
      }
      guard isSigned else { throw ChatGPTError.refused("signature") }

      let claims = try claims(of: token)
      let time = now.timeIntervalSince1970
      guard claims.iss == ChatGPTService.issuer else { throw ChatGPTError.refused("issuer") }
      guard claims.aud.names.contains(clientID),
        claims.aud.names.count == 1 || claims.azp == clientID
      else { throw ChatGPTError.refused("audience") }
      guard claims.exp > time - clockSkew, claims.iat < time + clockSkew else {
        throw ChatGPTError.refused("time")
      }
      guard claims.nonce == nonce else { throw ChatGPTError.refused("nonce") }
      return try identity(claims)
    }

    /// Who a token is about, for one that came straight from OpenAI with a refresh.
    static func identity(of token: String) throws -> ChatGPTIdentity {
      try identity(claims(of: token))
    }

    private static func identity(_ claims: Claims) throws -> ChatGPTIdentity {
      guard !claims.sub.isEmpty else { throw ChatGPTError.refused("subject") }
      return ChatGPTIdentity(
        subject: claims.sub, email: claims.emailVerified == true ? claims.email : nil)
    }

    private static func claims(of token: String) throws -> Claims {
      let parts = token.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
      guard parts.count == 3, let body = Data(base64URL: parts[1]),
        let claims = try? JSONDecoder().decode(Claims.self, from: body)
      else { throw ChatGPTError.refused("unreadable identity") }
      return claims
    }

    /// Security takes an RSA key only as the DER of `SEQUENCE { INTEGER n, INTEGER e }`.
    private static func rsaKey(modulus: Data, exponent: Data) -> SecKey? {
      let key = der(0x30, der(0x02, unsigned(modulus)) + der(0x02, unsigned(exponent)))
      let attributes: [CFString: Any] = [
        kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic,
      ]
      guard let made = SecKeyCreateWithData(key as CFData, attributes as CFDictionary, nil),
        SecKeyGetBlockSize(made) >= 256
      else { return nil }
      return made
    }

    private static func unsigned(_ number: Data) -> Data {
      let digits = Data(number.drop { $0 == 0 })
      return (digits.first ?? 0x80) >= 0x80 ? Data([0]) + digits : digits
    }

    private static func der(_ tag: UInt8, _ body: Data) -> Data {
      if body.count < 0x80 { return Data([tag, UInt8(body.count)]) + body }
      let length = withUnsafeBytes(of: UInt32(body.count).bigEndian) { Data($0.drop { $0 == 0 }) }
      return Data([tag, 0x80 | UInt8(length.count)]) + length + body
    }
  }

  extension Data {
    init?(base64URL text: String) {
      let plain = text.replacingOccurrences(of: "-", with: "+")
        .replacingOccurrences(of: "_", with: "/")
      self.init(base64Encoded: plain + String(repeating: "=", count: (4 - plain.count % 4) % 4))
    }

    var base64URL: String {
      base64EncodedString().replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
  }
#endif
