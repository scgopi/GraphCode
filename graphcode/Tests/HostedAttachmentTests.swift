import Foundation
import Testing

@testable import GraphcodeKit

/// Images for a project its host's own daemon runs. That daemon keeps a loop's memory under
/// the project's path there, not under the Mac's name for it.
@Suite
struct HostedAttachmentTests {
  private let nodeID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
  private let macName = "ssh://dev@build-box:2222/home/dev/link"
  private let hostName = "/data/widget"

  private func withDirectory(_ body: (URL) throws -> Void) throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("hat-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try body(directory)
  }

  private func command(_ projectPath: String, _ list: DelegatedProjects) throws -> String {
    let request = try RemoteAttachmentUpload.request(
      Data([1, 2, 3]), fileName: "paste-1.png", projectPath: projectPath, nodeID: nodeID,
      list: list)
    return try #require(request.arguments.last)
  }

  private func folder(_ projectPath: String) -> String {
    String(
      RemoteGraphAccess.memoryDirectory(forProjectPath: projectPath, nodeID: nodeID).dropFirst(2))
  }

  @Test
  func anImageGoesWhereTheHostKeepsTheLoop() throws {
    try withDirectory { directory in
      let list = DelegatedProjects(directory: directory)
      try list.add(macName: macName)
      try list.recordHostName(hostName, forMacName: macName)
      let command = try command(macName, list)
      #expect(command.contains(folder(hostName) + "/attachments/paste-1.png"))
      #expect(!command.contains(folder(macName)))
    }
  }

  @Test
  func anImageOfAProjectTheMacRunsGoesWhereItAlwaysDid() throws {
    try withDirectory { directory in
      let list = DelegatedProjects(directory: directory)
      let before = try command(macName, list)
      #expect(before.contains(folder(macName) + "/attachments/paste-1.png"))
      let other = "ssh://dev@build-box:2222/home/dev/other"
      try list.add(macName: other)
      try list.recordHostName("/data/other", forMacName: other)
      #expect(try command(macName, list) == before)
    }
  }

  @Test
  func anImageIsRefusedInWordsWhileTheFolderIsNotKnown() throws {
    try withDirectory { directory in
      let list = DelegatedProjects(directory: directory)
      try list.add(macName: macName)
      #expect(throws: RemoteAttachmentUploadError.hostNotReady("build-box")) {
        try command(macName, list)
      }
      try Data("{".utf8).write(to: list.fileURL)
      #expect(throws: RemoteAttachmentUploadError.ownerUnknown) { try command(macName, list) }
      #expect(
        RemoteAttachmentUpload.removalInvocation(
          forProjectPath: macName, nodeIDs: [nodeID], list: list) == nil)
    }
  }

  @Test
  func discardingADraftRemovesTheFolderOnTheHostUnderBothNames() throws {
    try withDirectory { directory in
      let list = DelegatedProjects(directory: directory)
      let before = RemoteAttachmentUpload.removalInvocation(
        forProjectPath: macName, nodeIDs: [nodeID], list: list)
      #expect(before?.last?.contains(folder(hostName)) == false)
      try list.add(macName: macName)
      try list.recordHostName(hostName, forMacName: macName)
      let command = try #require(
        RemoteAttachmentUpload.removalInvocation(
          forProjectPath: macName, nodeIDs: [nodeID], list: list)?.last)
      #expect(command.contains("~/'" + folder(hostName) + "'"))
      #expect(command.contains("~/'" + folder(macName) + "'"))
    }
  }

  @Test
  func aHostGrantsItsLoopsTheirMemoryFolderAndAMacDoesNot() throws {
    try withDirectory { directory in
      let node = LoopNode(id: nodeID, title: "Fix", loopType: .turnBased)
      let paths = {
        ZmxSessionLauncher.workspacePaths(
          forNode: node, projectPath: hostName, supportDirectory: directory)
      }
      let attachments = NodeMemory.attachmentsDirectory(
        forProjectPath: hostName, nodeID: nodeID, baseURL: directory)
      #expect(paths() == [hostName])
      #expect(!FileManager.default.fileExists(atPath: attachments.path))

      try Data().write(to: RemoteDaemons.hostMark(in: directory))
      #expect(paths() == [hostName, attachments.deletingLastPathComponent().path])
      // Codex and Copilot are given a folder that exists, as on a remote launch.
      #expect(FileManager.default.fileExists(atPath: attachments.path))
    }
  }
}
