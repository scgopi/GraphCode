import Foundation

/// What a pane shows when a loop's saved conversation did not resume. Starting over replays
/// the loop's first prompt, so it waits for a yes, and the caller keeps the banked ID until
/// then: closing the pane and opening it again asks again rather than launching.
enum StartOverPrompt {
  static let notice =
    "This loop could not be resumed. Its saved conversation may have been deleted."
  static let question =
    "Type y and press Enter to start over from its first prompt, or close this pane to leave it."

  /// `read` failing is the terminal going away, never an answer.
  static func fragment(endOfInputExit: Int) -> String {
    #"printf '\r\n\033[1;33m── \#(notice) ──\033[0m\r\n\#(question)\r\n'; "#
      + "gc_yes=; until [ \"$gc_yes\" = y ] || [ \"$gc_yes\" = Y ]; do "
      + "printf '> '; IFS= read -r gc_yes || exit \(endOfInputExit); done; "
  }
}
