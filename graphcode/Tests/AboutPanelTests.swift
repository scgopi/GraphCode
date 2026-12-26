import AppKit
import Foundation
import Testing

@testable import GraphcodeKit
@testable import graphcode

@Suite
struct AboutPanelTests {
  private var work: Workspace {
    Workspace.workspace(
      for: FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".graphcode-work", isDirectory: true))
  }

  @Test
  func itAddsNothingWhileTheFeatureIsOff() {
    let note = AboutPanel.note(isServing: false, isRampedOn: false, workspace: work)
    #expect(note == nil)
    #expect(AboutPanel.options(note: note).isEmpty)
  }

  @Test
  func itNamesTheFolderTheTrialFileCountsFor() throws {
    let note = try #require(
      AboutPanel.note(isServing: true, isRampedOn: true, workspace: work))
    #expect(note == "Workspace: work (~/.graphcode-work)\nRemote daemons: on")
    let credits = AboutPanel.options(note: note)[.credits] as? NSAttributedString
    #expect(credits?.string == note)
  }

  @Test
  func itSaysWhenOnlyAHandedOverProjectKeepsItRunning() {
    let note = AboutPanel.note(isServing: true, isRampedOn: false, workspace: work)
    #expect(note?.hasSuffix("Remote daemons: off, but a project still runs on its host") == true)
  }
}
