import ComposableArchitecture
import GraphcodeKit
import SwiftUI

/// A small square button in the panel's bars.
struct SidePanelButton: View {
  let symbol: String
  let name: String
  var size: CGFloat = 26
  let action: () -> Void

  @State private var isHovering = false
  @Environment(\.isEnabled) private var isEnabled

  var body: some View {
    Button(action: action) {
      Image(systemName: symbol)
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(NodStyle.secondary)
        .frame(width: size, height: size)
        .background(
          RoundedRectangle(cornerRadius: 6)
            .fill(isHovering && isEnabled ? NodTokens.Palette.surfaceMenu : .clear)
        )
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .opacity(isEnabled ? 1 : 0.4)
    .onHover { isHovering = $0 }
    .help(name)
    .accessibilityLabel(name)
  }
}

/// Comments that wait, and what can be done with the changes.
struct SideDiffFoot: View {
  let store: StoreOf<SideDiffFeature>

  private var branch: SideBranch? { store.git.branch }

  private var offersPullRequest: Bool {
    guard let branch, branch.repository != nil, branch.name != nil, !branch.isBase else {
      return false
    }
    return store.git.note?.kind != .pullRequest
  }

  var body: some View {
    let count = store.comments.count
    VStack(alignment: .leading, spacing: 10) {
      if count > 0 {
        HStack(spacing: 8) {
          Text("\(count) comment\(count == 1 ? "" : "s") not sent")
            .font(.system(size: 13)).foregroundStyle(NodStyle.body)
          Spacer(minLength: 4)
          Button("Send \(count) comment\(count == 1 ? "" : "s")") { store.send(.sendTapped) }
            .buttonStyle(NodButtonStyle(weight: .primary))
        }
      }
      if let note = store.git.note {
        NodGitNoteLine(note: note) { store.send(.delegate(.open($0))) }
      }
      HStack(spacing: 8) {
        if store.base == .branch || !store.files.isEmpty {
          Button("Commit") { store.send(.git(.commitTapped)) }
        }
        if offersPullRequest {
          Button("Create pull request") { store.send(.git(.pullRequestTapped)) }
        }
        Spacer(minLength: 4)
        Text(branch?.name ?? "")
          .font(.system(size: 12.5)).foregroundStyle(NodStyle.muted)
          .lineLimit(1).truncationMode(.middle)
      }
      .buttonStyle(NodButtonStyle(weight: .secondary))
      .disabled(store.git.isOpen)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 10)
    .background(NodTokens.Palette.surfaceSidebar)
    .overlay(alignment: .top) {
      Rectangle().fill(NodTokens.Palette.lineStrong).frame(height: 1)
    }
  }
}

/// What was committed or opened, in the chat and in the foot of the Diff tab.
struct NodGitNoteLine: View {
  let note: NodGitNote
  let onOpen: (URL) -> Void

  var body: some View {
    HStack(spacing: 9) {
      Image(systemName: note.kind == .commit ? "checkmark" : "arrow.triangle.pull")
        .font(.system(size: 12))
      switch note.kind {
      case .commit:
        Text(words)
      case .pullRequest:
        Text(note.isDraft ? "Draft pull request created:" : "Pull request created:")
        if let url = note.url.flatMap(URL.init(string:)), SideBrowserAddress.mayOpen(url) {
          Button {
            onOpen(url)
          } label: {
            Text(note.title).underline()
          }
          .buttonStyle(NodLinkButtonStyle())
          .help(url.absoluteString)
        } else {
          Text(note.title)
        }
      }
      Spacer(minLength: 0)
    }
    .lineLimit(1)
    .font(NodTokens.Typography.activity.font)
    .foregroundStyle(NodStyle.secondary)
    .frame(minHeight: 24)
  }

  private var words: AttributedString {
    let files = "\(note.files) file\(note.files == 1 ? "" : "s")"
    var text = AttributedString(
      note.files == 0
        ? "Pushed " : note.isPushed ? "Committed and pushed \(files) to " : "Committed \(files) to "
    )
    var branch = AttributedString(note.branch)
    branch.font = .system(size: 12.5, design: .monospaced)
    text += branch
    text += AttributedString(", " + note.at.formatted(date: .omitted, time: .shortened))
    return text
  }
}

/// The card that is open over the foot of the Diff tab.
struct SideGitCard: View {
  let store: StoreOf<SideDiffFeature>

