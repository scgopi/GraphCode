import ComposableArchitecture
import GraphcodeKit
import SwiftUI
import UniformTypeIdentifiers

/// New loop, as a page beside the sidebar: the task, what its type needs, who does it and where.
struct NodeDraftForm: View {
  struct Folder: Equatable, Identifiable {
    let path: String
    let name: String
    var awayReason: String?
    var id: String { path }
  }

  @Bindable var store: StoreOf<ProjectFeature>
  var readNodSettings: () -> NodSettings = { SettingsModel.shared.settings.nod }
  /// The other places the loop can go to.
  var folders: [Folder] = []
  var move: (String) -> Void = { _ in }

  @Environment(\.handoverAccess) private var handover
  @State private var nodSignedIn: Bool?
  @State private var isEditing = false
  @State private var showsMore = false
  @State private var focusRequests = 0

  private var nodSettings: NodSettings {
    isRemoteProject ? HostNodSettings(readNodSettings()).onAHost : readNodSettings()
  }
  private var nodStart: NodStart {
    let (type, tier, picked) = (store.draftLoopType, store.draftModelTier, store.draftNodPick)
    return nodSettings.start(
      for: type, tier: tier,
      picked: isRemoteProject && picked?.engine != .copilotSDK ? nil : picked)
  }

  /// Whether this graph's repository lives on another machine — see
  /// `RemoteProjectLocation`. Drives which bindings the form can honestly offer.
  private var isRemoteProject: Bool {
    RemoteProjectLocation.parse(projectPath: store.graph.project.path) != nil
  }

  var body: some View {
    GeometryReader { pane in
      if store.templates.isPickerOpen {
        TemplatePickerView(store: store)
          .padding(20)
          .frame(maxWidth: 600, maxHeight: 640)
          .background(RoundedRectangle(cornerRadius: 16).fill(NodTokens.Palette.surfaceBox))
          .padding(20)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        ScrollView {
          page(maximumHeight: max(pane.size.height * 0.3, 60))
            .frame(maxWidth: 742)
            .padding(20)
            .frame(maxWidth: .infinity, minHeight: pane.size.height)
        }
        .scrollBounceBehavior(.basedOnSize)
      }
    }
    .background(NodTokens.Palette.surfaceGround)
    .sheet(item: $store.templates.pendingSave) { _ in
      TemplateSaveSheet(store: store)
    }
    // A text field takes only words from ⌘V, so a picture is caught before it.
    .catchingPastedImages(isEnabled: !store.templates.isPickerOpen) { payload in
      store.send(.draftAttachment(.imageArrived(payload)))
    }
    .onDrop(of: [.fileURL, .image], isTargeted: nil) { providers in
      Task { @MainActor in
        for provider in providers {
          let payload = await DraftImageImport.payload(from: [provider])
          attach(payload)
        }
      }
      return true
    }
    .onExitCommand { store.send(.newNodeFormPutAside) }
    .onChange(of: store.templates.focusRequest == .brief, initial: true) { _, wants in
      guard wants else { return }
      focusRequests += 1
      store.send(.templateFocusConsumed)
    }
    .task(id: nodStart.engine) { await readSignIn() }
  }

  private func page(maximumHeight: CGFloat) -> some View {
    VStack(spacing: 0) {
      Text(store.draftLoopType == .composite ? "What is the group called?" : "What should it do?")
        .font(.nod(size: 22, weight: .semibold))
        .foregroundStyle(NodStyle.ink)
        .accessibilityAddTraits(.isHeader)
      if let belonging {
        Text(belonging).font(.nod(size: 13)).foregroundStyle(NodStyle.secondary)
          .lineLimit(1).padding(.top, 4)
      }
      VStack(alignment: .leading, spacing: 10) {
        AppliedTemplateStrip(store: store)
        box(maximumHeight: maximumHeight)
      }
      .padding(.top, 20)
      NewLoopPlace(store: store, folders: folders, move: move).padding(.top, 8).padding(
        .horizontal, 8)
      if store.draftWorktree == .newBranch {
        NewLoopField(
          label: "Name of the branch", placeholder: "Name of the branch",
          text: $store.draftBranch, isMono: true, takesFocusRequest: store.templateFocus(.branch),
          onTokenJump: store.tokenJump, submit: create
        )
        .padding(.top, 8)
      }
      LoopTypeChips(types: LoopType.allCases, chosen: store.draftLoopType) {
        store.send(.draftTypeChosen($0))
      }
      .padding(.top, 16)
      Text(LoopTypeChips.sentence(store.draftLoopType))
        .font(.nod(size: 13)).foregroundStyle(NodStyle.secondary)
        .multilineTextAlignment(.center)
        .padding(.top, 12)
      notes.padding(.top, 12)
    }
  }

