import Foundation

/// Takes passwords and keys out of a text before it is stored for searching.
///
/// No pattern may begin with a repetition without a limit: on a long line it takes minutes.
/// Rather too much than too little: a word hidden for nothing is a search that misses, a key
/// that stays is a key in one more file.
enum Blanking {
  /// Goes up with every change of the rules. What was stored under older ones is built anew.
  static let version = 3
  static let hidden = "[hidden]"

  static func blanked(_ text: String) -> String {
    let range = NSRange(text.startIndex..., in: text)
    let hasName = anyName?.firstMatch(in: text, range: range) != nil
    let text = rules.reduce(text) { text, rule in
      guard hasName || !rule.needsName else { return text }
      return rule.pattern.stringByReplacingMatches(
        in: text, range: NSRange(text.startIndex..., in: text), withTemplate: rule.template)
    }
    return withoutLongKeys(text)
  }

  private struct Rule {
    let pattern: NSRegularExpression
    let template: String
    /// Most messages have none, and these are most of the rules.
    let needsName: Bool

    init?(_ pattern: String, _ template: String) {
      guard let pattern = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive)
      else { return nil }
      needsName = [Blanking.phrase, Blanking.password, Blanking.header, Blanking.key].contains {
        pattern.pattern.contains($0)
      }
      self.pattern = pattern
      self.template = template
    }
  }

  /// A test holds this against `patterns`, so that a pattern with a mistake cannot fall out unseen.
  static var ruleCount: Int { rules.count }

  private static let anyName = try? NSRegularExpression(pattern: named, options: .caseInsensitive)
  private static let rules = patterns.compactMap { Rule($0.0, $0.1) }

  // MARK: Names

  private static let phrase =
    #"(?:(?:seed|recovery|backup|secret)[ _-]?(?:phrase|words|codes?)|mnemonic)"#
  private static let password =
    #"(?:pass(?:word|wd|code|phrase)|passwort|kennwort|contrase[nñ]a|senha|mot de passe|пароль|密码|pwd)"#
  private static let header = #"(?:(?:proxy-)?authorization|(?:set-)?cookie|x-auth[a-z-]{0,20})"#
  private static let key =
    #"(?:(?:api|access|account|private|secret|signing|encryption|auth|shared|master)[ _-]?key|secret|token|credentials?)"#
  /// Too short to be looked for inside other words.
  private static let short = #"(?:(?<![a-z])(?:pass|pw|pin|pat|jwt)(?![a-z]))"#
  private static let strong = "(?:\(phrase)|\(password)|\(header)|\(key))"
  private static let named = "(?:\(strong)|\(short))"

  /// What can stand around a name: **bold**, `code`, "quotes", also \"escaped\".
  private static let marks = #"[*_`\\"'“”‘’«»]{0,4}+"#
  private static let sign = #"[ \t]{0,20}+(?:=>|:=|[:=：])"#
  private static let quoted =
    #"(?:\\"[^\n]*?(?:\\"|$)|"(?:[^"\\\n]|\\.)*+"|'[^'\n]*+'|`[^`\n]*+`|“[^”\n]*+”|‘[^’\n]*+’|«[^»\n]*+»)"#
  private static let value = #"(?:\#(quoted)|[^\s"'`]+)"#
  private static let listed =
    #"(?:\n[ \t]*(?:\d{1,2}[.):]?|[-*•])[ \t]+[^\n]*|\n[ \t]*(?=\S*[0-9])\S+[ \t]*(?=\n|$)){0,40}"#

  static let patterns: [(String, String)] = [
    // A private key, also one whose end is missing.
    (
      #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----[\s\S]*?(?:-----END [A-Z0-9 ]*-----|\z)"#,
      hidden
    ),
    // In a block of code under its name.
    (
      #"(\#(named)\w{0,40}+\#(marks)(?:\#(sign))?\#(marks)\s{0,20}```\w{0,20}+\n)[\s\S]{1,20000}?(?:```|\z)"#,
      "$1\(hidden)\n```"
    ),
    // Between tags, or as an attribute, or name and value each for itself.
    (#"(<[\w:-]{0,40}?\#(named)[\w:-]{0,40}+(?:[ \t][^>\n]{0,200}+)?>)[^<]+"#, "$1\(hidden)"),
    (#"(\#(named)\w{0,40}+</key>\s{0,40}+<string>)[^<]+"#, "$1\(hidden)"),
    (
      #"(\bname["']?\s{0,20}+[:=]\s{0,20}+["']?[\w.-]{0,60}?\#(named)\w{0,40}+["']?[\s,]{0,40}+["']?value["']?\s{0,20}+[:=]\s{0,20}+)\#(value)"#,
      "$1\(hidden)"
    ),
    // ["TOKEN"] = "…", ('TOKEN', '…'), token != "…"
    (
      #"(\#(named)\w{0,40}+["'`]?[\])]?[ \t]{0,20}+(?:[!=]?={1,2}|,)[ \t]{0,20}+)\#(quoted)"#,
      "$1\(hidden)"
    ),
    // A value on the lines below its name: a YAML block, or a list of words or codes.
    (
      #"(\#(strong)\w{0,20}+\#(marks)\#(sign))[ \t]*[|>][-+]?[ \t]*(?:\n[ \t]+[^\n]+){1,60}"#,
      "$1 \(hidden)"
    ),
    (#"(\#(phrase)\#(marks)\#(sign)?\#(marks))\s*[^\n]+\#(listed)"#, "$1 \(hidden)"),
    (#"((?:\#(password)|\#(header))\#(marks)\#(sign)\#(marks))\s*[^\n]+"#, "$1 \(hidden)"),
    // A name and its value: TOKEN=…, "apiKey": "…", and with a space all that follows.
    (#"(\#(named)\w{0,40}+\#(marks)\#(sign)\s{0,20}+)\#(quoted)"#, "$1\(hidden)"),
    (#"(\#(strong)\w{0,40}+\#(marks)\#(sign)\#(marks)\s{1,20}+)[^\n]+"#, "$1\(hidden)"),
    (#"(\#(named)\w{0,40}+\#(marks)\#(sign)\s{0,20}+)[^\s"'`]+"#, "$1\(hidden)"),
    // On a command line.
    (
      #"(--?(?:[a-z0-9]{1,20}-){0,3}\#(named)[a-z0-9-]{0,40}+[ \t]+)(?:\#(quoted)|[^\s-]\S*)"#,
      "$1\(hidden)"
    ),
    (
      #"(\bset[ \t]+\w{0,60}?\#(named)\w{0,40}+[ \t]+(?:--body|-b)[= \t]{0,20}+)\#(value)"#,
      "$1\(hidden)"
    ),
    (
      #"(\b(?:(?:docker|podman|helm)[^\n]{0,40}? login|redis-cli|zip|7z|openssl)\b[^\n]{0,200}?[ \t]-[pak][ \t]{0,20}+)\#(value)"#,
      "$1\(hidden)"
    ),
    (
      #"(\bset(?:env)?[ \t]+(?:-\w+[ \t]+)*\w{0,60}?\#(named)\w{0,40}+[ \t]+)\#(value)"#,
      "$1\(hidden)"
    ),
    (#"(\bsshpass[ \t]+-p[ \t]*)\#(value)"#, "$1\(hidden)"),
    (#"(\b(?:mysql\w*|mariadb)\b[^\n]{0,200}?[ \t]-p)\#(value)"#, "$1\(hidden)"),
    (#"(\bsecurity\b[^\n]{0,300}?[ \t]-[wp][ \t]+)\#(value)"#, "$1\(hidden)"),
    (#"([ \t](?:-u|--user)[ =]?["']?[^\s:"']{1,100}+:)[^\s"']+"#, "$1\(hidden)"),
    (#"(\blogin[ \t]+\S{1,100}+\s+password[ \t]+)\S+"#, "$1\(hidden)"),
    (#"((?:^|\n)[ \t]{0,20}+password[ \t]+)\S+(?=[ \t]*(?:\n|$))"#, "$1\(hidden)"),
    (#"(\|\#(marks)[ \t]*\#(marks)\#(named)\#(marks)[ \t]*\|)[^|\n]+"#, "$1 \(hidden) "),
    // In a sentence.
    (#"(\bkeys?\#(marks)[:=]?\s+\#(marks))[a-f0-9]{32,}"#, "$1\(hidden)"),
    (#"(\bcode(?:[ \t]+is|:)[ \t]+)[0-9]{4,8}\b"#, "$1\(hidden)"),
    (#"(\bbearer\s+)(?=\S*[0-9])[a-z0-9._~+/=-]{6,}"#, "$1\(hidden)"),
    (#"(\b\#(named)[ \t]+)\#(quoted)"#, "$1\(hidden)"),
    (#"(\b\#(phrase)[ \t]+(?:is|was)[ \t]+)[^\n]+"#, "$1\(hidden)"),
    (#"(\b\#(named)\s+(?:is|was|to)\s+["'`]?)(?=\S*[0-9!$%^&*#@])\S{4,}"#, "$1\(hidden)"),
    (
      #"(\b\#(password)[ \t]+(?:is|was|ist|war|lautet|est|es)[ \t]+)(?!(?:\#(plain))\b)[^\s,.;]{3,}"#,
      "$1\(hidden)"
    ),
    (#"(\#(named)\#(marks)\s+\#(marks))(?=\S*[0-9])(?=\S*[a-z])\S{8,}"#, "$1\(hidden)"),
    (#"(\b(?:bearer|basic)\s+)[a-z0-9._~+/=-]{12,}"#, "$1\(hidden)"),
    // Addresses: https://name:password@host, also with an @ or a / in the password.
    (#"(://[^\s/:@]{0,200}+:)\S{1,500}(?=@)"#, "$1\(hidden)"),
    (#"(://)[^\s/:@]{16,300}+(?=@)"#, "$1\(hidden)"),
    (
      #"(\b(?:hooks\.slack\.com|discord(?:app)?\.com/api/webhooks|[a-z0-9]{0,60}+\.webhook\.office\.com)/)\S+"#,
      "$1\(hidden)"
    ),
    (
      #"([?&#](?:[a-z]{1,20}[_-]){0,3}(?:api)?(?:key|sig|signature|code|token|secret|password|auth|credential)=)[^&\s"'<>]+"#,
      "$1\(hidden)"
    ),
    // Keys one knows by their beginning.
    (
      #"\bsk[-_](?=[a-z_-]{0,40}[0-9])[a-z0-9_-]{8,}|(?-i:\b(?:EAAA|sq0[a-z]{3}-)[A-Za-z0-9_-]{16,})"#,
      hidden
    ),
    (#"\b(?:sk|pk|rk)[-_][a-z0-9_-]{16,}"#, hidden),
    (
      #"\b(?:gh[pousr]_|github_pat_|gl(?:pat|dt|sa|rt)[-_]|npm_|hf_|do[opr]_v1_|pypi-)[a-z0-9_.-]{10,}"#,
      hidden
    ),
    (
      #"\b(?:tskey-|whsec_|ya29\.|xox[a-z]-|xapp-|hvs\.|tvly-|lin_api_|nvapi-|gsk_|figd_)[a-z0-9_.-]{10,}"#,
      hidden
    ),
    (#"\b(?:shp(?:at|ss|ca|pa)_|sbp_|dapi|key-)[a-f0-9]{16,}"#, hidden),
    (#"\bAGE-SECRET-KEY-1[a-z0-9]{10,}|\b0x[a-f0-9]{64}\b"#, hidden),
    (#"(?-i:\b(?:AKIA|ASIA)[A-Z0-9]{16}\b|\bAIza[A-Za-z0-9_-]{30,})"#, hidden),
    (#"\bSG\.[a-z0-9_-]{10,}\.[a-z0-9_-]{10,}"#, hidden),
    (#"(?-i:\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}(?:\.[A-Za-z0-9_-]*)?)"#, hidden),
  ]

  /// What follows "the password is" when it is not the password.
  private static let plain = """
    kept|wrong|right|correct|incorrect|not|no|too|in|on|at|stored|saved|lost|set|required|missing|empty|\
    invalid|valid|expired|the|a|an|now|never|hidden|needed|used|also|only|still|being|already|\
    always|asked|sent|shown|short|long|weak|strong|old|new|fine|ok|okay|gone|there|here|what|from|\
    for|with|by|safe|unknown|known|optional|blanked|encrypted|changed|entered|typed|your|my|same
    """
}

// MARK: - Keys without a name

extension Blanking {
  private enum Kind { case lower, upper, digit, joint }

  private static func kind(_ byte: UInt8) -> Kind? {
    switch byte {
    case UInt8(ascii: "a")...UInt8(ascii: "z"): .lower
    case UInt8(ascii: "A")...UInt8(ascii: "Z"): .upper
    case UInt8(ascii: "0")...UInt8(ascii: "9"): .digit
    case UInt8(ascii: "+"), UInt8(ascii: "/"), UInt8(ascii: "="), UInt8(ascii: "_"),
      UInt8(ascii: "-"):
      .joint
    default: nil
    }
  }

  /// Long and mixed like no word, no name and no path. Not by a pattern, which would try every
  /// way to count. A key broken over lines goes on in the next one.
  private static func withoutLongKeys(_ text: String) -> String {
    let bytes = Array(text.utf8)
    var kept: [UInt8] = []
    var place = 0
    var wasKey = false
    let hides = Array(hidden.utf8)
    while place < bytes.count {
      guard kind(bytes[place]) != nil else {
        if bytes[place...].starts(with: hides) {
          kept += hides
          place += hides.count
          wasKey = true
          continue
        }
        if !isSpace(bytes[place]) { wasKey = false }
        kept.append(bytes[place])
        place += 1
        continue
      }
      var end = place + 1
      while end < bytes.count, kind(bytes[end]) != nil { end += 1 }
      let run = bytes[place..<end]
      let goesOn =
        wasKey && place > 0 && isSpace(bytes[place - 1]) && run.count >= 6
        && (end == bytes.count || isSpace(bytes[end])) && isMixed(run)
        && isFirstOfItsLine(place, in: bytes)
      wasKey = goesOn || looksLikeAKey(run)
      kept += wasKey ? hides : Array(run)
      place = end
    }
    return String(bytes: kept, encoding: .utf8) ?? hidden
  }

  private static func isSpace(_ byte: UInt8) -> Bool { [9, 10, 13, 32].contains(byte) }

  private static func isFirstOfItsLine(_ place: Int, in bytes: [UInt8]) -> Bool {
    bytes[..<place].reversed().first { $0 != 32 && $0 != 9 } == 10
  }

  private static func isMixed(_ run: ArraySlice<UInt8>) -> Bool {
    let kinds = Set(run.compactMap(kind))
    return kinds.contains(.digit) && kinds.count > 1 || kinds.contains(.joint)
      || run.dropFirst().contains { kind($0) == .upper } && kinds.contains(.lower)
  }

  /// A commit or an id of hex digits is no key by itself.
  private static func looksLikeAKey(_ run: ArraySlice<UInt8>) -> Bool {
    guard run.count >= 32 else { return false }
    let isHex = run.allSatisfy { byte in
      kind(byte) == .digit || byte == UInt8(ascii: "-")
        || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(byte | 0x20)
    }
    guard !isHex else { return false }
    let kinds = run.compactMap(kind)
    let changes = zip(kinds, kinds.dropFirst()).filter { pair in
      switch pair {
      case (.lower, .upper), (.digit, .lower), (.digit, .upper), (.lower, .digit), (.upper, .digit):
        true
      default: false
      }
    }.count
    let digits = kinds.filter { $0 == .digit }.count
    return digits >= 2 && Double(changes) >= 0.2 * Double(run.count)
  }
}
