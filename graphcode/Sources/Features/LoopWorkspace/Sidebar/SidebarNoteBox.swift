import SwiftUI

/// Writes a note to every loop of the project, in place.
struct SidebarNoteBox: View {
  let note: SidebarNote
  let projectName: String
  /// Half of the sidebar.
  let most: CGFloat
  let send: (SidebarAction) -> Void

  @State private var textRequest = 0
  @State private var topicRequest = 0

  /// What stands around the text: the topic, the buttons, the line under the box.
  private static let around: CGFloat = 104

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Rectangle().fill(NodTokens.Sidebar.divider).frame(height: 1)
      Group {
        if note.isOpen { open } else { closed }
      }
      .padding(EdgeInsets(top: 10, leading: 12, bottom: 12, trailing: 12))
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Leave a note")
  }

  private var closed: some View {
    Button {
      textRequest += 1
      send(.noteOpened)
    } label: {
      HStack(spacing: 8) {
        Image(systemName: "pencil").font(.system(size: 12))
        Text(verbatim: note.trimmed.isEmpty ? "Leave a note for all loops" : draft)
          .font(.system(size: 13))
          .lineLimit(1)
          .truncationMode(.tail)
        Spacer(minLength: 0)
      }
      .foregroundStyle(note.trimmed.isEmpty ? NodStyle.secondary : NodStyle.body)
      .padding(.horizontal, 10)
      .frame(height: 32)
      .background(RoundedRectangle(cornerRadius: 8).fill(NodTokens.Sidebar.field))
      .overlay(
        RoundedRectangle(cornerRadius: 8).strokeBorder(NodTokens.Sidebar.fieldLine, lineWidth: 1)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }

  private var draft: String { "Not posted yet: " + SidebarMessageWords.flat(note.trimmed) }

  private var open: some View {
    VStack(alignment: .leading, spacing: 8) {
      VStack(alignment: .leading, spacing: 10) {
        NodComposerTextView(
          text: Binding(get: { note.text }, set: { send(.noteChanged($0)) }),
          placeholder: "Leave a note for all loops",
          focus: NodPaneFocus(isActive: true, request: textRequest),
          onReturn: {}, onCommandReturn: { send(.notePosted) }, onEscape: { send(.noteClosed) },
          onTab: {
            topicRequest += 1
            return true
          },
          style: SidebarStyle.text, maximumHeight: max(most - Self.around, 40),
          returnBreaksLine: true, keepsKeyboard: true
        )
        .accessibilityLabel("Note")
        HStack(spacing: 4) {
          topic
          Spacer(minLength: 0)
          if let count = note.countWords {
            Text(verbatim: count)
              .font(.system(size: 12))
              .monospacedDigit()
              .foregroundStyle(note.left < 0 ? NodStyle.failed : NodStyle.secondary)
              .fixedSize()
          }
          Button("Cancel") { send(.noteClosed) }
            .buttonStyle(SidebarButtonStyle())
            .help("Close (Esc). Your text stays.")
          Button("Post note") { send(.notePosted) }
            .buttonStyle(SidebarButtonStyle(look: .filled))
            .disabled(!note.canPost)
            .help("Post the note (⌘⏎)")
        }
      }
      .padding(EdgeInsets(top: 11, leading: 12, bottom: 9, trailing: 8))
      .background(RoundedRectangle(cornerRadius: 12).fill(NodTokens.Palette.surfaceBox))
      .overlay(
        RoundedRectangle(cornerRadius: 12).strokeBorder(NodStyle.boxTyping, lineWidth: 1))
      Text(verbatim: under)
        .font(.system(size: 12))
        .foregroundStyle(note.hasFailed ? NodStyle.failed : NodStyle.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 2)
    }
  }

  private var under: String {
    note.hasFailed
      ? "The note did not arrive. Your text is still here."
      : "Every loop in \(projectName) can read it, also loops you start later."
  }

  private var topic: some View {
    HStack(spacing: 6) {
      Text("Topic").font(.system(size: 12.5)).foregroundStyle(NodStyle.secondary).fixedSize()
      SidebarField(
        text: Binding(get: { note.topic }, set: { send(.noteTopicChanged($0)) }),
        label: "Topic, can stay empty", size: 12.5, focusRequest: topicRequest,
        onKey: topicKey
      )
      .frame(height: 16)
      .padding(.horizontal, 8)
      .frame(minWidth: 40, maxWidth: 100)
      .frame(height: 24)
      .background(RoundedRectangle(cornerRadius: 6).fill(NodTokens.Palette.surfaceControl))
    }
  }

  private func topicKey(_ key: SidebarField.Key) -> Bool {
    switch key {
    case .escape: send(.noteClosed)
    case .commandEnter: send(.notePosted)
    case .tab, .backtab, .enter: textRequest += 1
    case .up, .down: return false
    }
    return true
  }
}
