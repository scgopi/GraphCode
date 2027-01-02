import Dependencies
import Foundation
import GraphcodeKit

/// A loop or a chat that its chat's words found, with the part of the message that shows them.
struct ChatFound: Equatable, Sendable {
  let id: UUID
  let said: LoopSearch.PlacedText
}

/// What the index said last, perhaps to an earlier letter than the one typed now.
struct ChatAnswer: Equatable, Sendable {
  var typed = ""
  var found: [ChatFound] = []
}

/// Searching in the chats of this Mac. All of it is off the main thread, and nothing is opened
/// before the first call.
struct ChatSearch: Sendable {
  struct Loop: Equatable, Sendable {
    let id: UUID
    let project: String
    let backend: CLISessionBackendKind
  }

  struct Loops: Equatable, Sendable {
    var all: [Loop] = []
    var loaded: Set<String> = []
    var known: Set<String>?
  }

  var update: @Sendable (Loops) async -> Void
  var find: @Sendable (String) async -> [ChatFound]
  var deleteAll: @Sendable () async -> Void
}

extension ChatSearch: DependencyKey {
  /// The app that hosts the tests never reads the chats of whoever runs them.
  static let liveValue =
    ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
    ? live(folder: folder(of: .current)) : testValue

  /// The default workspace has no slug: its index lies beside the folders of the others.
  static func folder(of workspace: Workspace) -> URL {
    FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("dev.graphcode.app/search", isDirectory: true)
      .appendingPathComponent(workspace.slug, isDirectory: true)
  }

  static func deleteIndex(of workspace: Workspace) {
    let folder = folder(of: workspace)
    try? SearchIndex.delete(in: folder)
    // Only goes when it is empty.
    rmdir(folder.path)
  }

  static let testValue = ChatSearch(
    update: { _ in }, find: { _ in [] }, deleteAll: {})

  static func live(
    folder: URL, files: @escaping @Sendable ([Loop]) -> [ChatList.Loop] = ChatSearch.files
  ) -> ChatSearch {
    let indexer = ChatIndexer(folder: folder)
    return ChatSearch(
      update: { loops in
        _ = await indexer.update(
          to: ChatList(loops: files(loops.all), loaded: loops.loaded, known: loops.known))
      },
      find: { typed in
        guard let hits = try? SearchIndexReader(in: folder).find(typed) else { return [] }
        return hits.map { hit in
          ChatFound(
            id: hit.loop,
            said: .init(
              place: LoopSearch.Place(hit.author),
              text: LoopSearch.excerpt(of: hit.text, for: typed)))
        }
      },
      deleteAll: { try? await indexer.deleteAll() })
  }

  /// Only the conversation a loop is in now: what was said before `/clear`, or before the loop
  /// was started anew, is no longer in its chat.
  @Sendable static func files(of loops: [Loop]) -> [ChatList.Loop] {
    let transcripts = SessionTransplant.claudeTranscripts()
    return loops.map { loop in
      var files: [ChatFile] = []
      if RemoteProjectLocation.parse(projectPath: loop.project) == nil {
        switch loop.backend {
        case .nod:
          files.append(.init(kind: .nod, url: NodRuntimeLocator.eventsFile(forNodeID: loop.id)))
        case .claudeCode:
          if let session = SessionIDStore.load(forNodeID: loop.id), let url = transcripts[session] {
            files.append(.init(kind: .claude, url: url))
          }
        default: break
        }
        files.append(
          .init(
            kind: .memory, url: NodeMemory.logURL(forProjectPath: loop.project, nodeID: loop.id)))
      }
      return ChatList.Loop(id: loop.id, project: loop.project, files: files)
    }
  }
}

extension LoopSearch.Place {
  init(_ author: ChatPiece.Author) {
    self =
      switch author {
      case .person: .person
      case .loop: .answer
      case .message: .message
      case .note: .note
      }
  }
}

extension DependencyValues {
  var chatSearch: ChatSearch {
    get { self[ChatSearch.self] }
    set { self[ChatSearch.self] = newValue }
  }
}
