import AppKit
import UniformTypeIdentifiers

/// The programs outside GraphCode that a file or link can go to.
///
/// A reply can name any file, and the app macOS picks for a file may run it: Terminal runs a
/// `.command`. So a file only ever goes to a program chosen here, never to its own default.
@MainActor
enum NodEditor {
  /// What asks the Mac to do something, so that tests can watch instead.
  struct Desk {
    var open: (_ url: URL, _ app: URL) -> Void
    var openLink: (URL) -> Void
    var reveal: (URL) -> Void
    /// The app that opens this kind of file by default.
    var app: (UTType) -> URL?
    var apps: (UTType) -> [URL]
    var appWithIdentifier: (String) -> URL?
    var identifier: (_ app: URL) -> String?
  }

  static var desk = Desk(
    open: {
      NSWorkspace.shared.open(
        [$0], withApplicationAt: $1, configuration: NSWorkspace.OpenConfiguration())
    },
    openLink: { NSWorkspace.shared.open($0) },
    reveal: { NSWorkspace.shared.activateFileViewerSelecting([$0]) },
    app: { NSWorkspace.shared.urlForApplication(toOpen: $0) },
    apps: { NSWorkspace.shared.urlsForApplications(toOpen: $0) },
    appWithIdentifier: { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) },
    identifier: { Bundle(url: $0)?.bundleIdentifier })

  static var browserName: String {
    guard let url = URL(string: "https://graphcode.app"),
      let app = NSWorkspace.shared.urlForApplication(toOpen: url)
    else { return "Your Browser" }
    return app.deletingPathExtension().lastPathComponent
  }

  /// Web and mail addresses only.
  static func openOutside(_ url: URL) {
    guard ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") else { return }
    desk.openLink(url)
  }

  static func reveal(_ url: URL) { desk.reveal(url) }

  static func preview(_ url: URL) {
    guard isPlainFile(url), let app = desk.appWithIdentifier("com.apple.Preview") else {
      return reveal(url)
    }
    desk.open(url, app)
  }

  /// Programs that show a file's text and do not run it. macOS also lists terminals, script
  /// runners and browsers as able to open text, so anything not named here is left out.
  static let editors: Set<String> = [
    "com.apple.TextEdit", "com.apple.dt.Xcode", "com.microsoft.VSCode",
    "com.microsoft.VSCodeInsiders", "com.vscodium", "com.todesktop.230313mzl4w4u92",
    "com.exafunction.windsurf", "dev.zed.Zed", "dev.zed.Zed-Preview",
    "com.sublimetext.3", "com.sublimetext.4", "com.barebones.bbedit", "com.macromates.TextMate",
    "com.panic.Nova", "com.coteditor.CotEditor", "org.vim.MacVim", "org.gnu.Emacs",
    "com.jetbrains.intellij", "com.jetbrains.intellij.ce", "com.jetbrains.WebStorm",
    "com.jetbrains.pycharm", "com.jetbrains.pycharm.ce", "com.jetbrains.goland",
    "com.jetbrains.CLion", "com.jetbrains.rubymine", "com.jetbrains.PhpStorm",
    "com.jetbrains.rustrover", "com.jetbrains.fleet", "com.google.android.studio",
  ]

  /// Editors whose own links open a file at a line.
  private static let schemes = [
    "com.microsoft.VSCode": "vscode", "com.microsoft.VSCodeInsiders": "vscode-insiders",
    "com.todesktop.230313mzl4w4u92": "cursor", "dev.zed.Zed": "zed",
    "com.exafunction.windsurf": "windsurf",
  ]

  static func open(_ url: URL, line: Int?) {
    guard isPlainFile(url), let app = Self.editor() else { return reveal(url) }
    var target: URL = url
    if let line, let atLine = Self.link(url, line: line, editor: desk.identifier(app)) {
      target = atLine
    }
    desk.open(target, app)
  }

  /// The person's editor for source code, then for text, then any other editor there is.
  static func editor() -> URL? {
    let kinds: [UTType] = [.swiftSource, .sourceCode, .plainText]
    var candidates: [URL] = []
    for kind in kinds {
      if let app = desk.app(kind) { candidates.append(app) }
    }
    for kind in kinds { candidates.append(contentsOf: desk.apps(kind)) }
    for app in candidates {
      if let identifier = desk.identifier(app), editors.contains(identifier) { return app }
    }
    return nil
  }

  /// Folders, app bundles and other packages are not, also behind a symbolic link.
  static func isPlainFile(_ url: URL) -> Bool {
    let real = url.resolvingSymlinksInPath()
    let values = try? real.resourceValues(forKeys: [.isRegularFileKey, .isPackageKey])
    return values?.isRegularFile == true && values?.isPackage != true
  }

  static func link(_ url: URL, line: Int, editor: String?) -> URL? {
    guard let editor, let scheme = schemes[editor] else { return nil }
    return URL(string: "\(scheme)://file\(url.path(percentEncoded: true)):\(line)")
  }

  static func copyPicture(_ url: URL) {
    guard let image = NSImage(contentsOf: url) else { return }
    NSPasteboard.general.clearContents()
    NSPasteboard.general.writeObjects([image])
  }

  static func save(_ url: URL) {
    let panel = NSSavePanel()
    panel.nameFieldStringValue = url.lastPathComponent
    guard panel.runModal() == .OK, let target = panel.url else { return }
    try? Data(contentsOf: url).write(to: target)
  }
}
