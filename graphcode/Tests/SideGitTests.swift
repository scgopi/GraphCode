import AppKit
import ComposableArchitecture
import Foundation
import GraphcodeKit
import SwiftUI
import Testing
import WebKit

@testable import graphcode

/// A repository in a temporary folder, with a bare one beside it as its remote.
private struct SampleRepository {
  let folder: URL
  var path: String { folder.appendingPathComponent("work").path }
  var remote: String { folder.appendingPathComponent("remote.git").path }

  init() async throws {
    folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("side-git-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try await git(["init", "-q", "--bare", "-b", "main", remote], in: folder.path)
    try await git(["init", "-q", "-b", "main", path], in: folder.path)
    try await identify(path)
    try write("a.txt", "one\n")
    try write("b.txt", "one\n")
    try await git(["add", "-A"])
    try await git(["commit", "-q", "-m", "First"])
    try await git(["remote", "add", "origin", remote])
    try await git(["push", "-q", "-u", "origin", "main"])
    try await git(["checkout", "-q", "-b", "work-on-it"])
  }

  func identify(_ path: String) async throws {
    for (key, value) in [
      ("user.name", "Test"), ("user.email", "test@example.invalid"), ("commit.gpgsign", "false"),
      ("core.hooksPath", "/dev/null"), ("credential.helper", ""),
    ] {
      try await git(["config", key, value], in: path)
    }
  }

  @discardableResult
  func git(_ arguments: [String], in directory: String? = nil) async throws -> String {
    try await LocalGit.change(arguments, in: directory ?? path)
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  func write(_ name: String, _ text: String, in directory: String? = nil) throws {
    let url = URL(fileURLWithPath: directory ?? path).appendingPathComponent(name)
    try Data(text.utf8).write(to: url)
  }

  func remove() { try? FileManager.default.removeItem(at: folder) }
}

@MainActor
@Suite
struct SideGitRepositoryTests {
  private let client = SideGitClient.liveValue

  @Test
  func onlyTheTickedFilesAreCommitted() async throws {
    let repository = try await SampleRepository()
    defer { repository.remove() }
    try repository.write("a.txt", "two\n")
    try repository.write("b.txt", "two\n")
    try repository.write("new file.txt", "new\n")
    try repository.write("other.txt", "other\n")
    try await repository.git(["add", "b.txt"])
    try await client.commit(
      repository.path, SideCommit(message: "Change it\n\nBody", paths: ["a.txt", "new file.txt"]))
    let committed = try await repository.git(["show", "--name-only", "--format=%B", "HEAD"])
    #expect(committed == "Change it\n\nBody\n\n\na.txt\nnew file.txt")
    let left = try await repository.git(["status", "--short"])
    #expect(left == "M  b.txt\n?? other.txt")
  }

  @Test
  func aRefusedCommitLeavesTheFolderAsItWas() async throws {
    let repository = try await SampleRepository()
    defer { repository.remove() }
    let hooks = repository.folder.appendingPathComponent("hooks")
    try FileManager.default.createDirectory(at: hooks, withIntermediateDirectories: true)
    let hook = hooks.appendingPathComponent("pre-commit")
    try Data("#!/bin/sh\necho 'lint failed' >&2\nexit 1\n".utf8).write(to: hook)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
    try await repository.git(["config", "core.hooksPath", hooks.path])
    try repository.write("new.txt", "new\n")
    await #expect(throws: LocalGit.Refusal(words: "lint failed")) {
      try await client.commit(repository.path, SideCommit(message: "No", paths: ["new.txt"]))
    }
    #expect(try await repository.git(["status", "--short"]) == "?? new.txt")
  }

  @Test
  func aRemovedFileIsCommittedToo() async throws {
    let repository = try await SampleRepository()
    defer { repository.remove() }
    try FileManager.default.removeItem(atPath: repository.path + "/a.txt")
    try await client.commit(repository.path, SideCommit(message: "Remove a", paths: ["a.txt"]))
    #expect(try await repository.git(["status", "--short"]).isEmpty)
  }

  @Test
  func theBranchSaysWhatIsNotPushed() async throws {
    let repository = try await SampleRepository()
    defer { repository.remove() }
    try repository.write("a.txt", "two\n")
    try await client.commit(repository.path, SideCommit(message: "Two", paths: ["a.txt"]))
    var branch = await client.branch(repository.path)
    #expect(branch.name == "work-on-it")
    #expect(branch.base == "main")
    #expect(branch.unpushed == 1)
    #expect(branch.repository == nil)
    #expect(await client.subjects(repository.path, branch) == ["Two"])
    try await client.push(repository.path, "work-on-it")
    branch = await client.branch(repository.path)
    #expect(branch.unpushed == 0)
    let pushed = try await repository.git(
      ["log", "--format=%s", "-1", "work-on-it"], in: repository.remote)
    #expect(pushed == "Two")
  }

  @Test
  func whatOthersPushedIsTakenInFirst() async throws {
    let repository = try await SampleRepository()
    defer { repository.remove() }
    try await client.push(repository.path, "work-on-it")
    let other = repository.folder.appendingPathComponent("other").path
    try await repository.git(
      ["clone", "-q", "-b", "work-on-it", repository.remote, other], in: repository.folder.path)
    try await repository.identify(other)
    try repository.write("theirs.txt", "x\n", in: other)
    try await repository.git(["add", "-A"], in: other)
    try await repository.git(["commit", "-q", "-m", "Theirs"], in: other)
    try await repository.git(["push", "-q"], in: other)

    try repository.write("a.txt", "mine\n")
    try await client.commit(repository.path, SideCommit(message: "Mine", paths: ["a.txt"]))
    do {
      try await client.push(repository.path, "work-on-it")
      Issue.record("expected the push to be refused")
    } catch {
      let failure = SideGitFailure.push(error.localizedDescription)
      #expect(failure.title == "The push was refused")
      #expect(failure.way == .getChanges)
    }
    try repository.write("b.txt", "still open\n")
    try await client.getChanges(repository.path, "work-on-it")
    try await client.push(repository.path, "work-on-it")
    let log = try await repository.git(["log", "--format=%s", "-2"])
    #expect(log == "Mine\nTheirs")
    #expect(try await repository.git(["status", "--short"]) == "M b.txt")
  }

  @Test
  func editsThatDoNotFitOnTheirsAreNotLostInSilence() async throws {
    let repository = try await SampleRepository()
    defer { repository.remove() }
    try await client.push(repository.path, "work-on-it")
    let other = repository.folder.appendingPathComponent("other").path
    try await repository.git(
      ["clone", "-q", "-b", "work-on-it", repository.remote, other], in: repository.folder.path)
    try await repository.identify(other)
    try repository.write("b.txt", "theirs\n", in: other)
    try await repository.git(["commit", "-q", "-am", "Theirs"], in: other)
    try await repository.git(["push", "-q"], in: other)

    try repository.write("b.txt", "my open edit\n")
    do {
      try await client.getChanges(repository.path, "work-on-it")
      Issue.record("expected to be told")
    } catch {
      #expect((error as? SideGitFailure)?.title == "Your open edits did not fit on top")
    }
    let kept = try await repository.git(["show", "stash@{0}:b.txt"])
    #expect(kept == "my open edit")
  }

  @Test
  func commitsThatDoNotFitChangeNothing() async throws {
    let repository = try await SampleRepository()
    defer { repository.remove() }
    try await client.push(repository.path, "work-on-it")
    let other = repository.folder.appendingPathComponent("other").path
    try await repository.git(
      ["clone", "-q", "-b", "work-on-it", repository.remote, other], in: repository.folder.path)
    try await repository.identify(other)
    try repository.write("a.txt", "theirs\n", in: other)
    try await repository.git(["commit", "-q", "-am", "Theirs"], in: other)
    try await repository.git(["push", "-q"], in: other)

    try repository.write("a.txt", "mine\n")
    try await client.commit(repository.path, SideCommit(message: "Mine", paths: ["a.txt"]))
    try repository.write("b.txt", "open\n")
    let head = try await repository.git(["rev-parse", "HEAD"])
    await #expect(throws: LocalGit.Refusal.self) {
      try await client.getChanges(repository.path, "work-on-it")
    }
    #expect(try await repository.git(["rev-parse", "HEAD"]) == head)
    #expect(try await repository.git(["symbolic-ref", "--short", "HEAD"]) == "work-on-it")
    #expect(try await repository.git(["status", "--short"]) == "M b.txt")
  }

