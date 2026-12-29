import AppKit

/// How a link reads in a sentence.
enum NodLinkText {
  static let misleadingScheme = "nod-check"
  static let longest = 56

  static func make(
    _ text: String, address: String, attributes: [NSAttributedString.Key: Any],
    facts: NodFileFacts = NodFileFacts()
  ) -> NSAttributedString {
    guard let link = NodLink(address) else { return refused(text, address, attributes) }
    var linked = attributes
    linked[.link] = address
    linked[.foregroundColor] = NodInk.link
    linked[.underlineStyle] = NSUnderlineStyle.single.rawValue
    let isBare = text == address
    let result = NSMutableAttributedString()

    switch link {
    case .mail where text.hasPrefix("mailto:"):
      result.append(NSAttributedString(string: String(text.dropFirst(7)), attributes: linked))
    case .web(let url):
      if let site = siteNamed(by: text), !isSame(site, url.host() ?? "") {
        return misleading(text, says: site, url: url, plain: attributes, linked: linked)
      }
      guard isBare else { break }
      linked[.nodCopyAs] = address
      if let pull = pullRequest(url) {
        result.append(icon(.pullRequest, attributes))
        result.append(NSAttributedString(string: pull, attributes: linked))
      } else {
        result.append(NSAttributedString(string: short(url), attributes: linked))
      }
    case .app(let url):
      if let place = NodMessageLink(url), place.message != nil {
        linked[.nodCopyAs] = isBare ? address : nil
        let words = isBare ? "an earlier message" : text
        return NSAttributedString(string: words, attributes: linked)
      }
      result.append(icon(.loop, attributes))
    default: break
    }
    if result.length == 0 || link.isApp {
      result.append(NSAttributedString(string: text, attributes: linked))
    }
    if case .web(let url) = link {
      if let state = NodPullRequests.address(url).flatMap({ facts.pullRequests[$0] }) {
        let word = NSMutableAttributedString(attributedString: note(" \(state)", attributes))
        word.addAttribute(.nodCopyAs, value: "", range: NSRange(location: 0, length: word.length))
        result.append(word)
      }
      if let number = facts.sources[url.absoluteString] {
        result.append(raised(number, linked))
      }
    }
    return result
  }

  private static func raised(_ number: Int, _ linked: [NSAttributedString.Key: Any])
    -> NSAttributedString
  {
    let size = (linked[.font] as? NSFont)?.pointSize ?? 16
    var attributes = linked
    attributes[.font] = NSFont.monospacedDigitSystemFont(ofSize: size * 0.7, weight: .regular)
    attributes[.baselineOffset] = size * 0.35
    attributes[.underlineStyle] = nil
    attributes[.nodCopyAs] = ""
    return NSAttributedString(string: "\u{2009}\(number)", attributes: attributes)
  }

  private static func icon(
    _ icon: NodInlineIcon, _ attributes: [NSAttributedString.Key: Any]
  ) -> NSAttributedString {
    icon.room(attributes, colour: NodInk.secondary, size: 14)
  }

  /// Nothing is hidden: the words stay and the address is written beside them.
  private static func refused(
    _ text: String, _ address: String, _ attributes: [NSAttributedString.Key: Any]
  ) -> NSAttributedString {
    let result = NSMutableAttributedString(string: text, attributes: attributes)
    guard let colon = address.firstIndex(of: ":"),
      address[..<colon].allSatisfy({ $0.isLetter || $0.isNumber || "+-.".contains($0) })
    else { return result }
    result.append(
      note(" Not a safe link: \(NSAttributedString.shortened(address, limit: 60))", attributes))
    return result
  }

  private static func note(_ text: String, _ attributes: [NSAttributedString.Key: Any])
    -> NSAttributedString
  {
    var attributes = attributes
    let size = (attributes[.font] as? NSFont)?.pointSize ?? NodTokens.Typography.body.size
    attributes[.font] = NSFont.systemFont(
      ofSize: max((size * 13 / 14).rounded(), NodTokens.Typography.smallest))
    attributes[.foregroundColor] = NodInk.secondary
    attributes[.underlineStyle] = nil
    return NSAttributedString(string: text, attributes: attributes)
  }

  // MARK: Bare addresses

  /// `github.com/…/graphcode-macos-arm64.dmg`: the site and the last part.
  static func short(_ url: URL) -> String {
    let host = (url.host() ?? "") + (url.port.map { ":\($0)" } ?? "")
    let path = url.path(percentEncoded: false)
    let rest =
      (path == "/" ? "" : path) + (url.query().map { "?" + $0 } ?? "")
      + (url.fragment().map { "#" + $0 } ?? "")
    let whole = host + rest
    guard whole.count > longest else { return whole }
    let last = url.lastPathComponent
    guard last.count > 1, path.dropFirst().contains("/") else {
      return NSAttributedString.shortened(whole, limit: longest)
    }
    return host + "/…/" + NSAttributedString.shortened(last, limit: longest - host.count - 3)
  }

  static func pullRequest(_ url: URL) -> String? {
    let parts = url.pathComponents
    guard url.host() == "github.com", parts.count == 5, parts[3] == "pull", Int(parts[4]) != nil
    else { return nil }
    return "\(parts[1])/\(parts[2])#\(parts[4])"
  }

  // MARK: Links that are not what they say

  /// The site that a link's own words name, if they read as an address.
  static func siteNamed(by text: String) -> String? {
    var text = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !text.contains(where: \.isWhitespace),
      NodFileReference(text) == nil || text.contains("://")
    else { return nil }
    if let scheme = text.range(of: "://") { text = String(text[scheme.upperBound...]) }
    let host = text.prefix { !"/?#:".contains($0) }
    let labels = host.split(separator: ".", omittingEmptySubsequences: false)
    guard labels.count > 1, let last = labels.last, last.count > 1,
      last.allSatisfy(\.isLetter),
      labels.allSatisfy({ label in
        !label.isEmpty && label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
      })
    else { return nil }
    return String(host)
  }

  private static func isSame(_ says: String, _ host: String) -> Bool {
    let bare = { (name: String) in name.hasPrefix("www.") ? String(name.dropFirst(4)) : name }
    let (says, host) = (bare(says.lowercased()), bare(host.lowercased()))
    return says == host || host.hasSuffix("." + says)
  }

  private static func misleading(
    _ text: String, says: String, url: URL, plain: [NSAttributedString.Key: Any],
    linked: [NSAttributedString.Key: Any]
  ) -> NSAttributedString {
    var linked = linked
    linked[.link] = address(says: says, url)
    let result = NSMutableAttributedString(string: text, attributes: linked)
    result.append(NSAttributedString(string: " ", attributes: plain))
    result.append(NodInlineIcon.warning.room(plain, colour: NodInk.body, size: 13))
    result.append(note("goes to \(url.host() ?? "another site")", plain))
    return result
  }

  static func address(says: String, _ url: URL) -> String {
    let says = says.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
    return "\(misleadingScheme):\(says),\(url.absoluteString)"
  }

  static func misleading(_ address: String) -> (says: String, url: URL)? {
    let parts = address.dropFirst(misleadingScheme.count + 1).split(separator: ",", maxSplits: 1)
    guard parts.count == 2, let says = String(parts[0]).removingPercentEncoding,
      let url = URL(string: String(parts[1])), url.host() != nil,
      ["http", "https"].contains(url.scheme?.lowercased())
    else { return nil }
    return (says, url)
  }
}

extension NodLink {
  fileprivate var isApp: Bool { if case .app = self { return true } else { return false } }
}
