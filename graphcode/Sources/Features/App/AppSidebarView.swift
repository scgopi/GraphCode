import ComposableArchitecture
import GraphcodeKit
import SwiftUI
import UniformTypeIdentifiers

/// The left pane: the list of the tab that is open, Chats or Graphs, over one workspace. The tabs
/// themselves are in the title row, see `SidebarTitleRow`.
///
/// A scrolled stack of rows and not a `List`: a `List` opens whatever the arrow keys pass, and
/// its rows cannot have the design's sizes.
struct AppSidebarView: View {
  @Bindable var store: StoreOf<AppFeature>

  /// The `codespaces` ramp, read once here and not inside of a menu.
  var offersCodespaces: Bool = FeatureRamps.isEnabled(.codespaces)

  /// The folder whose loops, or which itself, a dialog is asking about. Nothing of this should
  /// outlive the app.
  @State private var deletingLoopsOf: ProjectFeature.State?
  @State private var deletingFolder: ProjectFeature.State?
  @State private var isNarrow = false

  var body: some View {
    // Both stay, so that each keeps its place in the list.
    ZStack {
      tab(.chats) { ChatListView(store: store, isNarrow: isNarrow) }
      tab(.code) {
        CodeListView(
          store: store, offersCodespaces: offersCodespaces, isNarrow: isNarrow,
          deleteLoops: { deletingLoopsOf = store.projects[id: $0] },
          deleteFolder: { deletingFolder = store.projects[id: $0] })
      }
    }
    // A list that touches the title row is drawn under it, with a blur of the system's own.
    .padding(.top, 1)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    .onGeometryChange(for: Bool.self) {
      $0.size.width < LeftSidebarStyle.narrowBelow
    } action: {
      isNarrow = $0
    }
    .safeAreaInset(edge: .bottom, spacing: 0) { SidebarFoot(store: store) }
    .background { LeftSidebarStyle.Colors.ground.ignoresSafeArea() }
    .modifier(
      SidebarDialogs(
        store: store, projectPendingLoopDeletion: $deletingLoopsOf,
        projectPendingDelete: $deletingFolder))
  }

  private func tab(_ tab: SidebarTab, @ViewBuilder _ content: () -> some View) -> some View {
    let isOpen = store.sidebar.tab == tab
    return content()
      .opacity(isOpen ? 1 : 0)
      .allowsHitTesting(isOpen)
      .disabled(!isOpen)
      .accessibilityHidden(!isOpen)
  }
}

/// The update, an error of adding a folder, and the workspace.
private struct SidebarFoot: View {
  let store: StoreOf<AppFeature>

  var body: some View {
    VStack(spacing: 0) {
      // Gone while it installs, and when it only waits for a new start.
      if store.workspaces.managesUpdates, let update = store.offeredUpdate,
        store.updateInstallProgress == nil, !store.isUpdateReadyToRelaunch
      {
        SidebarUpdateBanner(version: update.version) { store.send(.updateBannerTapped) }
          .padding(EdgeInsets(top: 8, leading: 10, bottom: 10, trailing: 10))
      }
      if let errorMessage = store.welcome.errorMessage {
        Text(errorMessage)
          .font(LeftSidebarStyle.small)
          .foregroundStyle(NodStyle.failed)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(EdgeInsets(top: 8, leading: 18, bottom: 8, trailing: 18))
      }
      WorkspaceFooter(store: store)
    }
    .background(LeftSidebarStyle.Colors.ground)
  }
}

private struct SidebarDialogs: ViewModifier {
  let store: StoreOf<AppFeature>
  @Binding var projectPendingLoopDeletion: ProjectFeature.State?
  @Binding var projectPendingDelete: ProjectFeature.State?

  func body(content: Content) -> some View {
    content
      .fileImporter(
        isPresented: Binding(
          get: { store.welcome.isOpenPanelPresented },
          set: { store.send(.welcome(.setOpenPanelPresented($0))) }
        ),
        allowedContentTypes: [.folder]
      ) { result in
        store.send(.welcome(.folderPickerResult(result)))
      }
      // The clone sheet. Dismissing it mid-clone cancels the clone — that's
      // `.cloneCancelled`'s job, not a side effect of the binding.
      .sheet(
        isPresented: Binding(
          get: { store.welcome.cloneDraft != nil },
          set: { if !$0 { store.send(.welcome(.cloneCancelled)) } }
        )
      ) {
        CloneRepositoryFormView(store: store.scope(state: \.welcome, action: \.welcome))
      }
      .confirmationDialog(
        "Delete this project's loops?",
        isPresented: Binding(
          get: { projectPendingLoopDeletion != nil },
          set: { if !$0 { projectPendingLoopDeletion = nil } }
        ),
        presenting: projectPendingLoopDeletion
      ) { project in
        Button("Delete Loops", role: .destructive) {
          store.send(.projectDeleteLoopsConfirmed(project.id))
          projectPendingLoopDeletion = nil
        }
        Button("Cancel", role: .cancel) { projectPendingLoopDeletion = nil }
      } message: { project in
        Text(
          """
          \(project.graph.project.name)'s nodes and edges will be permanently deleted. \
          The folder itself is not touched.
          """)
      }
      .confirmationDialog(
        "Delete this project?",
        isPresented: Binding(
          get: { projectPendingDelete != nil },
          set: { if !$0 { projectPendingDelete = nil } }
        ),
        presenting: projectPendingDelete
      ) { project in
        Button("Remove from GraphCode") {
          store.send(.projectRemoveTapped(project.id))
          projectPendingDelete = nil
        }
        // A remote project's folder lives on another machine — offering to trash it
        // locally would be a lie, so the choice narrows to removal.
        if RemoteProjectLocation.parse(projectPath: project.id) == nil {
          Button("Move Folder to Trash", role: .destructive) {
            store.send(.projectDeleteFromDiskConfirmed(project.id))
            projectPendingDelete = nil
          }
        }
        Button("Cancel", role: .cancel) { projectPendingDelete = nil }
      } message: { project in
        Text(
          """
          Remove \(project.graph.project.name) from GraphCode — its saved loops survive \
          for whenever you re-add it — or also delete its loops and move the folder to \
          the Trash, where it stays recoverable.
          """)
      }
  }
}

#Preview {
  AppSidebarView(store: Store(initialState: AppFeature.State()) { AppFeature() })
    .frame(width: 240, height: 700)
}
