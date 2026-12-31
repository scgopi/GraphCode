import Foundation

/// What may be typed in the browser's address field, opened by a page, and kept on disk.
enum SideBrowserAddress {
  /// `3000`, `localhost:3000/x`, `example.com` and whole addresses. `nil` for anything else.
  static func url(from typed: String) -> URL? {
    let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty, !text.contains(where: \.isWhitespace) else { return nil }
    if let port = UInt16(text), port > 0 { return URL(string: "http://localhost:\(port)") }
    if text.contains("://") {
      return URL(string: text).flatMap { mayOpen($0) ? $0 : nil }
    }
    guard let secure = URL(string: "https://\(text)"), let host = secure.host() else { return nil }
    if isLocal(host: host) { return URL(string: "http://\(text)") }
    return host.contains(".") ? secure : nil
  }

  static func mayOpen(_ url: URL) -> Bool {
    switch url.scheme?.lowercased() {
    case "http", "https": return url.host()?.isEmpty == false
    case "about": return url.absoluteString == "about:blank"
    default: return false
    }
  }

  static func isLocal(host: String) -> Bool {
    let host = host.lowercased().trimmingCharacters(in: ["[", "]"])
    return host == "localhost" || host.hasSuffix(".localhost") || host == "::1"
      || host == "0.0.0.0" || host.hasPrefix("127.")
  }

  /// The address without sign-in details. Only a local page keeps its query, since other
  /// sites put tokens there.
  static func storable(_ url: URL) -> String? {
    guard mayOpen(url), url.scheme != "about",
      var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
    else { return nil }
    parts.user = nil
    parts.password = nil
    if !isLocal(host: parts.host ?? "") {
      parts.query = nil
      parts.fragment = nil
    }
    return parts.string
  }

  /// Local servers named in a chat, newest first: what someone most likely wants to open.
  static func localServers(in texts: [String], limit: Int = 4) -> [String] {
    var found: [String] = []
    let pattern = /https?:\/\/(?:localhost|127\.0\.0\.1|0\.0\.0\.0):\d{2,5}/
    for text in texts.reversed() {
      for match in text.matches(of: pattern).reversed() {
        let address = match.output.replacingOccurrences(of: "0.0.0.0", with: "localhost")
        if !found.contains(address) { found.append(address) }
        if found.count == limit { return found }
      }
    }
    return found
  }
}
