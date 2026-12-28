import Dependencies
import Foundation
import GraphcodeKit

/// The branch a loop works on, and what stands between it and a pull request.
struct SideBranch: Equatable, Sendable {
  var name: String?
  /// `scgopi/GraphCode`, when the remote is on GitHub.
  var repository: String?
  var hasRemote = false
  /// The branch a pull request goes into.
  var base = "main"
  /// Commits the remote does not have.
  var unpushed = 0

  var isBase: Bool { name == base }
}

/// Why something did not work, in plain words, with what git said underneath.
struct SideGitFailure: Error, Equatable, Sendable {
  enum Way: Equatable, Sendable { case getChanges }

  var title: String
  var message: String
  var words: String
  var way: Way?

  static func commit(_ words: String) -> SideGitFailure {
    if words.contains("user.email") || words.contains("tell me who you are") {
      return SideGitFailure(
        title: "Git does not know who you are",
        message: "Set your name and email for Git in the terminal, then commit again.",
        words: words)
    }
    if words.contains("index.lock") {
      return SideGitFailure(
        title: "Git is busy in this folder",
        message: "Something else, perhaps Nod, is using it. Try again in a moment.", words: words)
    }
    if words.contains("nothing to commit") || words.contains("no changes added") {
      return SideGitFailure(
        title: "Nothing to commit", message: "These files are the same as the last commit.",
        words: words)
    }
    return SideGitFailure(
      title: "The commit did not go through",
      message: "Nothing was committed, and your message is still here.", words: words)
  }

  static func push(_ words: String) -> SideGitFailure {
    let rejected = ["fetch first", "non-fast-forward", "[rejected]"]
    if rejected.contains(where: words.contains) {
      return SideGitFailure(
        title: "The push was refused",
        message: "Someone else pushed to this branch first. Your commit is safe on this Mac.",
        words: words, way: .getChanges)
    }
    let signIn = [
      "could not read Username", "Permission denied", "Authentication failed", "terminal prompts",
    ]
    if signIn.contains(where: words.contains) {
      return SideGitFailure(
        title: "The push needs you to sign in",
        message: "Git could not sign in by itself. Push once from the terminal, then try again.",
        words: words)
    }
    return SideGitFailure(
      title: "The push did not go through", message: "Your commit is safe on this Mac.",
      words: words)
  }

  static func pullRequest(_ words: String) -> SideGitFailure {
    if words.contains("not installed") {
      return SideGitFailure(
        title: "Pull requests need GitHub's tool",
        message: "Install gh from cli.github.com and sign in with gh auth login.", words: words)
    }
    if words.contains("gh auth login") {
      return SideGitFailure(
        title: "Not signed in to GitHub", message: "Run gh auth login in the terminal once.",
        words: words)
    }
    if words.contains("already exists") {
      return SideGitFailure(
        title: "This branch already has a pull request",
        message: "Your commits are on it already.", words: words)
    }
    return SideGitFailure(
      title: "The pull request was not created",
      message: "Your commits are safe, and the title and description are still here.",
      words: words)
  }
}

struct SideCommit: Equatable, Sendable {
  var message: String
  /// From the top of the repository.
  var paths: [String]
}

struct SidePullRequest: Equatable, Sendable {
  var title: String
  var body: String
  var isDraft = true
}

struct SideGitClient: Sendable {
  var branch: @Sendable (_ directory: String) async -> SideBranch
  var commit: @Sendable (_ directory: String, SideCommit) async throws -> Void
  var push: @Sendable (_ directory: String, _ branch: String) async throws -> Void
  /// Puts this branch's commits on top of what others pushed.
  var getChanges: @Sendable (_ directory: String, _ branch: String) async throws -> Void
  /// Returns the address of the new pull request.
  var createPullRequest:
    @Sendable (_ directory: String, SidePullRequest, SideBranch) async throws -> String
  /// The subjects of the commits a pull request would hold, oldest first.
  var subjects: @Sendable (_ directory: String, SideBranch) async -> [String]
}

extension SideGitClient: DependencyKey {
  static let liveValue = SideGitClient(
    branch: { await readBranch(in: $0) },
    commit: { try await commit($1, in: $0) },
    push: { directory, branch in
      _ = try await LocalGit.change(
        ["push", "--set-upstream", "origin", "HEAD:refs/heads/\(branch)"], in: directory)
    },
    getChanges: { try await getChanges(in: $0, branch: $1) },
    createPullRequest: { directory, request, branch in
      let printed = try await LocalGit.gitHub(
        [
          "pr", "create", "--title", request.title, "--body-file", "-", "--base", branch.base,
          "--head", branch.name ?? "",
        ] + (request.isDraft ? ["--draft"] : []), in: directory, input: request.body)
      guard
        let address = printed.split(whereSeparator: \.isWhitespace)
          .last(where: { $0.hasPrefix("https://") })
      else { throw LocalGit.Refusal(words: printed) }
      return String(address)
    },
    subjects: { directory, branch in
      let base = "origin/\(branch.base)"
      let printed = try? await LocalGit.run(
        ["log", "--reverse", "--format=%s", "-n", "50", "\(base)..HEAD"], in: directory)
      return (printed ?? "").split(separator: "\n").map(String.init)
    })

  static let testValue = SideGitClient(
    branch: { _ in SideBranch() }, commit: { _, _ in }, push: { _, _ in },
    getChanges: { _, _ in }, createPullRequest: { _, _, _ in "" }, subjects: { _, _ in [] })

