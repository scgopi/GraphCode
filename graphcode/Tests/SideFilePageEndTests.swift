import ComposableArchitecture
import Foundation
import GraphcodeKit
import Testing

@testable import graphcode

@MainActor
struct SideFilePageEndTests {
  private func workspace(_ page: SideFilesFeature.Page?) -> LoopWorkspaceFeature.State {
    let node = LoopNode(title: "Notes", loopType: .turnBased, backend: .nod)
    var layout = TerminalLayout.defaultLayout(forNode: node.id)
    let tab = SidePanelTab(kind: .files)
    layout.side = SidePanel(tabs: [tab], selectedTabID: tab.id, isVisible: true)
    var state = LoopWorkspaceFeature.State(
      node: node, layout: layout, projectPath: "/tmp/notes", projectName: "notes")
    state.sideFiles = SideFilesFeature.State()
    state.sideFiles?.page = page
    return state
  }

  @Test
  func aPageEndsWithWhateverShowedIt() {
    let live = UUID()
    let shown = SideFilesFeature.Page(path: "/a/x.html", livePage: live)
    let stays: [(inout AppFeature.State) -> Void] = [
      { _ in }, { $0.openLoop?.layout.side.isVisible = false },
    ]
    let ends: [(inout AppFeature.State) -> Void] = [
      { $0.openLoop?.sideFiles?.page?.livePage = nil },
      { $0.openLoop?.sideFiles?.page = .init(path: "/a/y.html") },
      { $0.openLoop = workspace(nil) }, { $0.openLoop = nil },
    ]
    for (index, change) in (stays + ends).enumerated() {
      let retired = LockIsolated<[UUID]>([])
      var state = AppFeature.State()
      state.openLoop = workspace(shown)
      withDependencies {
        $0.sideBrowserClient = SideBrowserClient { ids in retired.withValue { $0 += ids } }
      } operation: {
        let base = Reduce<AppFeature.State, AppFeature.Action> { state, _ in
          change(&state)
          return .none
        }
        _ = SideFilePageEnd(base: base).reduce(into: &state, action: .task)
      }
      #expect(retired.value == (index < stays.count ? [] : [live]), "\(index)")
    }
  }

  @Test
  func closingTheFilesTabShowsTheTextNextTime() async throws {
    let state = workspace(.init(path: "/a/x.html", livePage: UUID()))
    let tab = try #require(state.layout.side.selectedTabID)
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("page-end-\(UUID())", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = TestStore(initialState: state) {
      LoopWorkspaceFeature()
    } withDependencies: {
      $0.terminalLayoutStore = TerminalLayoutStore(baseDirectory: folder)
    }
    store.exhaustivity = .off
    await store.send(.side(.tabClosed(tab)))
    await store.receive(\.sideFiles.pageClosed)
    #expect(store.state.sideFiles?.page?.path == "/a/x.html")
    #expect(store.state.sideFiles?.page?.livePage == nil)
  }
}
