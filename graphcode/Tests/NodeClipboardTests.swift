import AppKit
import Foundation
import Testing

@testable import GraphcodeKit
@testable import graphcode

/// Copy Loop / Paste Loops: an export zip carried on the pasteboard as a file.
@Suite
@MainActor
struct NodeClipboardTests {
  private static func pasteboard() -> NSPasteboard {
    let board = NSPasteboard(name: NSPasteboard.Name("graphcode.test.\(UUID().uuidString)"))
    board.clearContents()
    return board
  }

  private static func scratch() -> URL {
    FileManager.default.temporaryDirectory
      .appendingPathComponent("node-clipboard-\(UUID().uuidString)", isDirectory: true)
  }

  @Test
  func theCopiedFileIsNamedAfterTheLoop() {
    #expect(NodeClipboard.fileName(for: "Fix: login/logout") == "Fix- login-logout.zip")
    #expect(NodeClipboard.fileName(for: "   ") == "Loops.zip")
  }

  @Test
  func aNewCopyClearsTheLastOne() throws {
    let root = Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let first = try #require(NodeClipboard.freshZipURL(named: "One", under: root))
    try Data("zip".utf8).write(to: first)

    let second = try #require(NodeClipboard.freshZipURL(named: "Two", under: root))

    #expect(!FileManager.default.fileExists(atPath: first.path))
    #expect(second.lastPathComponent == "Two.zip")
    #expect(FileManager.default.fileExists(atPath: second.deletingLastPathComponent().path))
  }

  @Test
  func aCopiedLoopPastesBackAsTheSameLoop() async throws {
    let root = Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = ProjectRef(path: root.path, name: "source")
    let parent = LoopNode(title: "Lead", loopType: .goalBased, goal: GoalSpec(summary: "ship"))
    let child = LoopNode(
      title: "Worker", loopType: .goalBased, goal: GoalSpec(summary: "help"),
      createdBy: parent.id)
    let graph = LoopGraph(project: project, nodes: [parent, child])
    let persistence = ProjectPersistence(baseDirectory: root)
    let bundle = try #require(
      try await persistence.createExportBundle(
        for: [parent.id], from: graph, projectPath: project.path))

    let zip = try #require(NodeClipboard.freshZipURL(named: parent.title, under: root))
    #expect(bundle.writeToZip(at: zip.path) != nil)
    let board = Self.pasteboard()
    #expect(NodeClipboard.place(zip, on: board))

    let pasted = try #require(NodeClipboard.bundleURL(on: board))
    let read = try #require(GraphExportBundle.readFromZip(at: pasted.path))
    #expect(Set(read.graphSnapshot.nodes.map(\.title)) == ["Lead", "Worker"])
  }

  @Test
  func aPasteboardWithoutABundleZipPastesNothing() throws {
    let root = Self.scratch()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let text = root.appendingPathComponent("notes.txt")
    try Data("hi".utf8).write(to: text)
    let board = Self.pasteboard()
    board.writeObjects([text as NSURL])
    #expect(NodeClipboard.bundleURL(on: board) == nil)

    board.clearContents()
    board.setString("/tmp/whatever.zip", forType: .string)
    #expect(NodeClipboard.bundleURL(on: board) == nil)

    board.clearContents()
    board.writeObjects([root.appendingPathComponent("gone.zip") as NSURL])
    #expect(NodeClipboard.bundleURL(on: board) == nil)
  }
}