  var body: some View {
    if let failure = store.git.failure {
      card { SideGitFailureForm(failure: failure, store: store) }
    } else if let form = store.git.commit {
      card { SideCommitForm(form: form, store: store) }
    } else if let form = store.git.pullRequest {
      card { SidePullRequestForm(form: form, store: store) }
    }
  }

  private func card(@ViewBuilder _ content: () -> some View) -> some View {
    VStack(alignment: .leading, spacing: 12, content: content)
      .padding(18)
      .frame(maxWidth: 600, alignment: .leading)
      .background(
        RoundedRectangle(cornerRadius: NodTokens.Radius.card)
          .fill(NodTokens.Palette.surfaceRaised)
      )
      .overlay(
        RoundedRectangle(cornerRadius: NodTokens.Radius.card)
          .stroke(NodTokens.Palette.lineStrong, lineWidth: 1)
      )
      .shadow(color: .black.opacity(0.6), radius: 20, y: 8)
      .accessibilityElement(children: .contain)
  }
}

private struct SideField: View {
  let title: String
  let text: String
  var lines = 1...1
  let onChange: (String) -> Void

  @FocusState private var isFocused: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(title).font(.system(size: 13)).foregroundStyle(NodStyle.secondary)
      TextField(title, text: Binding(get: { text }, set: onChange), axis: .vertical)
        .labelsHidden()
        .textFieldStyle(.plain)
        .font(.system(size: 13))
        .foregroundStyle(NodStyle.ink)
        .lineLimit(lines)
        .focused($isFocused)
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 7).fill(NodStyle.paneBackground))
        .overlay(
          RoundedRectangle(cornerRadius: 7)
            .stroke(
              isFocused ? NodStyle.typing : NodTokens.Palette.lineStrong, lineWidth: 1))
    }
  }
}

private struct SideGitTitle: View {
  let text: String
  var body: some View {
    Text(text).font(.system(size: 15, weight: .semibold)).foregroundStyle(NodStyle.ink)
  }
}

private struct SideCommitForm: View {
  let form: SideGitForms.Commit
  let store: StoreOf<SideDiffFeature>

  private var branch: SideBranch? { store.git.branch }

  var body: some View {
    let count = form.chosen.count
    SideGitTitle(text: "Commit \(count) file\(count == 1 ? "" : "s")")
    SideField(title: "Message", text: form.message, lines: 2...6) {
      store.send(.git(.messageChanged($0)))
    }
    ScrollView {
      VStack(spacing: 0) {
        ForEach(form.files) { file in
          HStack(spacing: 8) {
            Toggle(
              isOn: Binding(
                get: { !form.left.contains(file.path) },
                set: { _ in store.send(.git(.fileTicked(file.path))) })
            ) {
              Text((file.path as NSString).lastPathComponent)
                .font(.system(size: 13, design: .monospaced)).foregroundStyle(NodStyle.body)
                .lineLimit(1).truncationMode(.middle)
            }
            .nodCheckbox()
            .help(file.path)
            Spacer(minLength: 4)
            if !file.isBinary { NodChangeCount(added: file.added, removed: file.removed) }
          }
          .frame(height: 26)
        }
      }
    }
    .scrollBounceBehavior(.basedOnSize)
    .frame(height: min(CGFloat(form.files.count) * 26, 182))
    HStack(spacing: 8) {
      Button("Commit") { store.send(.git(.commitConfirmed(pushes: false))) }
        .buttonStyle(NodButtonStyle(weight: .primary))
        .disabled(!form.canCommit)
      if branch?.hasRemote == true, branch?.name != nil {
        Button("Commit and push") { store.send(.git(.commitConfirmed(pushes: true))) }
          .buttonStyle(NodButtonStyle(weight: .secondary))
          .disabled(!form.canCommit)
      }
      Button("Cancel") { store.send(.git(.closed)) }
        .buttonStyle(NodButtonStyle(weight: .plain))
        .disabled(store.git.work != nil)
      Spacer(minLength: 4)
      Text(
        store.git.work ?? (store.git.isWriting ? "Nod is writing a message" : nil)
          ?? branch?.name.map { "To \($0)" } ?? ""
      )
      .font(.system(size: 13)).foregroundStyle(NodStyle.muted).lineLimit(1)
    }
    .disabled(store.git.work != nil)
  }
}

private struct SidePullRequestForm: View {
  let form: SideGitForms.PullRequest
  let store: StoreOf<SideDiffFeature>

  private var branch: SideBranch { store.git.branch ?? SideBranch() }