  /// Two people on one branch: the other one has pushed `file` with a line of their own.
  private func pushedByOthers(_ repository: SampleRepository, _ file: String) async throws {
    try await client.push(repository.path, "work-on-it")
    let other = repository.folder.appendingPathComponent("other").path
    try await repository.git(
      ["clone", "-q", "-b", "work-on-it", repository.remote, other], in: repository.folder.path)
    try await repository.identify(other)
    try repository.write(file, "theirs\n", in: other)
    try await repository.git(["commit", "-q", "-am", "Theirs"], in: other)
    try await repository.git(["push", "-q"], in: other)
  }

  @Test
  func aRebaseSomebodyElseStartedIsLeftAlone() async throws {
    let repository = try await SampleRepository()
    defer { repository.remove() }
    try await pushedByOthers(repository, "a.txt")
    try repository.write("a.txt", "mine\n")
    try await repository.git(["commit", "-q", "-am", "Mine"])
    try await repository.git(["fetch", "-q"])
    await #expect(throws: LocalGit.Refusal.self) {
      try await repository.git(["rebase", "origin/work-on-it"])
    }
    let folder = repository.path + "/.git/rebase-merge"
    let before = try FileManager.default.contentsOfDirectory(atPath: folder).sorted()
    let status = try await repository.git(["status", "--short"])
    do {
      try await client.getChanges(repository.path, "work-on-it")
      Issue.record("expected a refusal")
    } catch {
      #expect((error as? SideGitFailure)?.title == "A rebase is already under way here")
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder).sorted() == before)
    #expect(try await repository.git(["status", "--short"]) == status)
  }

  @Test
  func aPullThatNeverStartedAbortsNothing() async throws {
    let repository = try await SampleRepository()
    defer { repository.remove() }
    try repository.write("b.txt", "open\n")
    await #expect(throws: LocalGit.Refusal.self) {
      try await client.getChanges(repository.path, "no-such-branch")
    }
    #expect(try await repository.git(["status", "--short"]) == "M b.txt")
  }

  @Test
  func anotherWorktreesStashIsNotTakenForOurs() async throws {
    let repository = try await SampleRepository()
    defer { repository.remove() }
    try await pushedByOthers(repository, "a.txt")
    let second = repository.folder.appendingPathComponent("second").path
    try await repository.git(["worktree", "add", "-q", "-b", "elsewhere", second, "main"])
    // It runs in the middle of the pull, as another loop's stash would.
    let hooks = repository.folder.appendingPathComponent("hooks")
    try FileManager.default.createDirectory(at: hooks, withIntermediateDirectories: true)
    let hook = hooks.appendingPathComponent("post-rewrite")
    try Data(
      """
      #!/bin/sh
      unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
      echo changed > '\(second)/a.txt'
      /usr/bin/git -C '\(second)' stash push -q -m autostash

      """.utf8
    ).write(to: hook)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
    try await repository.git(["config", "core.hooksPath", hooks.path])
    try repository.write("b.txt", "mine\n")
    try await client.commit(repository.path, SideCommit(message: "Mine", paths: ["b.txt"]))
    try repository.write("b.txt", "mine, open\n")
    try await client.getChanges(repository.path, "work-on-it")
    #expect(try await repository.git(["stash", "list"]).contains("autostash"), "the hook ran")
    #expect(try await repository.git(["status", "--short"]) == "M b.txt")
  }

}

