import ComposableArchitecture
import Foundation
import GraphcodeKit

/// The commit and pull request cards over the foot of the Diff tab.
struct SideGitForms: Equatable {
  struct Commit: Equatable {
    var message: String
    var files: [SideDiffFile]
    var left: Set<String> = []

    var chosen: [SideDiffFile] { files.filter { !left.contains($0.path) } }
    var canCommit: Bool { !chosen.isEmpty && !message.allSatisfy(\.isWhitespace) }
  }

  struct PullRequest: Equatable {
    var request: SidePullRequest
    /// Changed and not committed. They go in first, under the title, unless unticked.
    var files: [SideDiffFile]
    var takesFiles = true
    var hasCommits: Bool
    var subjects: [String] = []

    var canCreate: Bool {
      !request.title.allSatisfy(\.isWhitespace) && (hasCommits || (takesFiles && !files.isEmpty))
    }
  }

  var branch: SideBranch?
  var commit: Commit?
  var pullRequest: PullRequest?
  var failure: SideGitFailure?
  /// What is being done, while it is.
  var work: String?
  /// Nod is writing a first version.
  var isWriting = false
  /// The newest line, for the foot of the tab.
  var note: NodGitNote?

  var isOpen: Bool { commit != nil || pullRequest != nil || failure != nil }

  /// What only changes the cards.
  /// Nod's version comes later. What the person typed meanwhile stays.
  mutating func write(_ message: String, over plain: String) {
    isWriting = false
    if commit?.message == plain { commit?.message = message }
  }

  mutating func write(_ request: SidePullRequest, over plain: SidePullRequest) {
    isWriting = false
    guard pullRequest?.request.title == plain.title, pullRequest?.request.body == plain.body
    else { return }
    pullRequest?.request.title = request.title
    pullRequest?.request.body = request.body
  }

  // swiftlint:disable:next cyclomatic_complexity
  mutating func edit(_ action: SideGitAction) {
    switch action {
    case .commitReady(let form):
      failure = nil
      pullRequest = nil
      if form.files.isEmpty {
        failure = SideGitFailure.commit("nothing to commit")
      } else {
        // A message somebody already wrote is worth more than a new first version.
        let written = commit?.message
        commit = form
        if let written { commit?.message = written }
      }

    case .messageChanged(let message):
      commit?.message = message

    case .fileTicked(let path):
      commit?.left.formSymmetricDifference([path])

    case .pullRequestReady(let form):
      failure = nil
      commit = nil
      pullRequest = form

    case .titleChanged(let title):
      pullRequest?.request.title = title

    case .bodyChanged(let body):
      pullRequest?.request.body = body

    case .draftToggled:
      pullRequest?.request.isDraft.toggle()

    case .filesToggled:
      pullRequest?.takesFiles.toggle()

    case .messageWritten(let message, let plain):
      write(message, over: plain)

    case .pullRequestWritten(let request, let plain):
      write(request, over: plain)

    case .wordsFailed:
      isWriting = false

    case .working(let work):
      self.work = work

    case .closed:
      if failure != nil {
        failure = nil
      } else if work == nil {
        commit = nil
        pullRequest = nil
        isWriting = false
      }

    case .branchRead(let branch):
      self.branch = branch

    case .committedFirst:
      pullRequest?.files = []
      pullRequest?.hasCommits = true

    default: break
    }
  }
}

enum SideGitAction: Equatable {
  case branchRead(SideBranch)
  case commitTapped
  case commitReady(SideGitForms.Commit)
  case messageWritten(String, over: String)
  case messageChanged(String)
  case fileTicked(String)
  case commitConfirmed(pushes: Bool)
  case pullRequestTapped
  case pullRequestReady(SideGitForms.PullRequest)
  case pullRequestWritten(SidePullRequest, over: SidePullRequest)
  case wordsFailed
  case titleChanged(String)
  case bodyChanged(String)
  case draftToggled
  case filesToggled
  case createConfirmed
  /// The open files are in. Trying again after a refused push does not commit them again.
  case committedFirst
  case working(String)
  case done(NodGitNote)
  case failed(SideGitFailure)
  case closed
  case getChangesTapped
  case helpTapped
}

