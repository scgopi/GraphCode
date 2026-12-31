import AppKit
import GraphcodeKit
import ImageIO

/// A picture in the chat and where it comes from.
struct NodPicture: Equatable, Sendable, Identifiable {
  enum Source: Equatable, Hashable, Sendable {
    case file(String)
    case missing(String)
    /// On this Mac but not in the project, so it is not read before the person asks.
    case outside(String)
    /// Never fetched before the person asks: a request tells that site they are here.
    case web(URL)
  }

  var alt: String
  var source: Source
  /// In pixels, read from the file's head so that its room can be kept.
  var size: CGSize?

  var id: Source { source }

  var name: String {
    switch source {
    case .file(let path), .missing(let path), .outside(let path):
      return (path as NSString).lastPathComponent
    case .web(let url): return url.lastPathComponent
    }
  }

  var markdown: String {
    let address =
      switch source {
      case .file(let path), .missing(let path), .outside(let path): path
      case .web(let url): url.absoluteString
      }
    let needsMarks = address.contains { " ()<>".contains($0) }
    let target =
      needsMarks ? "<\(address.replacingOccurrences(of: ">", with: "%3E"))>" : address
    return "![\(NodCellSource.escaped(alt))](\(target))"
  }

  /// On a Retina screen: 256 pixels are 128 points.
  var points: CGSize? { size.map { CGSize(width: $0.width / 2, height: $0.height / 2) } }

  /// Too tall for one look, so its top is shown with a button for the rest.
  var isTall: Bool {
    points.map { $0.height > Self.tallest && $0.height > $0.width * 1.3 } ?? false
  }

  static let tallest: CGFloat = 480

  init(alt: String, source: Source, size: CGSize? = nil) {
    self.alt = alt
    self.source = source
    self.size = size
  }

  init(alt: String = "", path: String) {
    self.init(alt: alt, source: .file(path), size: Self.size(of: path))
  }

  init(file: NodFoundFile) { self.init(path: file.path) }

  static func arePair(_ pictures: some Collection<NodPicture>) -> Bool {
    pair(in: Array(pictures)) != nil
  }

  /// Two pictures whose words begin with Before and After.
  static func pair(in pictures: [NodPicture]) -> (before: NodPicture, after: NodPicture)? {
    guard pictures.count == 2 else { return nil }
    let named = { (picture: NodPicture, word: String) in
      picture.alt.lowercased().prefix { $0.isLetter } == word
    }
    let (one, two) = (pictures[0], pictures[1])
    if named(one, "before"), named(two, "after") { return (one, two) }
    if named(one, "after"), named(two, "before") { return (two, one) }
    return nil
  }

  static func size(of path: String) -> CGSize? {
    let options = [kCGImageSourceShouldCache: false] as CFDictionary
    guard
      let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, options),
      let found = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
      let width = found[kCGImagePropertyPixelWidth] as? CGFloat,
      let height = found[kCGImagePropertyPixelHeight] as? CGFloat, width > 0, height > 0
    else { return nil }
    // From 5 on, the camera was held sideways.
    let turned = (found[kCGImagePropertyOrientation] as? Int ?? 1) > 4
    return turned ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
  }

  static func read(_ path: String, longestSide: CGFloat) -> CGImage? {
    guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else {
      return NSImage(contentsOfFile: path)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: longestSide,
    ]
    return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
      ?? NSImage(contentsOfFile: path)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
  }
}

extension NodFileFacts {
  func picture(alt: String, address: String) -> NodPicture {
    switch NodLink(address) {
    case .web(let url)?: return NodPicture(alt: alt, source: .web(url))
    case .file(let reference)?:
      guard let file = find(reference) else {
        return NodPicture(alt: alt, source: .missing(reference.path))
      }
      switch file.place {
      case .project: return NodPicture(alt: alt, path: file.path)
      case .missing: return NodPicture(alt: alt, source: .missing(reference.path))
      case .outside: return NodPicture(alt: alt, source: .outside(file.path))
      }
    default: return NodPicture(alt: alt, source: .missing(address))
    }
  }
}

/// Pictures that are already in memory, and the ones from the web that a person asked for.
@MainActor
@Observable
final class NodPictureStore {
  static let shared = NodPictureStore()
  static let sitesKey = "nodPictureSites"
  private static let mostBytes = 25_000_000

  private(set) var web: [URL: NSImage] = [:]
  private(set) var loading: Set<URL> = []
  private(set) var failed: Set<URL> = []
  @ObservationIgnored private let files = NSCache<NSString, NSImage>()
  @ObservationIgnored private let defaults: UserDefaults
  @ObservationIgnored private let fetch: @Sendable (URL) async throws -> Data

  init(
    defaults: UserDefaults = .standard,
    fetch: @escaping @Sendable (URL) async throws -> Data = { try await NodPictureStore.get($0) }
  ) {
    self.defaults = defaults
    self.fetch = fetch
    files.countLimit = 60
  }

  func isAllowed(_ url: URL) -> Bool {
    guard let host = url.host()?.lowercased() else { return false }
    return (defaults.stringArray(forKey: Self.sitesKey) ?? []).contains(host)
  }

  func allow(_ url: URL) {
    guard let host = url.host()?.lowercased(), !isAllowed(url) else { return }
    defaults.set(
      (defaults.stringArray(forKey: Self.sitesKey) ?? []) + [host], forKey: Self.sitesKey)
  }

  func load(_ url: URL) async {
    guard web[url] == nil, loading.insert(url).inserted else { return }
    failed.remove(url)
    defer { loading.remove(url) }
    guard let data = try? await fetch(url), data.count <= Self.mostBytes,
      let image = NSImage(data: data), image.isValid
    else {
      failed.insert(url)
      return
    }
    web[url] = image
  }

  func file(_ path: String, longestSide: CGFloat) async -> NSImage? {
    // A picture that was made again has the same name and another date.
    let changed = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate]
    let key = "\(path) \(longestSide) \(changed ?? "")" as NSString
    if let image = files.object(forKey: key) { return image }
    let read = await Task.detached { NodPicture.read(path, longestSide: longestSide) }.value
    guard let read else { return nil }
    let image = NSImage(
      cgImage: read, size: NSSize(width: read.width / 2, height: read.height / 2))
    files.setObject(image, forKey: key)
    return image
  }

  /// No cookies and nothing kept: the site learns of one request and no more.
  nonisolated static func get(_ url: URL) async throws -> Data {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpShouldSetCookies = false
    configuration.timeoutIntervalForRequest = 20
    let session = URLSession(configuration: configuration)
    defer { session.finishTasksAndInvalidate() }
    let (data, response) = try await session.data(from: url)
    guard (response as? HTTPURLResponse)?.statusCode == 200 else {
      throw URLError(.badServerResponse)
    }
    return data
  }
}
