import Foundation
import Testing

@testable import GraphcodeKit
@testable import graphcode

/// GraphCode's own looks at a project, against repositories that would start a program.
@Suite
final class GitLookTests {
  private let folder: URL
  private var ran: URL { folder.appendingPathComponent("ran") }
  private var program: URL { folder.appendingPathComponent("program") }
  private let home: String

  init() throws {
    folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("git-look-\(Foundation.UUID().uuidString)")
    home = folder.path
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try "#!/bin/sh\necho \"$1\" >> '\(folder.path)/ran'\nexit 1\n"
      .write(to: folder.appendingPathComponent("program"), atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o755], ofItemAtPath: folder.appendingPathComponent("program").path)
  }

  deinit { try? FileManager.default.removeItem(at: folder) }

  @discardableResult
  private func start(_ program: String, _ arguments: [String]) throws -> (
    status: Int32, text: String
  ) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: program)
    process.arguments = arguments
    process.environment = [
      "PATH": "\(folder.path)/bin:/usr/bin:/bin", "HOME": home, "GIT_CONFIG_NOSYSTEM": "1",
      "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com",
      "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.com",
    ]
    let output = Pipe()
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self))
  }

  private func git(_ repository: URL, _ arguments: String...) throws {
    let ended = try start(
      "/usr/bin/git", ["-C", repository.path, "-c", "protocol.file.allow=always"] + arguments)
    #expect(ended.status == 0, "git \(arguments)")
  }

  private func repository(_ name: String, attributes: String? = nil) throws -> URL {
    let url = folder.appendingPathComponent(name)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    try write("one\n", url, "a.txt")
    try write("one\n", url, "b.txt")
    if let attributes { try write(attributes, url, ".gitattributes") }
    try git(url, "init", "-q", "-b", "main")
    try git(url, "add", ".")
    try git(url, "commit", "-qm", "one")
    return url
  }

  private func write(_ text: String, _ repository: URL, _ name: String) throws {
    try text.write(
      to: repository.appendingPathComponent(name), atomically: true, encoding: .utf8)
  }

  /// What the program was started for since the last time.
  private func started() -> [String] {
    defer { try? FileManager.default.removeItem(at: ran) }
    let lines = (try? String(contentsOf: ran, encoding: .utf8)) ?? ""
    return Set(lines.split(separator: "\n").map(String.init)).sorted()
  }

  /// A repository whose settings, hooks and inner repository all name the program.
  private func hostile() throws -> URL {
    let inner = try repository("inner", attributes: "* filter=within\n")
    let outer = try repository("outer", attributes: "b.txt filter=project\n")
    try git(outer, "submodule", "add", "-q", inner.path, "sub")
    try git(outer, "commit", "-qm", "two")
    for (place, word) in [(outer, "outer"), (outer.appendingPathComponent("sub"), "inner")] {
      try git(place, "config", "core.fsmonitor", "'\(program.path)' \(word)-monitor")
    }
    try git(outer, "config", "filter.project.clean", "'\(program.path)' outer-filter")
    try git(outer, "config", "filter.project.required", "true")
    try git(
      outer.appendingPathComponent("sub"), "config", "filter.within.process",
      "'\(program.path)' inner-filter")
    let hook = outer.appendingPathComponent(".git/hooks/post-index-change")
    try "#!/bin/sh\n'\(program.path)' hook\n".write(to: hook, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
    try write("two\n", outer, "a.txt")
    try write("two\n", outer, "b.txt")
    try write("two\n", outer.appendingPathComponent("sub"), "a.txt")
    _ = started()
    return outer
  }

  @Test
  func aLookStartsNothingThatTheProjectNames() throws {
    let outer = try hostile()
    try start("/usr/bin/git", ["-C", outer.path, "status", "--porcelain"])
    #expect(started().contains("outer-monitor"), "git alone starts it")

    let below = outer.appendingPathComponent("below")
    try FileManager.default.createDirectory(at: below, withIntermediateDirectories: true)
    for place in [outer, below] {
      let look = try start(
        "/bin/sh", GitLook.arguments(["status", "--porcelain"], in: place.path))
      #expect(look.status == 0)
      #expect(
        look.text.split(separator: "\n").map { $0.suffix(5) } == ["a.txt", "b.txt", "M sub"])
      #expect(started().isEmpty)
    }
    for arguments in [
      ["diff", "--no-ext-diff", "--no-textconv", "HEAD"], ["submodule", "status"],
    ] {
      #expect(
        try start("/bin/sh", GitLook.arguments(arguments, in: outer.path)).status == 0)
      #expect(started().isEmpty, "\(arguments)")
    }
  }

  @Test(arguments: ["/bin/sh", "/bin/bash", "/bin/zsh", "/bin/dash"])
  func aHostsShellReadsTheCommand(_ shell: String) throws {
    let outer = try hostile()
    let look = try start(
      shell, ["-c", GitLook.command(["status", "--porcelain"], in: outer.path)])
    #expect(look.text.contains(" M sub"))
    let bare = try start(
      shell, ["-c", GitLook.functions + "\ngitlook '\(outer.path)' status --porcelain"])
    #expect(bare.text == look.text)
    #expect(started().isEmpty)
  }

  @Test
  func theFingerprintFollowsTheFilesAndStartsNothing() throws {
    let outer = try hostile()
    let command = "cd '\(outer.path)' && " + GraphStore.workspaceFingerprintCommand
    let first = try start("/bin/zsh", ["-c", command])
    #expect(first.status == 0)
    #expect(try start("/bin/zsh", ["-c", command]).text == first.text)
    try write("new\n", outer, "c.txt")
    #expect(try start("/bin/zsh", ["-c", command]).text != first.text)
    #expect(started().isEmpty)
    // Without an answer the check has to run, so it must not look unchanged.
    try git(outer, "config", "filter.a=b.clean", "'\(program.path)' x")
    #expect(try start("/bin/zsh", ["-c", command]).status != 0)
  }

  @Test
  func whatCannotBeReadIsNotLookedAt() throws {
    let plain = try repository("plain")
    let look = { try self.start("/bin/sh", GitLook.arguments(["status"], in: $0)).status }
    #expect(try look(plain.path) == 0)
    #expect(try look(folder.appendingPathComponent("nowhere").path) != 0)
    try git(plain, "config", "filter.a=b.clean", "'\(program.path)' x")
    #expect(try look(plain.path) != 0)
    #expect(started().isEmpty)
  }

  @Test
  func gitLFSAndThePersonsOwnFiltersStay() throws {
    let plain = try repository("plain", attributes: "a.txt filter=own\n")
    try git(plain, "config", "filter.lfs.clean", "git-lfs clean -- %f")
    try git(plain, "config", "filter.lfs.process", "git-lfs filter-process")
    try git(plain, "config", "--global", "filter.own.clean", "tr a-z A-Z")
    let programs = {
      try self.start("/bin/sh", GitLook.arguments(["--programs"], in: plain.path)).text
        .split(separator: "\n").map(String.init)
    }
    #expect(try programs().isEmpty)
    try write("ONE\n", plain, "a.txt")
    try git(plain, "add", "a.txt")
    try git(plain, "commit", "-qm", "two")
    try write("one\n", plain, "a.txt")
    let look = try start("/bin/sh", GitLook.arguments(["status", "--porcelain"], in: plain.path))
    #expect(look.text.isEmpty, "the person's filter says that nothing changed")
    try git(plain, "config", "filter.own.clean", "'\(program.path)' own")
    try git(plain, "config", "filter.lfs.clean", "./git-lfs clean -- %f")
    #expect(Set(try programs()) == ["lfs", "own"])
  }

  /// A `git-lfs` that only says it was started, and a file that has to go through it.
  private func largeFiles(_ name: String) throws -> URL {
    let tools = folder.appendingPathComponent("bin")
    try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
    let tool = tools.appendingPathComponent("git-lfs")
    try "#!/bin/sh\necho lfs >> '\(ran.path)'\ncat\n"
      .write(to: tool, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
    let url = try repository(name, attributes: "a.txt filter=lfs\nb.txt filter=own\n")
    try git(url, "config", "--global", "filter.lfs.clean", "git-lfs clean -- %f")
    try git(url, "config", "--global", "filter.own.clean", "git-lfs clean")
    try write("two\n", url, "a.txt")
    try write("two\n", url, "b.txt")
    return url
  }

  @Test
  func gitLFSIsLeftOutWithAnExtensionOfTheProject() async throws {
    let plain = try largeFiles("plain")
    let looks = [["status", "--porcelain"], ["diff", "HEAD"]]
    let look = { try self.start("/bin/sh", GitLook.arguments($0, in: plain.path)) }
    for arguments in looks {
      #expect(try look(arguments).text.contains("b.txt"))
      #expect(started() == ["lfs"])
    }
    // The app does not have this test's home folder, so the project names the filter as well.
    try git(plain, "config", "filter.lfs.clean", "git-lfs clean -- %f")
    try git(plain, "config", "--global", "lfs.extension.x.clean", "mine %f")
    #expect(try look(["--programs"]).text.split(separator: "\n").isEmpty)

    let changes = [
      ["lfs.extension.x.clean", "'\(program.path)' x"], ["lfs.extension.x.priority", "0"],
      ["lfs.extension.y.clean", "'\(program.path)' y"],
    ]
    for change in changes {
      try git(plain, "config", change[0], change[1])
      #expect(Set(try look(["--programs"]).text.split(separator: "\n")) == ["lfs", "own"])
      for arguments in looks {
        #expect(try look(arguments).text.contains("a.txt"))
        #expect(started().isEmpty, "\(change) \(arguments)")
      }
      let command = "cd '\(plain.path)' && " + GraphStore.workspaceFingerprintCommand
      #expect(try start("/bin/zsh", ["-c", command]).status == 0)
      #expect(started().isEmpty)
      let files = try await SideDiffClient.liveValue.load(plain.path, .uncommitted)
      #expect(files.first { $0.path == "a.txt" }?.needsProgram == true)
      try git(plain, "config", "--unset", change[0])
    }
  }

  @Test
  func anExtensionOfAnInnerRepositoryCountsToo() throws {
    let outer = try repository("outer")
    let inner = try largeFiles("inner")
    try git(inner, "commit", "-qam", "two")
    try git(outer, "submodule", "add", "-q", inner.path, "sub")
    try git(outer, "commit", "-qm", "two")
    let sub = outer.appendingPathComponent("sub")
    try write("three\n", sub, "a.txt")
    _ = started()
    let look = {
      try self.start("/bin/sh", GitLook.arguments(["status", "--porcelain"], in: outer.path))
    }
    #expect(try look().text == " M sub\n")
    #expect(started() == ["lfs"])
    try git(sub, "config", "lfs.extension.x.clean", "'\(program.path)' x")
    #expect(try look().text == " M sub\n")
    #expect(started().isEmpty)
  }

  @Test
  func theSidePanelHidesWhatOnlyTheProgramCouldRead() async throws {
    let outer = try hostile()
    let files = try await SideDiffClient.liveValue.load(outer.path, .uncommitted)
    #expect(started().isEmpty)
    #expect(files.map(\.path) == ["a.txt", "b.txt", "sub"])
    #expect(files.map(\.needsProgram) == [false, true, false])
    #expect(files[0].added == 1)
    #expect(files[1].hunks.isEmpty && files[1].isBinary)
  }

  @Test(arguments: ["/bin/sh", "/bin/zsh"])
  func aPlainLookStartsNothingEither(_ shell: String) throws {
    let outer = try hostile()
    let looks = [
      ["cherry", "main", "main~1"], ["ls-files", "--others"], ["check-attr", "filter", "a.txt"],
      ["rev-parse", "main"], ["worktree", "list", "--porcelain"],
    ]
    try start("/usr/bin/git", ["-C", outer.path] + looks[0])
    #expect(started().contains("outer-monitor"), "git alone starts it")
    for arguments in looks {
      let look = try start(shell, ["-c", GitLook.plainCommand(arguments, in: outer.path)])
      #expect(look.status == 0)
      #expect(started().isEmpty, "\(arguments)")
    }
  }

  @Test
  func aLookChecksNoSignature() throws {
    let plain = try repository("plain")
    try write("two\n", plain, "a.txt")
    try git(plain, "stash")
    let commit = folder.appendingPathComponent("commit")
    for ref in ["refs/heads/main", "refs/stash"] {
      let words = try start("/usr/bin/git", ["-C", plain.path, "cat-file", "commit", ref]).text
      let body = try #require(words.range(of: "\n\n"))
      let signature = """

        gpgsig -----BEGIN PGP SIGNATURE-----
         x
         -----END PGP SIGNATURE-----
        """
      try words.replacingCharacters(in: body, with: signature + "\n\n")
        .write(to: commit, atomically: true, encoding: .utf8)
      let signed = try start(
        "/usr/bin/git", ["-C", plain.path, "hash-object", "-t", "commit", "-w", commit.path]
      ).text.trimmingCharacters(in: .newlines)
      try git(plain, "update-ref", "--create-reflog", ref, signed)
    }
    try git(plain, "config", "log.showSignature", "true")
    try git(plain, "config", "gpg.program", program.path)
    for arguments in [["log", "--format=%s", "-n", "50"], ["stash", "list", "--format=%H"]] {
      try start("/usr/bin/git", ["-C", plain.path] + arguments)
      #expect(!started().isEmpty, "git alone starts it")
      let look = try start("/bin/sh", ["-c", GitLook.plainCommand(arguments, in: plain.path)])
      #expect(!look.text.isEmpty)
      #expect(started().isEmpty, "\(arguments)")
      let full = try start("/bin/sh", GitLook.arguments(arguments, in: plain.path))
      #expect(full.text == look.text)
      #expect(started().isEmpty, "\(arguments)")
    }
  }

  /// A clone may leave files out, and git then fetches them when a look needs them.
  @Test
  func aLookFetchesNothing() throws {
    let plain = try repository("plain")
    try git(plain, "branch", "side")
    for (branch, text) in [("main", "two\n"), ("side", "three\n")] {
      try git(plain, "checkout", "-q", branch)
      try write(text, plain, "a.txt")
      try git(plain, "commit", "-qam", text)
    }
    let file = try start("/usr/bin/git", ["-C", plain.path, "rev-parse", "main:a.txt"]).text
      .trimmingCharacters(in: .newlines)
    try FileManager.default.removeItem(
      at: plain.appendingPathComponent(".git/objects/\(file.prefix(2))/\(file.dropFirst(2))"))
    for (name, value) in [
      ("core.sshCommand", "'\(program.path)' ssh"), ("remote.origin.url", "ssh://localhost/x"),
      ("remote.origin.promisor", "true"), ("extensions.partialClone", "origin"),
      ("core.repositoryformatversion", "1"),
    ] { try git(plain, "config", name, value) }
    let cherry = ["cherry", "main", "side"]
    try start("/usr/bin/git", ["-C", plain.path] + cherry)
    #expect(started() == ["ssh"], "git alone starts it")
    try start("/bin/sh", ["-c", GitLook.plainCommand(cherry, in: plain.path)])
    try start("/bin/sh", GitLook.arguments(["diff", "main"], in: plain.path))
    #expect(started().isEmpty)
  }

  @Test
  func theWorktreeCheckStartsNothingAndStillCounts() async throws {
    let outer = try hostile()
    let second = folder.appendingPathComponent("second")
    try git(
      outer, "-c", "filter.project.required=false", "worktree", "add", "-q", "-b", "side",
      second.path, "HEAD~1")
    try write("two\n", second, "a.txt")
    _ = started()
    let found = try await GitClient.liveValue.inspectWorktrees(outer.path)
    #expect(started().isEmpty)
    let side = try #require(found.first { $0.ref.branch == "side" })
    #expect(side.facts.dirtyFileCount == 1)
  }
}