extension SideDiffFeature {
  // swiftlint:disable:next cyclomatic_complexity
  func git(_ state: inout State, _ action: SideGitAction) -> Effect<Action> {
    switch action {
    case .commitTapped:
      let directory = state.directory
      return .run { send in
        let files = try await client.load(directory, .uncommitted)
        await send(
          .git(.commitReady(.init(message: SideGitWords.message(for: files), files: files))))
      } catch: { error, send in
        await send(.git(.failed(.commit(error.localizedDescription))))
      }

    case .commitReady(let form):
      state.git.edit(action)
      guard state.git.commit?.message == form.message, !form.files.isEmpty else { return .none }
      state.git.isWriting = true
      return .run { send in
        guard let message = await words.commitMessage(form.files) else {
          await send(.git(.wordsFailed))
          return
        }
        await send(.git(.messageWritten(message, over: form.message)))
      }
      .cancellable(id: CancelID.words, cancelInFlight: true)

    case .pullRequestReady(let form):
      state.git.edit(action)
      state.git.isWriting = true
      let (directory, plain) = (state.directory, form.request)
      return .run { send in
        let files = (try? await client.load(directory, .branch)) ?? form.files
        guard !files.isEmpty,
          let request = await words.pullRequest(form.subjects, files)
        else {
          await send(.git(.wordsFailed))
          return
        }
        await send(.git(.pullRequestWritten(request, over: plain)))
      }
      .cancellable(id: CancelID.words, cancelInFlight: true)

    case .commitConfirmed(let pushes):
      guard state.git.work == nil, let form = state.git.commit, form.canCommit else {
        return .none
      }
      return commit(&state, form, pushes: pushes)

    case .pullRequestTapped:
      guard let branch = state.git.branch else { return .none }
      let directory = state.directory
      return .run { send in
        let files = (try? await client.load(directory, .uncommitted)) ?? []
        let subjects = await gitClient.subjects(directory, branch)
        await send(
          .git(
            .pullRequestReady(
              .init(
                request: SideGitWords.pullRequest(subjects: subjects, branch: branch, files: files),
                files: files, hasCommits: !subjects.isEmpty, subjects: subjects))))
      }

    case .createConfirmed:
      guard state.git.work == nil, let form = state.git.pullRequest, form.canCreate else {
        return .none
      }
      return create(&state, form)

    case .done(let note):
      state.git.work = nil
      state.git.note = note
      if note.kind == .commit { state.git.commit = nil } else { state.git.pullRequest = nil }
      return .merge(.send(.delegate(.committed(note))), .send(.refresh))

    case .failed(let failure):
      state.git.work = nil
      state.git.failure = failure
      return .send(.refresh)

    case .getChangesTapped:
      return getChanges(&state)

    case .helpTapped:
      guard let failure = state.git.failure else { return .none }
      state.git.failure = nil
      return .send(.delegate(.ask(SideGitWords.help(failure))))

    default:
      state.git.edit(action)
      return .none
    }
  }

  private func getChanges(_ state: inout State) -> Effect<Action> {
    guard state.git.work == nil, state.atWork == nil, let branch = state.git.branch?.name else {
      return .none
    }
    state.git.failure = nil
    state.git.work = "Getting their changes"
    let directory = state.directory
    return .run { send in
      try await gitClient.getChanges(directory, branch)
      await send(.git(.working("Pushing")))
      do {
        try await gitClient.push(directory, branch)
      } catch {
        await send(.git(.failed(.push(error.localizedDescription))))
        return
      }
      await send(
        .git(
          .done(
            NodGitNote(kind: .commit, at: now, branch: branch, isPushed: true))))
    } catch: { error, send in
      await send(
        .git(
          .failed(
            error as? SideGitFailure
              ?? SideGitFailure(
                title: "Their changes do not fit yours",
                message: "Nothing was changed. Nod can help to bring the two together.",
                words: error.localizedDescription))))
    }
  }