  /// The loop this one will hang off, or the group it goes into.
  private var belonging: String? {
    if let parent = store.draftParentNodeID.flatMap({ store.canvasGraph.nodes[id: $0] }) {
      return store.draftParentIsCustodial ? "Child of \(parent.title)" : "After \(parent.title)"
    }
    return store.openComposite.map { "In the group \($0.title)" }
  }

  // MARK: The box

  private func box(maximumHeight: CGFloat) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      NodComposerTextView(
        text: Binding(get: { store.currentBriefText }, set: write),
        placeholder: placeholder,
        focus: NodPaneFocus(isActive: true, request: focusRequests),
        onEditing: { isEditing = $0 },
        onReturn: create,
        onCommandReturn: create,
        onEscape: { store.send(.newNodeFormPutAside) },
        onTab: store.tokenJump,
        onAttach: attach,
        maximumHeight: maximumHeight
      )
      .fixedSize(horizontal: false, vertical: true)
      .accessibilityLabel(placeholder)
      DraftAttachmentStrip(store: store).padding(.top, 8)
      if store.draftLoopType != .sketch {
        NewLoopLines(store: store, showsMore: $showsMore, submit: create)
      }
      controls.padding(.top, 12)
        .padding(.leading, store.draftLoopType == .composite ? 0 : -6)
    }
    .padding(EdgeInsets(top: 15, leading: 18, bottom: 11, trailing: 14))
    .background(
      RoundedRectangle(cornerRadius: NodTokens.Radius.messageBox)
        .fill(NodTokens.Palette.surfaceBox)
    )
    .overlay(
      RoundedRectangle(cornerRadius: NodTokens.Radius.messageBox)
        .stroke(isEditing ? NodStyle.boxTyping : NodTokens.Palette.lineStrong, lineWidth: 1))
  }

  private func write(_ text: String) {
    switch store.draftLoopType {
    case .sketch: store.draftSketchNote = text
    case .goalBased: store.draftGoal = text
    case .timeBased: store.draftTimedTask = text
    case .turnBased: store.draftFirstInstruction = text
    case .composite: store.draftTitle = text
    }
  }

  private var placeholder: String {
    switch store.draftLoopType {
    case .sketch: "Write the task, or leave it empty and start"
    case .goalBased: "Write the task"
    case .timeBased: "Write what to do each time"
    case .turnBased: "Write what to do first"
    case .composite: "Name of the group"
    }
  }

  private var controls: some View {
    HStack(spacing: 8) {
      if store.draftLoopType != .composite {
        Button(action: pickPictures) {
          Image(systemName: "paperclip").font(.nod(size: 14)).frame(width: 28, height: 28)
        }
        .buttonStyle(NodPickerFill(radius: 6))
        .foregroundStyle(NodStyle.secondary)
        .help("Attach a picture")
        .accessibilityLabel("Attach a picture")
      }
      RunsAsAgentMenu(
        backend: $store.draftBackend, loopType: store.draftLoopType,
        projectPath: store.graph.project.path, nodStart: nodStart, nodSignedIn: nodSignedIn)
      model
      Spacer(minLength: 8)
      Button(action: create) {
        Image(systemName: "arrow.up")
          .font(.nod(size: 13, weight: .semibold))
          .foregroundStyle(canCreate ? NodTokens.Palette.actionOnFill : NodStyle.secondary)
          .frame(width: 28, height: 28)
          .background(
            Circle().fill(canCreate ? NodStyle.action : NodTokens.Palette.surfaceControl)
          )
          .contentShape(Circle())
      }
      .buttonStyle(.plain)
      .disabled(!canCreate)
      .help(missing ?? NodeDraftRecap(draft: store.draft, worktree: store.draftWorktree).sentence)
      .accessibilityLabel(store.draftLoopType == .composite ? "Create and open" : "Start")
    }
  }

  @ViewBuilder private var model: some View {
    if store.draftBackend == .nod {
      NodDraftModelField(
        pick: $store.draftNodPick, start: nodStart, settings: nodSettings,
        loopType: store.draftLoopType, isOnHost: isRemoteProject, isQuiet: true)
    } else {
      let tier = store.draftModelTier ?? .standard
      Menu {
        Picker(
          "Model", selection: Binding(get: { tier }, set: { store.draftModelTier = $0 })
        ) {
          ForEach(ModelTier.allCases, id: \.self) { Text($0.displayName).tag($0) }
        }
        .pickerStyle(.inline)
        .labelsHidden()
      } label: {
        Text(tier.displayName).font(.nod(size: 12.5)).foregroundStyle(NodStyle.secondary)
          .lineLimit(1).frame(minHeight: 28).contentShape(Rectangle())
      }
      .menuStyle(.button)
      .menuIndicator(.hidden)
      .buttonStyle(.plain)
      .fixedSize()
      .accessibilityLabel("Model: \(tier.displayName)")
    }
  }

  // MARK: What stands in the way

  @ViewBuilder private var notes: some View {
    VStack(spacing: 8) {
      if let refusal = store.nodRefusal {
        DraftWarningNote(text: refusal.sentence + ". Choose another agent.")
        if refusal == .overSSH, let move = handover.open(store.graph.project.path) {
          Button("Hand Over to Its Host…", action: move)
        }
      } else if !store.draftBackend.canHost(store.draftLoopType) {
        DraftWarningNote(
          text: BackendPicker.unsupportedReason(
            backend: store.draftBackend, loopType: store.draftLoopType))
      } else if store.draftBackend == .nod {
        NewLoopNote(text: nodStart.sentence(for: store.draftLoopType))
          .multilineTextAlignment(.center)
      }
      if store.draftAttachments.isUploading {
        NewLoopNote(text: "Copying the pictures…")
      } else if let away = store.hostAwayReason {
        DraftWarningNote(text: away)
      }
      if let notice = store.templates.saveNotice { TemplateSavedLine(store: store, notice: notice) }
    }
    .frame(maxWidth: 520)
  }

  private var canCreate: Bool {
    store.draft.isValid && store.nodRefusal == nil && !store.draftBlocksOnTokens
      && !store.draftAttachments.isUploading && !store.isHostAway
  }

  /// Which field is missing, in the words of the thing that is missing.
  private var missing: String? {
    if let away = store.hostAwayReason { return away }
    if let refusal = store.nodRefusal { return refusal.sentence }
    if let first = store.unfilledTokens.first { return "Fill in {\(first)} first" }
    guard !store.draft.isValid else { return nil }
    guard store.draftBackend.canHost(store.draftLoopType) else {
      return "This agent cannot do this type of loop"
    }
    return store.draftLoopType == .composite ? "Name the group first" : "Write the task first"
  }

  private func create() {
    guard canCreate else { return }
    store.send(.createNodeConfirmed)
  }

  private func attach(_ files: [URL]) {
    for file in files { attach(DraftImageImport.payload(ofFileAt: file)) }
  }

  private func attach(_ picture: DraftImageImport.Payload?) {
    store.send(
      .draftAttachment(
        picture.map { .imageArrived($0) }
          ?? .rejected("That isn't an image GraphCode can attach.")))
  }

  private func pickPictures() {
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = true
    panel.canChooseDirectories = false
    panel.allowedContentTypes = [.image]
    guard panel.runModal() == .OK else { return }
    attach(panel.urls)
  }

  private func readSignIn() async {
    // A host has a sign-in of its own.
    guard !isRemoteProject else { return }
    if let picked = nodSettings.lastPicked?.engine {
      let isSignedIn = await NodEngineOffers.isSignedIn(picked)
      SettingsModel.shared.settings.nod.notePick(on: picked, isSignedIn: isSignedIn)
    }
    nodSignedIn = await NodEngineOffers.isSignedIn(nodStart.engine)
  }
}
