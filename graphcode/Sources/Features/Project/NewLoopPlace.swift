import ComposableArchitecture
import GraphcodeKit
import SwiftUI

/// Under the message box of New loop: the folder, the branch and the templates.
struct NewLoopPlace: View {
  @Bindable var store: StoreOf<ProjectFeature>
  let folders: [NodeDraftForm.Folder]
  let move: (String) -> Void

  private var isRemoteProject: Bool {
    RemoteProjectLocation.parse(projectPath: store.graph.project.path) != nil
  }

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 4) {
        whereItWorks
        Spacer(minLength: 8)
        whatItStartsFrom
      }
      VStack(alignment: .leading, spacing: 4) {
        HStack(spacing: 4) { whereItWorks }
        HStack(spacing: 4) { whatItStartsFrom }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  @ViewBuilder private var whereItWorks: some View {
    Menu {
      ForEach(folders) { folder in
        Toggle(
          isOn: Binding(
            get: { folder.path == store.graph.project.path }, set: { _ in go(to: folder) })
        ) {
          Text(folder.name)
          if let reason = folder.awayReason { Text(reason) }
        }
        .disabled(folder.awayReason != nil)
      }
    } label: {
      PlaceLabel(
        symbol: store.graph.isGlobal ? "point.3.connected.trianglepath.dotted" : "folder",
        words: store.graph.project.name)
    }
    .placeMenu()
    .disabled(folders.isEmpty || store.draftStaysReason != nil)
    .help(store.draftStaysReason ?? "The folder it works in")
    .accessibilityLabel("Folder: \(store.graph.project.name)")
    if !isRemoteProject, !store.graph.isGlobal { branch }
  }

  @ViewBuilder private var whatItStartsFrom: some View {
    if !store.isDraftBlank {
      Button("Discard") { store.send(.cancelNewNodeForm) }
        .buttonStyle(NodPickerFill(radius: 7))
        .font(.nod(size: 13))
        .foregroundStyle(NodStyle.secondary)
        .fixedSize()
        .help("Close this page and forget what was typed")
    }
    templates
  }

  private func go(to folder: NodeDraftForm.Folder) {
    guard folder.path != store.graph.project.path else { return }
    move(folder.path)
  }

  private var branch: some View {
    Menu {
      Picker("Branch", selection: $store.draftWorktree) {
        Text("This folder").tag(ProjectFeature.WorktreeSelection.none)
        ForEach(store.availableWorktrees) { worktree in
          Text(worktree.branch).tag(ProjectFeature.WorktreeSelection.existing(worktree))
        }
        Text("New branch").tag(ProjectFeature.WorktreeSelection.newBranch)
      }
      .pickerStyle(.inline)
      .labelsHidden()
    } label: {
      PlaceLabel(symbol: "arrow.triangle.branch", words: branchWords)
    }
    .placeMenu()
    .help("Where its changes go. This folder: among your own. New branch: into a copy.")
    .accessibilityLabel("Branch: \(branchWords)")
  }

  private var branchWords: String {
    switch store.draftWorktree {
    case .none: "This folder"
    case .newBranch: "New branch"
    case .existing(let worktree): worktree.branch
    }
  }

  private var templates: some View {
    Menu {
      Button("Choose a Template…") { store.send(.templatesButtonTapped) }
      Button("Save as Template…") { store.send(.saveTemplateTapped) }
        .disabled(!hasBriefToSave)
    } label: {
      PlaceLabel(symbol: "rectangle.split.3x1", words: "Templates")
    }
    .placeMenu()
    .background {
      // A shortcut inside a menu works only after the menu was open once.
      Button("") { store.send(.templatesButtonTapped) }
        .keyboardShortcut("t", modifiers: .command)
        .opacity(0)
        .accessibilityHidden(true)
    }
    .help("Start from a template (⌘T)")
  }

  private var hasBriefToSave: Bool {
    store.draftLoopType == .composite
      || !store.currentBriefText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }
}

private struct PlaceLabel: View {
  let symbol: String
  let words: String

  var body: some View {
    HStack(spacing: 7) {
      Image(systemName: symbol).font(.nod(size: 12)).foregroundStyle(NodStyle.secondary)
      Text(words).font(.nod(size: 13)).foregroundStyle(NodStyle.body).lineLimit(1)
      Image(systemName: "chevron.down").font(.nod(size: 8, weight: .medium))
        .foregroundStyle(NodStyle.muted)
    }
    .padding(.horizontal, 9)
    .frame(height: 26)
    .contentShape(Rectangle())
  }
}

extension View {
  fileprivate func placeMenu() -> some View {
    menuStyle(.button)
      .menuIndicator(.hidden)
      .buttonStyle(NodPickerFill(radius: 7))
      .fixedSize()
  }
}