  var body: some View {
    SideGitTitle(text: "Create pull request")
    SideField(title: "Title", text: form.request.title) {
      store.send(.git(.titleChanged($0)))
    }
    SideField(title: "Description", text: form.request.body, lines: 3...8) {
      store.send(.git(.bodyChanged($0)))
    }
    Toggle(
      "Start as a draft",
      isOn: Binding(
        get: { form.request.isDraft }, set: { _ in store.send(.git(.draftToggled)) })
    )
    .nodCheckbox()
    if !form.files.isEmpty {
      Toggle(
        "Commit \(form.files.count) changed file\(form.files.count == 1 ? "" : "s") first",
        isOn: Binding(
          get: { form.takesFiles }, set: { _ in store.send(.git(.filesToggled)) })
      )
      .nodCheckbox()
      .help(form.files.map(\.path).joined(separator: "\n"))
    }
    Text(place)
      .font(.system(size: 13)).lineSpacing(4).foregroundStyle(NodStyle.secondary)
      .fixedSize(horizontal: false, vertical: true)
    HStack(spacing: 8) {
      Button("Push and create") { store.send(.git(.createConfirmed)) }
        .buttonStyle(NodButtonStyle(weight: .primary))
        .disabled(!form.canCreate)
      Button("Cancel") { store.send(.git(.closed)) }
        .buttonStyle(NodButtonStyle(weight: .plain))
      Spacer(minLength: 4)
      if let work = store.git.work ?? (store.git.isWriting ? "Nod is writing" : nil) {
        Text(work).font(.system(size: 13)).foregroundStyle(NodStyle.muted)
      }
    }
    .disabled(store.git.work != nil)
  }

  private var place: AttributedString {
    func code(_ text: String) -> AttributedString {
      var code = AttributedString(text)
      code.font = .system(size: 12.5, design: .monospaced)
      code.foregroundColor = NodStyle.ink
      return code
    }
    var text = AttributedString("From ") + code(branch.name ?? "") + AttributedString(" into ")
    text += code(branch.base)
    text += AttributedString(" on \(branch.repository ?? "GitHub").")
    let commits = branch.unpushed + (form.takesFiles && !form.files.isEmpty ? 1 : 0)
    if commits > 0 {
      text += AttributedString(
        " This pushes \(commits) commit\(commits == 1 ? "" : "s") first.")
    } else if !form.hasCommits {
      text += AttributedString(" There is nothing on this branch yet.")
    }
    return text
  }
}

private struct SideGitFailureForm: View {
  let failure: SideGitFailure
  let store: StoreOf<SideDiffFeature>

  @State private var showsWords = false

  var body: some View {
    HStack(spacing: 9) {
      Image(systemName: "exclamationmark.triangle").font(.system(size: 13))
        .foregroundStyle(NodStyle.failed)
      SideGitTitle(text: failure.title)
    }
    Text(failure.message)
      .font(.system(size: 13)).lineSpacing(4).foregroundStyle(NodStyle.body)
      .fixedSize(horizontal: false, vertical: true)
    if !failure.words.isEmpty {
      Button {
        showsWords.toggle()
      } label: {
        HStack(spacing: 7) {
          Image(systemName: "chevron.right").font(.system(size: 9, weight: .medium))
            .rotationEffect(.degrees(showsWords ? 90 : 0))
          Text("What Git said").font(.system(size: 13))
        }
        .foregroundStyle(NodStyle.secondary)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      if showsWords {
        ScrollView {
          Text(failure.words)
            .font(.system(size: 12, design: .monospaced)).foregroundStyle(NodStyle.body)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 140)
      }
    }
    if failure.way == .getChanges, let atWork = store.atWork {
      Text(
        "\(atWork) is working in this folder. Getting their changes moves your open edits aside "
          + "for a moment, so it has to wait until that is done."
      )
      .font(.system(size: 13)).lineSpacing(4).foregroundStyle(NodStyle.secondary)
      .fixedSize(horizontal: false, vertical: true)
    }
    HStack(spacing: 8) {
      if failure.way == .getChanges, store.atWork == nil {
        Button("Get their changes") { store.send(.git(.getChangesTapped)) }
          .buttonStyle(NodButtonStyle(weight: .primary))
      }
      Button("Ask Nod to help") { store.send(.git(.helpTapped)) }
        .buttonStyle(NodButtonStyle(weight: .secondary))
      Button("Close") { store.send(.git(.closed)) }
        .buttonStyle(NodButtonStyle(weight: .plain))
    }
  }
}
