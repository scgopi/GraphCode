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

  /// Rides beside the zip when the loop was *cut* rather than copied: which folder and
  /// loop it came from, so a paste into that same folder re-wires the loop in place and a
  /// paste anywhere else imports it and then deletes the source.
  struct CutMarker: Codable, Equatable, Sendable {
    let projectPath: String
    let nodeID: UUID
  }

  static let cutMarkerType = NSPasteboard.PasteboardType("app.graphcode.cut-loop")

  @MainActor
  @discardableResult
  static func place(
    _ zip: URL, cut: CutMarker? = nil, on pasteboard: NSPasteboard = .general
  ) -> Bool {
    pasteboard.clearContents()
    guard let cut, let marker = try? JSONEncoder().encode(cut) else {
      return pasteboard.writeObjects([zip as NSURL])
    }
    let item = NSPasteboardItem()
    item.setString(zip.absoluteString, forType: .fileURL)
    item.setData(marker, forType: cutMarkerType)
    return pasteboard.writeObjects([item])
  }

  @MainActor
  static func cutMarker(on pasteboard: NSPasteboard = .general) -> CutMarker? {
    guard bundleURL(on: pasteboard) != nil,
      let data = pasteboard.data(forType: cutMarkerType)
    else { return nil }
    return try? JSONDecoder().decode(CutMarker.self, from: data)
  }

  /// Empties the pasteboard when it still holds this cut — after the move lands, or when
  /// the cut is cancelled — so a second paste can never move the same loop twice.
  @MainActor
  static func clearCut(_ cut: CutMarker, on pasteboard: NSPasteboard = .general) {
    guard cutMarker(on: pasteboard) == cut else { return }
    pasteboard.clearContents()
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
