import Foundation
import GraphcodeKit
import WebKit

/// A web page on this Mac that a person opened, and what it may load.
struct SideFilePage: Equatable, Sendable {
  /// As the person knows it. What is read is always `file`.
  let path: String
  let file: URL
  /// Whether pictures, styles and scripts beside it load, or only the file itself.
  let readsFolder: Bool

  var name: String { (path as NSString).lastPathComponent }

  static func isPage(_ path: String) -> Bool {
    ["html", "htm"].contains((path as NSString).pathExtension.lowercased())
  }

  /// A page reads everything below its folder, so the folder may neither hold nor lie in a place
  /// that keeps private things.
  init(
    path: String, home: String = NSHomeDirectory(), settings: [String] = Self.settingsFolders()
  ) {
    self.path = path
    let real = Self.real(path)
    file = URL(fileURLWithPath: real, isDirectory: false)
    let folder = (real as NSString).deletingLastPathComponent
    let library = (home as NSString).appendingPathComponent("Library")
    let isHidden = (real as NSString).pathComponents.contains { $0.hasPrefix(".") }
    let isLinkedFromElsewhere =
      Self.real((path as NSString).deletingLastPathComponent) != folder
    // The second way to `/Users` is by the data disk, which passes itself off as part of `/`.
    let homes = [home, "/Users", "/System/Volumes/Data/Users", "/Volumes"]
    let holdsPrivatePlace = (homes + settings).contains {
      Self.holds(folder, $0)
    }
    let isInPrivatePlace = ([library] + settings).contains { Self.holds($0, folder) }
    readsFolder =
      !isHidden && !isLinkedFromElsewhere && !holdsPrivatePlace && !isInPrivatePlace
      && !Self.isDiskRoot(folder)
  }

  static func settingsFolders(
    _ environment: [String: String] = ProcessInfo.processInfo.environment
  ) -> [String] {
    [SupportDirectory.url.path]
      + ["CLAUDE_CONFIG_DIR", "CODEX_HOME", "COPILOT_HOME", "XDG_CONFIG_HOME"]
      .compactMap { environment[$0] }
      .filter { !$0.isEmpty }
      .map { ($0 as NSString).expandingTildeInPath }
  }

  // MARK: The disk

  private struct Identity: Equatable {
    var disk: dev_t
    var number: ino_t
  }

  /// Compared as the disk knows folders: a link, another letter case or a second way to the same
  /// place makes no difference.
  private static func identity(_ path: String) -> Identity? {
    var found = stat()
    return stat(path, &found) == 0 ? Identity(disk: found.st_dev, number: found.st_ino) : nil
  }

  /// Foundation's own way leaves `/tmp` and `/var` as the links they are.
  private static func real(_ path: String) -> String {
    guard let found = realpath(path, nil) else { return path }
    defer { free(found) }
    return String(cString: found)
  }

  private static func holds(_ folder: String, _ place: String) -> Bool {
    guard let wanted = identity(folder) else { return false }
    var each = real(place)
    while identity(each) != wanted {
      guard each != "/", !each.isEmpty else { return false }
      each = (each as NSString).deletingLastPathComponent
    }
    return true
  }

  private static func isDiskRoot(_ folder: String) -> Bool {
    folder == "/"
      || identity(folder)?.disk
        != identity((folder as NSString).deletingLastPathComponent)?.disk
  }

  // MARK: Hidden files

  /// `fetch` cannot read a file, but a script tag runs one, and `KEY="…"` in an `.env` is a script.
  @MainActor
  static func hiddenFilesRule() async -> WKContentRuleList? {
    if let compiled { return compiled }
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("graphcode-page-rules-\(getpid())", isDirectory: true)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    compiled = try? await WKContentRuleListStore(url: folder)?.compileContentRuleList(
      forIdentifier: "hidden-files",
      encodedContentRuleList: #"""
        [{"trigger": {"url-filter": "^file:.*/\\."}, "action": {"type": "block"}},
         {"trigger": {"url-filter": "^file:.*/%2e"}, "action": {"type": "block"}},
         {"trigger": {"url-filter": "^file:.*%2f"}, "action": {"type": "block"}}]
        """#)
    return compiled
  }

  @MainActor private static var compiled: WKContentRuleList?
}
