import Foundation
import GraphcodeKit

/// A turn's opening message as a person would recognise it. The daemon starts a loop with a
/// line that points at a file, because a long prompt cannot be typed; the chat shows what is
/// in the file instead.
enum NodPromptText {
  static let started = "Start on this loop's goal."

  static func shown(
    _ text: String,
    read: (String) -> String? = { path in
      guard path.hasPrefix(SupportDirectory.url.path) else { return nil }
      return try? String(contentsOfFile: path, encoding: .utf8)
    }
  ) -> String {
    var text = text
    if let wake = text.range(
      of: #"Read your loop memory at .+? before starting\."#, options: .regularExpression)
    {
      text.removeSubrange(wake)
    }
    let pointer =
      #"Your complete instructions are in the file at (.+?) - read that file first and carry out everything it says\."#
    if let expression = try? NSRegularExpression(pattern: pointer),
      let match = expression.firstMatch(
        in: text, range: NSRange(text.startIndex..., in: text)),
      let whole = Range(match.range, in: text), let path = Range(match.range(at: 1), in: text)
    {
      let content = read(String(text[path])).map {
        // The file repeats the memory line for the agent's sake.
        $0.replacingOccurrences(
          of: #"Read your loop memory at .+? before starting\."#, with: "",
          options: .regularExpression)
      }
      text.replaceSubrange(whole, with: content ?? "")
    }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? started : trimmed
  }
}
