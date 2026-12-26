import Foundation
import Testing

@testable import GraphcodeKit

/// Which of this Mac's workspaces uses a host.
@Suite
struct HostWorkspacesTests {
  private let project = "ssh://me@box.example/srv/app"
  private let box = RemoteProjectLocation.parse(projectPath: "ssh://me@box.example/srv/app")!

  /// `body` gets the asking workspace and two others, "work" and "home".
  private func withWorkspaces(_ body: ([Workspace]) async throws -> Void) async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("hws-\(UUID().uuidString.prefix(8))", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let all = ["mine", "work", "home"].map {
      Workspace(slug: $0, url: root.appendingPathComponent($0, isDirectory: true))
    }
    for workspace in all {
      try FileManager.default.createDirectory(at: workspace.url, withIntermediateDirectories: true)
    }
    try await body(all)
  }

  private func hosts(_ all: [Workspace]) -> HostWorkspaces {
    HostWorkspaces(besides: all[0].url, among: all)
  }

  private func using(_ all: [Workspace]) throws -> String {
    try hosts(all).using(box) ?? "nobody"
  }

  private func owning(_ all: [Workspace]) throws -> String {
    try hosts(all).owning(box) ?? "nobody"
  }

  private func open(_ path: String, in workspace: Workspace) {
    ProjectPersistence(baseDirectory: workspace.url).saveOpenProjects([path])
  }

  @Test
  func anOpenProjectOnTheHostCountsAsUsingIt() async throws {
    try await withWorkspaces { all in
      let before = try using(all)
      #expect(before == "nobody")
      open("ssh://me@other.example/srv/app", in: all[1])
      open("/srv/app", in: all[2])
      #expect(try using(all) == "nobody")
      open("ssh://me@box.example/srv/else", in: all[2])
      #expect(try using(all) == "home")
      #expect(try owning(all) == "nobody")
    }
  }

  @Test
  func aHandedOverProjectCountsAsOwning() async throws {
    try await withWorkspaces { all in
      try DelegatedProjects(directory: all[1].url).add(macName: "ssh://me@box.example/srv/else")
      #expect(try using(all) == "work")
      #expect(try owning(all) == "work")
    }
  }

  @Test
  func aHostThatStaysConnectedWithoutAProjectIsTaken() async throws {
    try await withWorkspaces { all in
      try DelegatedProjects(directory: all[1].url).setStaysConnected(true, box)
      #expect(try owning(all) == "work")
    }
  }

  @Test
  func theAskingWorkspaceIsNeverNamedUnderAnyPath() async throws {
    try await withWorkspaces { all in
      open(project, in: all[0])
      let link = all[0].url.deletingLastPathComponent().appendingPathComponent("link")
      try FileManager.default.createSymbolicLink(at: link, withDestinationURL: all[0].url)
      let known = all + [Workspace(slug: "link", url: link)]
      #expect(try using(known) == "nobody")
    }
  }

  @Test(arguments: ["open-projects.json", DelegatedProjects.fileName])
  func aWorkspaceThatCannotBeReadIsNotTakenForFree(file: String) async throws {
    try await withWorkspaces { all in
      try Data("{".utf8).write(to: all[1].url.appendingPathComponent(file))
      #expect(throws: HostWorkspaces.ReadError.unreadable(workspace: "work")) {
        try hosts(all).using(box)
      }
    }
  }

  @Test
  func askingLeavesNoFiles() async throws {
    try await withWorkspaces { all in
      _ = try hosts(all).using(box)
      _ = hosts(all).withHubID(UUID())
      for workspace in all {
        let files = try FileManager.default.contentsOfDirectory(atPath: workspace.url.path)
        #expect(files.isEmpty)
      }
    }
  }

  @Test
  func theHubThatHoldsAHostIsNamed() async throws {
    try await withWorkspaces { all in
      let mine = try HostTunnel.hubID(in: all[0].url)
      let work = try HostTunnel.hubID(in: all[1].url)
      let hosts = hosts(all)
      #expect(hosts.withHubID(work) == "work")
      #expect(hosts.withHubID(mine) == nil)
      #expect(
        hosts.whoHolds("box", work, asking: all[0].url).contains("workspace work on this Mac"))
      #expect(
        hosts.whoHolds("box", UUID(), asking: all[0].url).hasPrefix(
          "another Mac is already connected to box"))
      let unsure = "another Mac, or another graphcode workspace on this one"
      #expect(hosts.whoHolds("box", nil, asking: all[0].url).hasPrefix(unsure))
      #expect(hosts.whoHolds("box", mine, asking: all[0].url).hasPrefix(unsure))
    }
  }

  @Test
  func aProjectOnAnotherWorkspacesHostCannotBeAddedHere() async throws {
    try await withWorkspaces { all in
      try DelegatedProjects(directory: all[1].url).add(macName: "ssh://me@box.example/srv/else")
      let known = "ssh://me@box.example/srv/known"
      ProjectPersistence(baseDirectory: all[0].url)
        .recordOpened(ProjectRef(path: known, name: "known"))
      let registry = ProjectRegistry(
        persistenceDirectory: all[0].url, ensureSession: { _, _ in },
        restoreRebootedSessions: nil, terminateSession: { _, _ in }, restartSession: nil,
        evaluatePredicate: { _ in false }, checkPredicate: nil, deliverMessage: nil,
        awaitRenameWindow: nil, captureScript: nil, readUsage: nil, readGoalVerdict: nil,
        readActivity: nil, readSummary: nil, readSessionTitle: nil,
        readCurrentSessionTitle: nil, readPresence: nil, sessionAlive: nil,
        sessionLiveness: nil, composeBoard: nil,
        startQuickChat: { _, _ in .failure(.unavailable("test")) },
        terminateQuickChat: { _, _ in .success(()) }, quickChatExists: { _, _ in false },
        enumerateQuickChatSessions: { [] }, releaseRemoteHost: nil, admitRemoteHost: nil)
      await registry.setWorkspaces(all)
      let window = Window()
      await registry.addConnection(id: window.id, connection: window)
      // Only a window may add a project of another machine.
      await registry.handle(.restoreOpenProjects, connectionID: window.id)

      let refused = await registry.apply(.openProject(path: project), connectionID: window.id)
      #expect(refused?.error?.contains("workspace work") == true)
      #expect(ProjectPersistence(baseDirectory: all[0].url).loadOpenProjects().isEmpty)
      // One that was here before stays reachable, and so does any other machine.
      for path in [known, "ssh://me@other.example/srv/app"] {
        let opened = await registry.apply(.openProject(path: path), connectionID: window.id)
        #expect(opened?.succeeded == true, "\(path): \(opened?.error ?? "")")
      }
    }
  }
}