  /// Only the ticked files, whatever else is staged. New files have to be known to git first.
  static func commit(_ commit: SideCommit, in directory: String) async throws {
    let root = try await LocalGit.run(["rev-parse", "--show-toplevel"], in: directory)
      .trimmingCharacters(in: .newlines)
    let literal = commit.paths.map { ":(literal)" + $0 }
    let new = try await LocalGit.run(
      ["ls-files", "--others", "--exclude-standard", "-z", "--"] + literal, in: root
    ).split(separator: "\0").map { ":(literal)" + String($0) }
    if !new.isEmpty {
      _ = try await LocalGit.change(["add", "--intent-to-add", "--"] + new, in: root)
    }
    do {
      _ = try await LocalGit.change(
        ["commit", "--file=-", "--only", "--"] + literal, in: root, input: commit.message)
    } catch {
      if !new.isEmpty {
        _ = try? await LocalGit.change(["reset", "--quiet", "--"] + new, in: root)
      }
      throw error
    }
  }

  static func getChanges(in directory: String, branch: String) async throws {
    guard try await openRebase(in: directory) == nil else {
      throw SideGitFailure(
        title: "A rebase is already under way here",
        message: "Finish or abort it first. Nothing was changed.", words: "")
    }
    let head = try await answer(["rev-parse", "HEAD"], in: directory)
    var autostash: String?
    do {
      let printed = try await LocalGit.change(
        ["pull", "--rebase", "--autostash", "origin", branch], in: directory, inEnglish: true)
      autostash = printed.firstMatch(of: /Created autostash: ([0-9a-f]+)/)
        .map { String($0.output.1) }
    } catch {
      let fetched = try? await answer(["rev-parse", "FETCH_HEAD"], in: directory)
      guard let mine = try await openRebase(in: directory), mine.head == head,
        mine.onto == fetched
      else { throw error }
      _ = try? await LocalGit.change(["rebase", "--abort"], in: directory)
      if let autostash = mine.autostash, try await isStashed(autostash, in: directory) {
        throw editsAside(
          "Their changes do not fit yours either, so your branch is as it was.", autostash)
      }
      throw error
    }
    // Git calls this a success, and the edits are gone from the folder.
    if let autostash, try await isStashed(autostash, in: directory) {
      throw editsAside("Their changes are in and your commit is safe.", autostash)
    }
  }

  private static func editsAside(_ words: String, _ autostash: String) -> SideGitFailure {
    SideGitFailure(
      title: "Your open edits did not fit on top",
      message: "\(words) The edits you had not committed are kept in Git's stash. "
        + "Nothing was pushed.",
      words: "git stash apply \(autostash)")
  }

  private struct Rebase {
    var head: String?
    var onto: String?
    var autostash: String?
  }

  private static func openRebase(in directory: String) async throws -> Rebase? {
    for name in ["rebase-merge", "rebase-apply"] {
      let path = try await answer(
        ["rev-parse", "--path-format=absolute", "--git-path", name], in: directory)
      guard FileManager.default.fileExists(atPath: path) else { continue }
      func read(_ file: String) -> String? {
        (try? String(contentsOfFile: path + "/" + file, encoding: .utf8))?
          .trimmingCharacters(in: .whitespacesAndNewlines)
      }
      return Rebase(head: read("orig-head"), onto: read("onto"), autostash: read("autostash"))
    }
    return nil
  }

  /// The stash is shared by every worktree of a repository, so only the entry that git named
  /// for this pull counts.
  private static func isStashed(_ entry: String, in directory: String) async throws -> Bool {
    try await answer(["stash", "list", "--format=%H"], in: directory)
      .split(separator: "\n").contains { $0.hasPrefix(entry) }
  }

  private static func answer(_ arguments: [String], in directory: String) async throws -> String {
    try await LocalGit.run(arguments, in: directory)
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  static func readBranch(in directory: String) async -> SideBranch {
    func ask(_ arguments: [String]) async -> String? {
      (try? await LocalGit.run(arguments, in: directory))?
        .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var branch = SideBranch()
    branch.name = await ask(["symbolic-ref", "--quiet", "--short", "HEAD"])
    if let address = await ask(["remote", "get-url", "origin"]) {
      branch.hasRemote = true
      branch.repository = repository(in: address)
    }
    if let head = await ask(["symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"]) {
      branch.base = String(head.dropFirst("origin/".count))
    } else {
      for name in ["main", "master"]
      where await ask(["rev-parse", "--verify", "--quiet", "origin/\(name)"]) != nil {
        branch.base = name
        break
      }
    }
    if let name = branch.name {
      let known = await ask(["rev-parse", "--verify", "--quiet", "refs/remotes/origin/\(name)"])
      let start = known == nil ? "origin/\(branch.base)" : "origin/\(name)"
      branch.unpushed =
        await ask(["rev-list", "--count", "\(start)..HEAD"]).flatMap { Int($0) } ?? 0
    }
    return branch
  }

  static func repository(in address: String) -> String? {
    guard let match = address.firstMatch(of: /github\.com[:\/]([^\/\s]+\/[^\/\s]+?)(?:\.git)?\/?$/)
    else { return nil }
    return String(match.output.1)
  }
}

extension DependencyValues {
  var sideGitClient: SideGitClient {
    get { self[SideGitClient.self] }
    set { self[SideGitClient.self] = newValue }
  }
}