/// The Diff tab's cards, with a stand-in for git, and the panel's smaller parts.
@MainActor
@Suite
struct SideGitCardTests {
  @Test
  func repositoriesOnGitHubAreRecognised() {
    for address in [
      "git@github.com:scgopi/GraphCode.git", "https://github.com/scgopi/GraphCode",
      "ssh://git@github.com/scgopi/GraphCode.git",
    ] {
      #expect(SideGitClient.repository(in: address) == "scgopi/GraphCode", "\(address)")
    }
    #expect(SideGitClient.repository(in: "/tmp/remote.git") == nil)
  }

  @Test
  func firstVersionsSayWhatChanged() {
    let file = { SideDiffFile(path: $0, status: $1) }
    #expect(SideGitWords.message(for: [file("a/New.swift", .added)]) == "Add New.swift")
    #expect(
      SideGitWords.message(for: [file("A.swift", .modified), file("B.swift", .added)])
        == "Update A.swift and B.swift")
    let request = SideGitWords.pullRequest(
      subjects: ["One", "Two"], branch: SideBranch(name: "feat/nod-chat"), files: [])
    #expect(request.title == "Nod chat")
    #expect(request.body == "- One\n- Two")
  }

  private func diffStore(
    _ client: SideGitClient, files: [SideDiffFile] = [SideDiffFile(path: "A.swift")],
    atWork: String? = nil
  ) -> TestStoreOf<SideDiffFeature> {
    var state = SideDiffFeature.State(directory: "/tmp/x")
    state.atWork = atWork
    state.git.branch = SideBranch(
      name: "topic", repository: "a/b", hasRemote: true, unpushed: 1)
    let store = TestStore(initialState: state) {
      SideDiffFeature()
    } withDependencies: {
      $0.sideGitClient = client
      $0.sideDiffClient = SideDiffClient { _, _ in files }
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.continuousClock = ImmediateClock()
    }
    store.exhaustivity = .off
    return store
  }

  @Test
  func theirChangesWaitWhileAChatWorksHere() async {
    let pulled = LockIsolated(0)
    var client = SideGitClient.testValue
    client.branch = { _ in SideBranch(name: "topic") }
    client.getChanges = { _, _ in pulled.withValue { $0 += 1 } }
    let store = diffStore(client)
    await store.send(.git(.failed(.push("[rejected] (fetch first)"))))
    let busy = diffStore(client, atWork: "Nod")
    await busy.send(.git(.failed(.push("[rejected] (fetch first)"))))
    await busy.send(.git(.getChangesTapped))
    #expect(busy.state.git.work == nil)
    #expect(busy.state.git.failure != nil, "the card stays and says why")
    #expect(pulled.value == 0)
    await store.send(.git(.getChangesTapped))
    #expect(await eventually { pulled.value == 1 })
  }

  @Test
  func theMessageIsKeptWhenGitRefuses() async {
    var client = SideGitClient.testValue
    client.commit = { _, _ in throw LocalGit.Refusal(words: "index.lock exists") }
    let store = diffStore(client)
    await store.send(.git(.commitTapped))
    await store.receive(\.git)
    #expect(store.state.git.commit?.message == "Update A.swift")
    await store.send(.git(.messageChanged("Mine")))
    await store.send(.git(.commitConfirmed(pushes: false)))
    await store.receive(\.git)
    #expect(store.state.git.failure?.title == "Git is busy in this folder")
    await store.send(.git(.closed))
    #expect(store.state.git.failure == nil)
    #expect(store.state.git.commit?.message == "Mine")
  }

  @Test
  func aPullRequestCommitsAndPushesFirst() async {
    let steps = LockIsolated<[String]>([])
    var client = SideGitClient.testValue
    client.commit = { _, commit in steps.withValue { $0.append("commit \(commit.paths)") } }
    client.push = { _, branch in steps.withValue { $0.append("push \(branch)") } }
    client.subjects = { _, _ in ["Earlier"] }
    client.createPullRequest = { _, request, _ in
      steps.withValue { $0.append("create \(request.title) \(request.isDraft)") }
      return "https://github.com/a/b/pull/1"
    }
    let store = diffStore(client)
    await store.send(.git(.pullRequestTapped))
    await store.receive(\.git)
    #expect(store.state.git.pullRequest?.request.title == "Earlier")
    #expect(steps.value.isEmpty, "nothing happens before the button")
    await store.send(.git(.createConfirmed))
    await store.receive(\.delegate)
    #expect(steps.value == ["commit [\"A.swift\"]", "push topic", "create Earlier true"])
    #expect(store.state.git.note?.url == "https://github.com/a/b/pull/1")
    #expect(store.state.git.pullRequest == nil)
  }

  @Test
  func aPullRequestTriedAgainDoesNotCommitTwice() async {
    let steps = LockIsolated<[String]>([])
    let refuses = LockIsolated(true)
    var client = SideGitClient.testValue
    client.commit = { _, _ in steps.withValue { $0.append("commit") } }
    client.push = { _, _ in
      if refuses.value { throw LocalGit.Refusal(words: "Could not resolve host") }
      steps.withValue { $0.append("push") }
    }
    client.createPullRequest = { _, _, _ in "https://github.com/a/b/pull/1" }
    client.branch = { _ in SideBranch(name: "topic", repository: "a/b", hasRemote: true) }
    let store = diffStore(client)
    await store.send(.git(.pullRequestTapped))
    await store.receive(\.git)
    await store.send(.git(.createConfirmed))
    await store.skipReceivedActions()
    #expect(await eventually { store.state.git.failure != nil })
    #expect(store.state.git.failure?.title == "The push did not go through")
    await store.send(.git(.closed))
    #expect(store.state.git.pullRequest != nil, "the title and description are kept")
    refuses.setValue(false)
    await store.send(.git(.createConfirmed))
    await store.receive(\.delegate)
    #expect(steps.value == ["commit", "push"])
  }

  @Test
  func aViewedFileFoldsAndComesBackWhenItChanges() async {
    let store = diffStore(.testValue)
    let first = SideDiffFile(path: "A.swift")
    await store.send(.loaded([first]))
    await store.send(.viewedToggled("A.swift"))
    #expect(store.state.collapsed == ["A.swift"])
    await store.send(.loaded([first]))
    #expect(store.state.viewed["A.swift"] != nil)
    var changed = first
    changed.isBinary = true
    await store.send(.loaded([changed]))
    #expect(store.state.viewed.isEmpty)
    #expect(store.state.collapsed.isEmpty)
  }

  @Test
  func serversAreNamedWithWhoStartedThem() throws {
    let id = UUID()
    let servers = SideServers.servers(
      ports: "p10\nn127.0.0.1:3000\np20\nn*:8080\np30\nn*:7000\np10\nn[::1]:3000\n",
      programs: """
          1     0  2-03:00:00 /sbin/launchd
          5     1       10:00 /opt/zmx run graphcode-\(id.uuidString) -- claude
         10     5       00:12 node /x/node_modules/.bin/vite --port 3000
         20     1    02:00:05 python3 -m http.server 8080
         30     1    02:00:05 /System/Library/CoreServices/ControlCenter.app/Contents/MacOS/CC
        """)
    #expect(servers.map(\.port) == [3000, 8080])
    #expect(servers.first?.session == id)
    #expect(servers.first?.program == "Vite")
    #expect(servers.map(\.ageLabel) == ["Now", "2h"])
    #expect(SideServers.seconds("2-03:00:00") == 183_600)
  }

  @Test
  func theSelectedTabIsAlwaysAmongThoseThatFit() {
    let tabs = (0..<5).map { _ in SidePanelTab(kind: .browser) }
    let widths = [CGFloat](repeating: 100, count: 5)
    let fitted = SidePanelStrip.fit(tabs, selected: tabs[4].id, widths: widths, in: 250)
    #expect(fitted.shown.map(\.id) == [tabs[0].id, tabs[4].id])
    #expect(fitted.rest.count == 3)
  }

  @Test
  func terminalOutputIsFencedAndTrimmed() {
    #expect(
      SideTerminalFoot.message("\n% ls   \na ``` b\n\n")
        == "From the terminal:\n\n````text\n% ls\na ``` b\n````")
    #expect(SideTerminalFoot.message("  \n ") == nil)
  }

  @Test
  func aNarrowWindowShowsOneSideAtATime() {
    #expect(LoopWorkspaceView.sideCoversChat(available: 700))
    #expect(!LoopWorkspaceView.sideCoversChat(available: 760))
    #expect(!LoopWorkspaceView.sideCoversChat(available: 0))
  }

  @Test
  func thePanelKeepsItsNotesAndOldLayoutsStillOpen() throws {
    var side = SidePanel(tabs: [SidePanelTab(kind: .files)])
    side.gitNotes = [NodGitNote(kind: .commit, turn: 2, at: .distantPast, files: 2, branch: "x")]
    let data = try JSONEncoder().encode(side)
    #expect(try JSONDecoder().decode(SidePanel.self, from: data) == side)
    let old = try JSONDecoder().decode(SidePanel.self, from: Data(#"{"tabs":[]}"#.utf8))
    #expect(old.gitNotes.isEmpty)
  }

  @Test
  func evidenceShowsItsCode() {
    let text = NodGoalClauses.marked("`make test` passed 14")
    #expect(String(text.characters) == "make test passed 14")
    #expect(text.runs.count == 2)
    #expect(String(NodGoalClauses.marked("a ` b").characters) == "a ` b")
  }

}

/// Pictures for review, written as in `NodChatRenderTests`.
@MainActor
@Suite
struct SideGitRenderTests {
  @Test
  func theCards() async throws {
    let files = [
      SideDiffFile(
        path: "GraphcodeCommands.swift",
        hunks: [
          .init(
            header: "@@", lines: (0..<3).map { .init(id: $0, kind: .added, new: $0, text: "x") })
        ]),
      SideDiffFile(
        path: "Nod/NodStyle.swift",
        hunks: [
          .init(
            header: "@@",
            lines: [
              .init(id: 0, kind: .removed, old: 1, text: "x"),
              .init(id: 1, kind: .added, new: 1, text: "y"),
              .init(id: 2, kind: .added, new: 2, text: "z"),
            ])
        ]),
    ]
    func card(_ configure: (inout SideGitForms) -> Void) -> some View {
      var state = SideDiffFeature.State(directory: "/tmp/x")
      state.git.branch = SideBranch(
        name: "nod-chat-workspace", repository: "scgopi/GraphCode", hasRemote: true, unpushed: 1)
      configure(&state.git)
      return SideGitCard(store: Store(initialState: state) { SideDiffFeature() })
        .fixedSize(horizontal: false, vertical: true)
    }
    let at = Date(timeIntervalSince1970: 1_780_000_000)
    let view = VStack(alignment: .leading, spacing: 24) {
      card { $0.commit = .init(message: "Widen the reading column", files: files) }
      card {
        $0.pullRequest = .init(
          request: SidePullRequest(
            title: "Nod chat: readable answers and a right panel",
            body: "Draws Markdown as tables, headings and code. Widens the column."),
          files: [], hasCommits: true)
      }
      NodGitNoteLine(
        note: NodGitNote(kind: .commit, at: at, files: 2, branch: "nod-chat-workspace")
      ) { _ in }
      NodGitNoteLine(
        note: NodGitNote(
          kind: .pullRequest, at: at, title: "Nod chat: readable answers",
          url: "https://github.com/a/b/pull/1", isDraft: true)
      ) { _ in }
      card { $0.failure = .push("! [rejected] main -> main (fetch first)") }
    }
    .padding(30)
    .frame(width: 660, height: 1000, alignment: .topLeading)
    .background(NodStyle.paneBackground)
    .environment(\.colorScheme, .dark)
    try await picture("side-git-cards", CGSize(width: 660, height: 1000), view)
  }

  private func picture(_ name: String, _ size: CGSize, _ view: some View) async throws {
    let host = NSHostingView(
      rootView: view.frame(width: size.width, height: size.height, alignment: .topLeading)
        .background(NodStyle.paneBackground).environment(\.colorScheme, .dark))
    host.appearance = NSAppearance(named: .darkAqua)
    host.frame = CGRect(origin: .zero, size: size)
    host.layoutSubtreeIfNeeded()
    try await Task.sleep(for: .milliseconds(200))
    host.layoutSubtreeIfNeeded()
    let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    #expect(
      await eventually {
        host.cacheDisplay(in: host.bounds, to: rep)
        return NodSetupRenderTests.distinctColours(rep) > 3
      })
    let folder = URL(fileURLWithPath: "/tmp/nod-chat-renders")
    guard FileManager.default.fileExists(atPath: folder.path) else { return }
    try #require(rep.representation(using: .png, properties: [:]))
      .write(to: folder.appendingPathComponent("\(name).png"))
  }

  @Test
  func thePanelsSmallParts() async throws {
    let id = UUID()
    let tabs = [
      SidePanelTab(kind: .browser), SidePanelTab(kind: .terminal), SidePanelTab(kind: .diff),
    ]
    let strip = { (tabs: [SidePanelTab], covers: Bool) in
      SidePanelStrip(
        side: SidePanel(tabs: tabs, selectedTabID: tabs.last?.id), title: { $0.kind.name },
        isBusy: { _ in false }, coversChat: covers, onOpen: { _ in }, onReopen: { _ in },
        send: { _ in })
    }
    let browser = withDependencies {
      $0.sideServersClient = SideServersClient {
        [
          SideServer(port: 3000, program: "Vite", session: id, age: 5),
          SideServer(port: 8080, program: "python3", session: nil, age: 7_300),
        ]
      }
    } operation: {
      SideBrowserView(
        page: SideBrowserPage(
          dataStore: .nonPersistent(), pictures: FileManager.default.temporaryDirectory),
        suggestions: [],
        sessionName: { $0 == id ? "this loop" : nil }, onFocused: {})
    }
    let pick = SideBrowserPick(
      url: "http://localhost:3000/settings", selector: "div.row", text: "Edits", html: "<div>",
      area: CGRect(x: 0, y: 0, width: 432, height: 24))
    try await picture(
      "side-parts", CGSize(width: 560, height: 980),
      VStack(alignment: .leading, spacing: 24) {
        strip(tabs, false)
        strip([tabs[2]], true).frame(width: 380)
        browser.frame(height: 300)
        SidePickCard(pick: pick, onAdd: { _ in }, onCancel: {})
        SidePanelMenu(closedChats: [], listensForKeys: true, onOpen: { _ in }, onReopen: { _ in })
          .frame(width: 220).padding(6).background(NodTokens.Palette.surfaceMenu)
        SideTerminalFoot(folder: "graphcode") {}
      }
      .padding(20))
  }
}
