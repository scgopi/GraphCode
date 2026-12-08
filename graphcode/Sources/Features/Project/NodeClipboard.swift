import AppKit
import Foundation

/// Copy Loop and Paste Loops: Export and Import through the pasteboard instead of a
/// save panel. The copy is a real export zip in a temporary folder, and the pasteboard
/// carries the *file*, so it pastes anywhere a file does — Finder, Mail, a chat — and
/// into any GraphCode canvas, local or remote, where Paste imports it exactly as
/// Import Loops… would. A bundle zip copied in Finder pastes the same way.
enum NodeClipboard {
  static let folder = FileManager.default.temporaryDirectory
    .appendingPathComponent("GraphCode Clipboard", isDirectory: true)

  /// Where the next copy is written: a folder of its own, so the file keeps the loop's
  /// readable name wherever it is pasted. Earlier copies are cleared — the pasteboard
  /// only ever holds one.
  static func freshZipURL(named title: String, under root: URL = folder) -> URL? {
    let fileManager = FileManager.default
    try? fileManager.removeItem(at: root)
    let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
    do {
      try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
    } catch {
      return nil
    }
    return directory.appendingPathComponent(fileName(for: title))
  }

  static func fileName(for title: String) -> String {
    let cleaned =
      title
      .replacingOccurrences(of: "/", with: "-")
      .replacingOccurrences(of: ":", with: "-")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return (cleaned.isEmpty ? "Loops" : cleaned) + ".zip"
  }

  @MainActor
  @discardableResult
  static func place(_ zip: URL, on pasteboard: NSPasteboard = .general) -> Bool {
    pasteboard.clearContents()
    return pasteboard.writeObjects([zip as NSURL])
  }

  @MainActor
  static func bundleURL(on pasteboard: NSPasteboard = .general) -> URL? {
    let urls =
      pasteboard.readObjects(
        forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    return urls.first {
      $0.pathExtension.lowercased() == "zip" && FileManager.default.isReadableFile(atPath: $0.path)
    }
  }
}