  private func commit(_ state: inout State, _ form: SideGitForms.Commit, pushes: Bool)
    -> Effect<Action>
  {
    state.git.work = "Committing"
    let directory = state.directory
    let branch = state.git.branch?.name
    return .run { send in
      do {
        try await gitClient.commit(directory, SideCommit(form.message, form.chosen))
      } catch {
        await send(.git(.failed(.commit(error.localizedDescription))))
        return
      }
      var note = NodGitNote(
        kind: .commit, at: now, files: form.chosen.count, branch: branch ?? "this folder",
        title: form.message.split(separator: "\n").first.map(String.init) ?? "")
      if pushes, let branch {
        await send(.git(.working("Pushing")))
        do {
          try await gitClient.push(directory, branch)
          note.isPushed = true
        } catch {
          await send(.git(.done(note)))
          await send(.git(.failed(.push(error.localizedDescription))))
          return
        }
      }
      await send(.git(.done(note)))
    }
  }

  private func create(_ state: inout State, _ form: SideGitForms.PullRequest) -> Effect<Action> {
    guard let branch = state.git.branch, let name = branch.name else { return .none }
    let directory = state.directory
    let files = form.takesFiles ? form.files : []
    state.git.work = files.isEmpty ? "Pushing" : "Committing"
    return .run { send in
      if !files.isEmpty {
        do {
          try await gitClient.commit(directory, SideCommit(form.request.title, files))
        } catch {
          await send(.git(.failed(.commit(error.localizedDescription))))
          return
        }
        await send(.git(.committedFirst))
      }
      await send(.git(.working("Pushing")))
      do {
        try await gitClient.push(directory, name)
      } catch {
        await send(.git(.failed(.push(error.localizedDescription))))
        return
      }
      await send(.git(.working("Creating the pull request")))
      do {
        let address = try await gitClient.createPullRequest(directory, form.request, branch)
        await send(
          .git(
            .done(
              NodGitNote(
                kind: .pullRequest, at: now, files: files.count, branch: name, isPushed: true,
                title: form.request.title, url: address, isDraft: form.request.isDraft))))
      } catch {
        await send(.git(.failed(.pullRequest(error.localizedDescription))))
      }
    }
  }
}

extension SideCommit {
  init(_ message: String, _ files: [SideDiffFile]) {
    self.init(
      message: message,
      paths: files.flatMap { file -> [String] in
        if case .renamed(let old) = file.status { return [old, file.path] }
        return [file.path]
      })
  }
}

/// First versions of what a commit or pull request says, for the person to change.
enum SideGitWords {
  static func message(for files: [SideDiffFile]) -> String {
    guard !files.isEmpty else { return "" }
    let verb =
      files.allSatisfy { $0.status == .added }
      ? "Add" : files.allSatisfy { $0.status == .deleted } ? "Remove" : "Update"
    let names = files.map { ($0.path as NSString).lastPathComponent }
    switch names.count {
    case 1: return "\(verb) \(names[0])"
    case 2: return "\(verb) \(names[0]) and \(names[1])"
    default: return "\(verb) \(names[0]) and \(names.count - 1) more files"
    }
  }

  static func pullRequest(subjects: [String], branch: SideBranch, files: [SideDiffFile])
    -> SidePullRequest
  {
    let title: String
    if subjects.count == 1 {
      title = subjects[0]
    } else if subjects.isEmpty {
      title = message(for: files)
    } else {
      let words = (branch.name ?? "").split(separator: "/").last.map(String.init) ?? ""
      let plain = words.replacingOccurrences(of: "-", with: " ")
        .replacingOccurrences(of: "_", with: " ")
      title = plain.prefix(1).uppercased() + plain.dropFirst()
    }
    let body = subjects.count > 1 ? subjects.map { "- \($0)" }.joined(separator: "\n") : ""
    return SidePullRequest(title: title, body: body)
  }

  static func help(_ failure: SideGitFailure) -> String {
    let words = String(failure.words.prefix(4_000))
    return "\(failure.title). Can you help? Git said:\n\n```text\n\(words)\n```"
  }
}
