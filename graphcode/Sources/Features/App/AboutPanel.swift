import AppKit
import GraphcodeKit

/// What the About panel adds while remote daemons are in use: the trial file counts for one
/// workspace, so a person with several has to see which folder this window uses.
enum AboutPanel {
  static func note(
    isServing: Bool = RemoteDaemons.isServing, isRampedOn: Bool = RemoteDaemons.isRampedOn,
    mayHaveProjectOnHost: Bool = RemoteDaemons.mayHaveProjectOnHost(),
    workspace: Workspace = .current
  ) -> String? {
    guard isServing else { return nil }
    let state =
      isRampedOn
      ? "on"
      : mayHaveProjectOnHost
        ? "off, but a project still runs on its host"
        : "off, but GraphCode’s daemon is still on a host"
    let folder = (workspace.url.path as NSString).abbreviatingWithTildeInPath
    return "Workspace: \(workspace.name) (\(folder))\nRemote daemons: \(state)"
  }

  static func options(note: String?) -> [NSApplication.AboutPanelOptionKey: Any] {
    guard let note else { return [:] }
    let centered = NSMutableParagraphStyle()
    centered.alignment = .center
    return [
      .credits: NSAttributedString(
        string: note,
        attributes: [
          .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
          .foregroundColor: NSColor.labelColor, .paragraphStyle: centered,
        ])
    ]
  }
}
