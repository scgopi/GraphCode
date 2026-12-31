import Foundation

/// Where an address in a reply leads. Only these kinds can be pressed; anything else, such
/// as `javascript:` or an unknown app, stays as words.
enum NodLink: Equatable {
  case web(URL)
  case mail(URL)
  /// GraphCode's own `graphcode://` links.
  case app(URL)
  case file(NodFileReference)
  /// A heading in the same reply.
  case heading(String)
  /// The words name one site and the address is another.
  case misleading(says: String, URL)

  init?(_ address: String) {
    let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !address.isEmpty else { return nil }
    if address.hasPrefix("#") {
      self = .heading(String(address.dropFirst()))
      return
    }
    if let colon = address.firstIndex(of: ":"),
      address[..<colon].allSatisfy({ $0.isLetter || $0.isNumber || "+-.".contains($0) }),
      address.first?.isLetter == true,
      address[address.index(after: colon)...].first?.isNumber != true
    {
      guard let url = URL(string: address) else { return nil }
      switch address[..<colon].lowercased() {
      case NodLinkText.misleadingScheme:
        guard let (says, url) = NodLinkText.misleading(address) else { return nil }
        self = .misleading(says: says, url)
      case "http", "https":
        guard url.host()?.isEmpty == false else { return nil }
        self = .web(url)
      case "mailto": self = .mail(url)
      case "graphcode": self = .app(url)
      case "file":
        self = .file(NodFileReference(file: url))
      default: return nil
      }
      return
    }
    guard let file = NodFileReference(address.removingPercentEncoding ?? address) else {
      return nil
    }
    self = .file(file)
  }

  static func address(in value: Any?) -> String? {
    (value as? URL)?.absoluteString ?? value as? String
  }
}

/// A file named in a reply: `NodStyle.swift:28`, `Sources/App.swift#L3-L9` or
/// `PROTOCOL.md#launch`.
struct NodFileReference: Equatable, Hashable, Sendable {
  var path: String
  var lines: ClosedRange<Int>?
  var section: String?

  var name: String { (path as NSString).lastPathComponent }
  var fileExtension: String { (path as NSString).pathExtension.lowercased() }
  var isMarkdown: Bool { ["md", "markdown", "mdx"].contains(fileExtension) }
  var isImage: Bool {
    ["png", "jpg", "jpeg", "gif", "webp", "heic", "tiff", "bmp", "svg"].contains(fileExtension)
  }

  /// `:28` or `:28-31`, as the chip shows it.
  var lineLabel: String? {
    lines.map { $0.count == 1 ? ":\($0.lowerBound)" : ":\($0.lowerBound)-\($0.upperBound)" }
  }

  init(path: String, lines: ClosedRange<Int>? = nil, section: String? = nil) {
    self.path = path
    self.lines = lines
    self.section = section
  }

  init(file url: URL) {
    path = url.path(percentEncoded: false)
    if path.count > 1, path.hasSuffix("/") { path.removeLast() }
    guard let fragment = url.fragment(percentEncoded: false), !fragment.isEmpty else { return }
    let numbers = fragment.split(separator: "-").map { Int($0.drop { $0 == "L" }) }
    if fragment.hasPrefix("L"), let first = numbers.first ?? nil {
      lines = Self.range(first, numbers.count > 1 ? numbers[1] : nil)
    } else {
      section = fragment
    }
  }

  /// `nil` when `text` does not read as the name of a file.
  init?(_ text: String) {
    var path = text
    var lines: ClosedRange<Int>?
    var section: String?
    if let hash = path.lastIndex(of: "#") {
      let anchor = String(path[path.index(after: hash)...])
      path = String(path[..<hash])
      let numbers = anchor.split(separator: "-").map { Int($0.drop { $0 == "L" }) }
      if anchor.hasPrefix("L"), let first = numbers.first ?? nil {
        lines = Self.range(first, numbers.count > 1 ? numbers[1] : nil)
      } else {
        section = anchor
      }
    } else if let colon = path.lastIndex(of: ":"), colon != path.startIndex {
      // `file:28`, `file:28-31`, and `file:28:5` as compilers write it.
      let isNumbers = { (part: Substring) in
        part.first?.isNumber == true && part.allSatisfy { $0.isNumber || $0 == "-" || $0 == "–" }
      }
      var tail = path[path.index(after: colon)...]
      guard isNumbers(tail) else { return nil }
      path = String(path[..<colon])
      if let earlier = path.lastIndex(of: ":"), isNumbers(path[path.index(after: earlier)...]) {
        tail = path[path.index(after: earlier)...]
        path = String(path[..<earlier])
      }
      let numbers = tail.split { $0 == "-" || $0 == "–" }.map { Int($0) }
      guard let first = numbers.first ?? nil else { return nil }
      lines = Self.range(first, numbers.count > 1 ? numbers[1] : nil)
    }
    guard Self.isFileName(path) else { return nil }
    self.init(path: path, lines: lines, section: section)
  }

  private static func range(_ first: Int, _ last: Int?) -> ClosedRange<Int> {
    guard let last, last > first else { return first...first }
    return first...last
  }

  private static let knownNames: Set<String> = [
    "Makefile", "Dockerfile", "LICENSE", "Gemfile", "Podfile", "Rakefile", "Procfile",
  ]
  private static let knownExtensions: Set<String> = [
    "swift", "ts", "tsx", "js", "jsx", "mjs", "cjs", "json", "jsonl", "md", "mdx", "markdown",
    "txt", "py", "rb", "go", "rs", "c", "h", "m", "mm", "cpp", "hpp", "cc", "java", "kt", "kts",
    "zig", "sh", "bash", "zsh", "fish", "yml", "yaml", "toml", "ini", "cfg", "conf", "env",
    "lock", "html", "htm", "css", "scss", "sass", "less", "vue", "svelte", "sql", "graphql",
    "proto", "xml", "plist", "strings", "entitlements", "xcconfig", "pbxproj", "storyboard",
    "xib", "metal", "gradle", "properties", "csv", "tsv", "log", "patch", "diff", "png", "jpg",
    "jpeg", "gif", "webp", "svg", "heic", "ico", "pdf", "mp4", "mov", "ps1", "bat", "cmd", "cs",
    "php", "pl", "lua", "r", "dart", "ex", "exs", "erl", "hs", "scala", "clj", "tf", "nix",
    "cmake", "mk", "gitignore", "zshrc", "bashrc", "zshenv", "dockerignore", "editorconfig",
  ]

  private static func isFileName(_ path: String) -> Bool {
    guard !path.isEmpty, path.count < 400, !path.hasPrefix("-"),
      !path.contains(where: { "\n\t*?<>|\"'`=(){};,$".contains($0) }), !path.hasSuffix(" ")
    else { return false }
    let name = (path as NSString).lastPathComponent
    if knownNames.contains(name) { return true }
    if path.contains(" "), !path.contains("/") { return false }
    let fileExtension =
      name.hasPrefix(".") && !name.dropFirst().contains(".")
      ? String(name.dropFirst()) : (name as NSString).pathExtension
    return knownExtensions.contains(fileExtension.lowercased())
      && name.count > fileExtension.count
  }
}
