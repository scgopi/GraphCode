import AppKit
import ComposableArchitecture
import GraphcodeKit
import SwiftUI

/// Beside the tab Chats while no chat is open: the next one, before its first message.
struct NewChatView: View {
  let store: StoreOf<AppFeature>

  @State private var isEditing = false
  @State private var selectedFile: Int?
  @State private var pictureFailed = false

  private var page: NewChatPage { store.newChat }

  var body: some View {
    GeometryReader { pane in
      VStack(spacing: 24) {
        Text("What is on your mind?")
          .font(.nod(size: 22, weight: .semibold))
          .foregroundStyle(NodStyle.ink)
          .accessibilityAddTraits(.isHeader)
        VStack(alignment: .leading, spacing: 12) {
          box(maximumHeight: pane.size.height * 0.4)
          if let note {
            Text(note).font(.nod(size: 12.5)).foregroundStyle(NodStyle.secondary)
              .fixedSize(horizontal: false, vertical: true)
              .padding(.horizontal, 6)
          }
        }
      }
      .frame(maxWidth: 742)
      .padding(.horizontal, 20)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .background(NodTokens.Palette.surfaceGround)
    .dropDestination(for: URL.self) { urls, _ in
      let files = urls.filter(\.isFileURL)
      add(files)
      return !files.isEmpty
    }
    .task { await store.send(.newChat(.opened)).finish() }
  }

  private var note: String? {
    guard let agent = page.agent else {
      return page.found == nil
        ? nil
        : "No agent was found on this Mac. Install one, such as Claude Code, Copilot, Codex or "
          + "Antigravity, and come back to this page."
    }
    return agent == .nod
      ? nil : "Return opens the terminal and sends your message as the first one."
  }

  private func box(maximumHeight: CGFloat) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      if pictureFailed { NodPictureFailedLine().padding(.bottom, 8) }
      if !page.chat.files.isEmpty { files }
      NodComposerTextView(
        text: Binding(
          get: { page.chat.text }, set: { store.send(.newChat(.textChanged($0))) }),
        placeholder: "Ask anything",
        focus: NodPaneFocus(isActive: true, request: page.focusRequests),
        onEditing: { isEditing = $0 },
        onReturn: send,
        onCommandReturn: send,
        onEscape: {},
        onTab: { false },
        onAttach: add,
        onAttachFailed: { pictureFailed = true },
        onDeleteAttachment: removeLastFile,
        imageDirectory: FirstMessage(chat: page.chat.id).pictures,
        maximumHeight: maximumHeight
      )
      .fixedSize(horizontal: false, vertical: true)
      .accessibilityLabel("First message")
      controls.padding(.top, 12).padding(.leading, -6)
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

  private var files: some View {
    NodFlowRow(spacing: 14) {
      ForEach(Array(page.chat.files.enumerated()), id: \.offset) { index, file in
        NodAttachmentCard(
          attachment: file, isSelected: selectedFile == index,
          onSelect: { selectedFile = selectedFile == index ? nil : index },
          onRemove: {
            selectedFile = nil
            store.send(.newChat(.fileRemoved(index)))
          })
      }
    }
    .padding(.top, 2)
    .padding(.bottom, 12)
  }

  private var controls: some View {
    HStack(spacing: 8) {
      Button(action: pickFiles) {
        Image(systemName: "paperclip").font(.nod(size: 14)).frame(width: 28, height: 28)
      }
      .buttonStyle(NodPickerFill(radius: 6))
      .foregroundStyle(NodStyle.secondary)
      .help("Attach")
      .accessibilityLabel("Attach")
      if let agent = page.agent {
        NewChatAgentMenu(agent: agent, offered: page.offered) {
          store.send(.newChat(.agentPicked($0)))
        }
        if agent == .nod {
          NewChatModel(pick: page.chat.nodPick) { store.send(.newChat(.nodPicked($0))) }
        } else {
          Text("Opens in a terminal").font(.nod(size: 12.5)).foregroundStyle(NodStyle.secondary)
            .lineLimit(1)
        }
      }
      Spacer(minLength: 8)
      Button(action: send) {
        Image(systemName: "arrow.up")
          .font(.nod(size: 13, weight: .semibold))
          .foregroundStyle(
            page.canSend ? NodTokens.Palette.actionOnFill : NodStyle.secondary
          )
          .frame(width: 28, height: 28)
          .background(
            Circle().fill(page.canSend ? NodStyle.action : NodTokens.Palette.surfaceControl)
          )
          .contentShape(Circle())
      }
      .buttonStyle(.plain)
      .disabled(!page.canSend)
      .accessibilityLabel("Send")
    }
  }

  private func send() { store.send(.newChat(.sendTapped)) }

  private func add(_ files: [URL]) {
    pictureFailed = false
    guard !files.isEmpty else { return }
    store.send(.newChat(.filesAdded(files)))
  }

  private func removeLastFile() -> Bool {
    guard let last = page.chat.files.indices.last else { return false }
    store.send(.newChat(.fileRemoved(selectedFile ?? last)))
    selectedFile = nil
    return true
  }

  private func pickFiles() {
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = true
    panel.canChooseDirectories = false
    guard panel.runModal() == .OK else { return }
    add(panel.urls)
  }
}

struct NewChatAgentMenu: View {
  let agent: CLISessionBackendKind
  let offered: [CLISessionBackendKind]
  let onPick: (CLISessionBackendKind) -> Void

  var body: some View {
    Menu {
      if offered.contains(.nod) { item(.nod) }
      let terminals = offered.filter { $0 != .nod }
      if !terminals.isEmpty {
        Section("In a terminal") { ForEach(terminals, id: \.self) { item($0) } }
      }
    } label: {
      AgentPill(agent: agent)
    }
    .agentPillMenu()
    .accessibilityLabel("Who answers: \(agent.displayName)")
  }

  private func item(_ agent: CLISessionBackendKind) -> some View {
    Toggle(
      isOn: Binding(get: { agent == self.agent }, set: { _ in onPick(agent) })
    ) {
      Label(agent.displayName, systemImage: AgentPill.symbol(agent))
    }
  }
}

/// Who answers, under a message box.
struct AgentPill: View {
  let agent: CLISessionBackendKind

  var body: some View {
    HStack(spacing: 7) {
      Image(systemName: Self.symbol(agent)).font(.nod(size: 12))
      Text(agent.displayName).font(.nod(size: 13, weight: .semibold)).lineLimit(1)
      Image(systemName: "chevron.down").font(.nod(size: 8, weight: .medium))
        .foregroundStyle(NodStyle.muted)
    }
    .foregroundStyle(NodStyle.ink)
    .padding(.horizontal, 10)
    .frame(height: 28)
    .contentShape(Rectangle())
  }

  static func symbol(_ agent: CLISessionBackendKind) -> String {
    agent == .nod ? "bubble.left.and.bubble.right" : "apple.terminal"
  }
}

extension View {
  func agentPillMenu() -> some View {
    menuStyle(.button)
      .menuIndicator(.hidden)
      .buttonStyle(NodPickerFill(normal: NodTokens.Palette.surfaceControl, radius: 6))
      .fixedSize()
  }
}

private struct NewChatModel: View {
  let pick: NodPick?
  let onPick: (NodPick?) -> Void

  var body: some View {
    let settings = SettingsModel.shared.settings.nod
    NodDraftModelField(
      pick: Binding(get: { pick }, set: onPick),
      start: settings.start(for: .sketch, tier: nil, picked: pick), settings: settings,
      loopType: .sketch, isQuiet: true)
  }
}
