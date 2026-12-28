import ComposableArchitecture
import Foundation
import GraphcodeKit

/// The side panel's Diff tab: what changed in the loop's folder, and comments on its lines
/// that go to the main chat together.
@Reducer
struct SideDiffFeature {
  struct Comment: Equatable, Identifiable, Sendable {
    var path: String
    var line: SideDiffFile.Line
    var text: String

    var id: String { SideDiffFeature.key(path, line) }
  }

  @ObservableState
  struct State: Equatable {
    var directory: String
    var base: SideDiffClient.Base = .uncommitted
    var files: [SideDiffFile] = []
    var isLoading = false
    var hasLoaded = false
    var error: String?
    var collapsed: Set<String> = []
    var comments: [Comment] = []
    /// The file to bring into view, and how often one was asked for.
    var wanted: String?
    var wantedCount = 0
    /// Files somebody has read. One that changes again is no longer among them.
    var viewed: [String: SideDiffFile] = [:]
    var git = SideGitForms()
    /// Who is working in this folder right now, if anybody is.
    var atWork: String?
    /// The line being commented on, and what has been typed so far.
    var editing: Comment?
  }

  enum Action: Equatable {
    case refresh
    /// The agent changed something: read again once it pauses.
    case filesTouched
    case loaded([SideDiffFile])
    case failed(String)
    case baseChosen(SideDiffClient.Base)
    case fileToggled(String)
    case viewedToggled(String)
    /// To the next or the previous change.
    case stepped(Int)
    /// A file named in the chat: it is opened and scrolled to.
    case fileWanted(String)
    case commentStarted(path: String, line: SideDiffFile.Line)
    case commentChanged(String)
    case commentSaved
    case commentCancelled
    case commentRemoved(String)
    case sendTapped
    case git(SideGitAction)
    case delegate(Delegate)

    enum Delegate: Equatable {
      case send(String)
      case committed(NodGitNote)
      /// Words for the message box, for the person to send.
      case ask(String)
      case open(URL)
    }
  }

  enum CancelID { case load, wait, words }

  @Dependency(\.sideDiffClient) var client
  @Dependency(\.continuousClock) var clock
  @Dependency(\.sideGitClient) var gitClient
  @Dependency(\.sideWordsClient) var words
  @Dependency(\.date.now) var now

  static func key(_ path: String, _ line: SideDiffFile.Line) -> String {
    let number = line.new.map { "+\($0)" } ?? "-\(line.old ?? 0)"
    return "\(path):\(number)"
  }

  var body: some ReducerOf<Self> {
    Reduce { state, action in
      switch action {
      case .refresh:
        state.isLoading = true
        let (directory, base) = (state.directory, state.base)
        return .run { send in
          await send(.git(.branchRead(gitClient.branch(directory))))
          do {
            await send(.loaded(try await client.load(directory, base)))
          } catch {
            await send(.failed(error.localizedDescription))
          }
        }
        .cancellable(id: CancelID.load, cancelInFlight: true)

      case .filesTouched:
        return .run { send in
          try await clock.sleep(for: .milliseconds(500))
          await send(.refresh)
        }
        .cancellable(id: CancelID.wait, cancelInFlight: true)

      case .loaded(let files):
        state.isLoading = false
        state.hasLoaded = true
        state.error = nil
        if state.files != files { state.files = files }
        for file in files where state.viewed[file.path].map({ $0 != file }) == true {
          state.viewed[file.path] = nil
          state.collapsed.remove(file.path)
        }
        return .none

      case .failed(let message):
        state.isLoading = false
        state.hasLoaded = true
        state.files = []
        state.error = message
        return .none

      case .baseChosen(let base):
        state.base = base
        return .send(.refresh)

      case .fileToggled(let path):
        state.collapsed.formSymmetricDifference([path])
        return .none

      case .viewedToggled(let path):
        if state.viewed.removeValue(forKey: path) != nil {
          state.collapsed.remove(path)
        } else {
          state.viewed[path] = state.files.first { $0.path == path }
          state.collapsed.insert(path)
        }
        return .none

      case .stepped(let step):
        let places = state.files.flatMap { file in
          file.hunks.map { SideDiffRow.id(of: $0, in: file) }
        }
        guard !places.isEmpty else { return .none }
        let place = places.firstIndex { $0 == state.wanted }
        let next = place.map { $0 + step } ?? (step > 0 ? 0 : places.count - 1)
        let wanted = places[min(max(next, 0), places.count - 1)]
        if let file = state.files.first(where: { file in
          file.hunks.contains { SideDiffRow.id(of: $0, in: file) == wanted }
        }) {
          state.collapsed.remove(file.path)
        }
        state.wanted = wanted
        state.wantedCount += 1
        return .none

      case .git(let action):
        return git(&state, action)

      case .fileWanted(let path):
        state.collapsed.remove(path)
        state.wanted = path
        state.wantedCount += 1
        return .none

      case .commentStarted(let path, let line):
        let started = Comment(path: path, line: line, text: "")
        state.editing = state.comments.first { $0.id == started.id } ?? started
        return .none

      case .commentChanged(let text):
        state.editing?.text = text
        return .none

      case .commentSaved:
        guard var comment = state.editing else { return .none }
        comment.text = comment.text.trimmingCharacters(in: .whitespacesAndNewlines)
        state.editing = nil
        state.comments.removeAll { $0.id == comment.id }
        if !comment.text.isEmpty { state.comments.append(comment) }
        return .none

      case .commentCancelled:
        state.editing = nil
        return .none

      case .commentRemoved(let id):
        state.comments.removeAll { $0.id == id }
        return .none

      case .sendTapped:
        guard !state.comments.isEmpty else { return .none }
        let message = Self.message(for: state.comments)
        state.comments = []
        return .send(.delegate(.send(message)))

      case .delegate:
        return .none
      }
    }
  }

  /// Quotes each line: the file may have moved on by the time Nod reads this.
  static func message(for comments: [Comment]) -> String {
    let notes = comments.map { comment in
      let line = comment.line
      let place =
        line.new.map { "\(comment.path):\($0)" }
        ?? "\(comment.path), removed line \(line.old ?? 0)"
      return "\(place)\n> \(line.text.trimmingCharacters(in: .whitespaces))\n\(comment.text)"
    }
    return "Please address these comments on the current changes.\n\n"
      + notes.joined(separator: "\n\n")
  }
}
