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
    let note = AboutPanel.note(
      isServing: true, isRampedOn: false, mayHaveProjectOnHost: true, workspace: work)
    #expect(note?.hasSuffix("Remote daemons: off, but a project still runs on its host") == true)
  }

  @Test
  func itDoesNotSpeakOfAProjectWhenOnlyTheDaemonWasLeftThere() throws {
    let note = AboutPanel.note(
      isServing: true, isRampedOn: false, mayHaveProjectOnHost: false, workspace: work)
    #expect(
      note?.hasSuffix("Remote daemons: off, but GraphCode’s daemon is still on a host") == true)

    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("about-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    #expect(!RemoteDaemons.mayHaveProjectOnHost(directory: directory))
    let list = DelegatedProjects(directory: directory)
    let location = try #require(RemoteProjectLocation.parse(projectPath: "ssh://dev@box/srv/app"))
    try list.setStaysConnected(true, location)
    #expect(!RemoteDaemons.mayHaveProjectOnHost(directory: directory))
    try Data("{".utf8).write(to: list.fileURL)
    #expect(RemoteDaemons.mayHaveProjectOnHost(directory: directory))
  }
}
