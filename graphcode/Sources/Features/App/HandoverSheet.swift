import ComposableArchitecture
import GraphcodeKit
import SwiftUI

struct HandoverMenuItems: View {
  let store: StoreOf<AppFeature>
  let path: String
  var isInHostList = false

  var body: some View {
    if store.handover.underWay[path] != nil || store.handover.unseen[path] != nil {
      Button("Show Handover…") { store.send(.handover(.progressTapped(path))) }
    } else if let chore = store.state.chore(on: path)?.chore {
      Button(chore.purpose == .update ? "Show Update…" : "Show Removal…") {
        store.send(.handover(.progressTapped(path)))
      }
    }
    if store.state.mayHandOver(path) {
      Button("Hand Over to Its Host…") { store.send(.handover(.handOverTapped(path))) }
    }
    if store.state.mayTakeBack(path) {
      Button("Take Back to This Mac…") { store.send(.handover(.takeBackTapped(path))) }
    }
    if store.state.mayRemoveFromHost(path) {
      Button("Remove GraphCode’s Daemon from This Host…") {
        store.send(.handover(.removeTapped(path)))
      }
    } else if isInHostList, let obstacle = store.state.removalObstacle(path) {
      Button("Remove GraphCode’s Daemon from This Host…") {}.disabled(true)
      Text(obstacle)
    }
    if store.state.versionsToUpdate(path) != nil {
      Button("Update GraphCode on This Host…") { store.send(.handover(.updateTapped(path))) }
    }
  }
}

/// On a project's sidebar row while it changes hands, and after that ended unseen otherwise
/// than a person wanted.
struct HandoverMark: View {
  let progress: HandoverProgress?
  let unseen: HandoverProgress?
  var chore: HandoverState.Chore?
  var callOff: HandoverState.CallOff?
  let onTap: () -> Void

  private var isQuiet: Bool {
    progress != nil || (unseen == nil && chore?.isRunning == true)
  }

  var words: String? {
    if let progress {
      if progress.isUndoing { return "Undoing…" }
      if progress.mayCancel, callOff == .asked || callOff == .unanswered { return "Calling off…" }
      return progress.direction == .toHost ? "Handing over…" : "Taking back…"
    }
    if let unseen {
      if unseen.outcome == .finished { return "Not called off" }
      return unseen.direction == .toHost ? "Not handed over" : "Not taken back"
    }
    return chore.map {
      switch ($0.purpose, $0.isRunning) {
      case (.update, true): "Updating…"
      case (.update, false): "Not updated"
      case (_, true): "Removing…"
      case (_, false): "Not removed"
      }
    }
  }

  var body: some View {
    if let words {
      Button(words, action: onTap)
        .buttonStyle(.plain)
        .font(.caption2.weight(.semibold))
        .foregroundStyle(isQuiet ? .secondary : Color.orange)
        .help("Show how far it is")
    }
  }
}

struct HandoverSheetHost: ViewModifier {
  let store: StoreOf<AppFeature>
  var isInForm = false

  private var isShownHere: Bool {
    store.projects.contains(where: \.showingNewNodeForm) == isInForm
  }

  func body(content: Content) -> some View {
    content.sheet(
      item: Binding(
        get: { isShownHere ? store.handover.sheet : nil },
        set: { if $0 == nil, isShownHere { store.send(.handover(.closed)) } })
    ) { sheet in
      HandoverSheet(sheet: sheet, callOff: store.handover.callOffs[sheet.path]) {
        store.send(.handover($0))
      }
    }
  }
}

struct HandoverSheet: View {
  let sheet: HandoverState.Sheet
  var callOff: HandoverState.CallOff?
  let send: (HandoverState.Action) -> Void

  private var remote: RemoteProjectLocation? {
    RemoteProjectLocation.parse(projectPath: sheet.path)
  }
  private var host: String { remote?.host ?? sheet.path }
  private var project: String {
    remote.map { ($0.remotePath as NSString).lastPathComponent } ?? sheet.path
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      VStack(alignment: .leading, spacing: 3) {
        Text(title).font(.system(size: 16, weight: .semibold)).foregroundStyle(.white)
        Text(subtitle).font(.system(size: 12)).foregroundStyle(.white.opacity(0.5))
      }
      content
      if let note = sheet.note { warning(note) }
      footer
    }
    .padding(.horizontal, 22)
    .padding(.vertical, 20)
    .frame(width: 460, alignment: .leading)
    .background(Theme.sheet)
    .environment(\.colorScheme, .dark)
  }

  private var title: String {
    switch sheet.purpose {
    case .handOver: "Hand Over to Its Host"
    case .takeBack: "Take Back to This Mac"
    case .remove: "Remove GraphCode’s Daemon from This Host"
    case .update: "Update GraphCode on This Host"
    }
  }

  private var isChore: Bool { sheet.purpose == .remove || sheet.purpose == .update }
  private var subtitle: String { isChore ? host : "\(project) on \(host)" }

  @ViewBuilder
  private var content: some View {
    switch sheet.stage {
    case .asking:
      line("Asking \(host) whether it can take the project…")
    case .confirm(let offer):
      confirmation(offer)
    case .running(let progress):
      if isChore {
        line(
          sheet.purpose == .remove
            ? "Stopping GraphCode on \(host) and removing it. This can take a few minutes."
            : "Copying GraphCode to \(host) and starting it there. This can take many minutes.")
        line("You can close this. It goes on, and the sidebar shows how it ends.", isQuiet: true)
      } else {
        running(progress)
      }
    case .over(.finished):
      line(finished)
    case .over(.undone(let reason)):
      line(
        sheet.purpose == .handOver
          ? "The project still runs from this Mac, as before."
          : "The project still runs on \(host), as before.")
      warning(reason)
    case .failed(let reason):
      warning(reason)
    }
  }

  private var finished: String {
    switch sheet.purpose {
    case .handOver:
      "\(host) runs the project now. Its loops go on while this Mac sleeps or is away."
    case .takeBack: "This Mac runs the project again."
    case .remove: "GraphCode’s daemon is gone from \(host)."
    case .update: "\(host) runs GraphCode \(sheet.versions?.mac ?? "of this Mac") now."
    }
  }

  @ViewBuilder
  private func confirmation(_ offer: HandoverOffer?) -> some View {
    switch sheet.purpose {
    case .handOver:
      line(
        "GraphCode on \(host) will run this project. Its loops keep their sessions, and go on "
          + "while this Mac sleeps or is away. You can take the project back whenever \(host) can "
          + "be reached.")
      if let others = offer?.otherProjects, !others.isEmpty {
        VStack(alignment: .leading, spacing: 4) {
          line("This Mac’s settings will also apply to the projects \(host) already runs:")
          ForEach(others, id: \.self) { other in
            Text(RemoteProjectLocation.parse(projectPath: other)?.remotePath ?? other)
              .font(.system(size: 11.5, design: .monospaced))
              .foregroundStyle(.white.opacity(0.75))
              .lineLimit(1)
              .truncationMode(.middle)
          }
        }
      }
      ForEach(offer?.warnings ?? [], id: \.self) { warning($0) }
      if let obstacle = offer?.obstacle { warning("This cannot be done now: \(obstacle)") }
    case .takeBack:
      line(
        "This Mac will run the project again. Its loops keep their sessions, and need this Mac "
          + "to be awake and connected from then on.")
    case .remove:
      line(
        "No project runs there any more. Removing GraphCode’s daemon stops it and deletes what it "
          + "installed. Your projects’ files stay. A later handover sets it up again.")
    case .update:
      if let versions = sheet.versions {
        line("\(host) runs GraphCode \(versions.host). This Mac has \(versions.mac).")
      }
      line(
        "GraphCode’s daemon on \(host) is replaced. Its loops keep their sessions. If the new "
          + "version does not start there, the host goes back to the one it has.")
    }
  }

  private func running(_ progress: HandoverProgress?) -> some View {
    VStack(alignment: .leading, spacing: 9) {
      ForEach(HandoverProgress.Phase.allCases, id: \.self) { phase in
        let standing = Standing(phase, in: progress)
        HStack(spacing: 9) {
          Image(systemName: standing.glyph)
            .font(.system(size: 12))
            .foregroundStyle(standing == .now ? Theme.paneFocusTint : .white.opacity(0.45))
            .frame(width: 16)
          Text(Self.words(phase, sheet.purpose))
            .font(.system(size: 12.5, weight: standing == .now ? .semibold : .regular))
            .foregroundStyle(.white.opacity(standing == .later ? 0.4 : 0.88))
        }
      }
      if let progress {
        line(Self.explanation(progress, callOff, sheet.purpose))
        if let trouble = progress.trouble {
          warning("\(trouble) It is tried again by itself.")
        }
      }
      line(Self.outlook(progress, callOff), isQuiet: true)
    }
  }

  static func mayCallOff(_ progress: HandoverProgress?, _ callOff: HandoverState.CallOff?) -> Bool {
    progress?.mayCancel == true && progress?.isUndoing == false && callOff != .asked
  }

  static func explanation(
    _ progress: HandoverProgress, _ callOff: HandoverState.CallOff?,
    _ purpose: HandoverState.Sheet.Purpose
  ) -> String {
    guard callOff == .asked || callOff == .unanswered, progress.mayCancel, !progress.isUndoing
    else { return progress.explanation }
    return "It is called off as soon as this step ends: “\(words(progress.phase, purpose))”. That "
      + "can take many minutes."
  }

  static func outlook(_ progress: HandoverProgress?, _ callOff: HandoverState.CallOff?) -> String {
    if progress?.isUndoing == true {
      return "It is being undone. The project goes back to where it was."
    }
    guard progress?.mayCancel == false else {
      return callOff == .asked || callOff == .unanswered
        ? "You can close this. The project’s row shows when it is undone."
        : "You can close this. It goes on, and the project’s row shows how far it is."
    }
    return callOff == nil
      ? "It can’t be called off any more, because the switch has happened."
      : "It was too late to call it off, because the switch has happened. It goes on to its end."
  }

  private enum Standing {
    case done, now, later

    init(_ phase: HandoverProgress.Phase, in progress: HandoverProgress?) {
      let all = HandoverProgress.Phase.allCases
      guard let progress, let now = all.firstIndex(of: progress.phase),
        let this = all.firstIndex(of: phase)
      else {
        self = .later
        return
      }
      self = this < now ? .done : this == now ? .now : .later
    }

    var glyph: String {
      switch self {
      case .done: "checkmark.circle.fill"
      case .now: "circle.inset.filled"
      case .later: "circle"
      }
    }
  }

  static func words(_ phase: HandoverProgress.Phase, _ purpose: HandoverState.Sheet.Purpose)
    -> String
  {
    switch phase {
    case .check: "Check both sides"
    case .prepare: purpose == .handOver ? "Prepare the host" : "Prepare this Mac"
    case .pause: "Pause changes for a moment"
    case .copy: "Copy and compare"
    case .switchOwner: "Switch"
    case .start: "Start"
    }
  }

  private func line(_ text: String, isQuiet: Bool = false) -> some View {
    Text(text)
      .font(.system(size: isQuiet ? 11 : 12.5))
      .foregroundStyle(.white.opacity(isQuiet ? 0.5 : 0.82))
      .fixedSize(horizontal: false, vertical: true)
  }

  private func warning(_ text: String) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 8) {
      Image(systemName: "exclamationmark.triangle.fill")
        .font(.system(size: 11))
        .foregroundStyle(.orange)
      line(text)
    }
  }

  @ViewBuilder
  private var footer: some View {
    HStack(spacing: 10) {
      Spacer()
      switch sheet.stage {
      case .confirm(let offer):
        Button("Cancel") { send(.closed) }.keyboardShortcut(.cancelAction)
        Button(confirmLabel, role: sheet.purpose == .remove ? .destructive : nil) {
          send(.confirmed)
        }
        .keyboardShortcut(sheet.purpose == .remove ? nil : .defaultAction)
        .disabled(offer?.obstacle != nil)
      case .asking:
        Button("Cancel") { send(.closed) }.keyboardShortcut(.cancelAction)
      case .running(let progress):
        if !isChore {
          Button(sheet.purpose == .handOver ? "Call Off Handover" : "Call Off") {
            send(.cancelTapped)
          }
          .disabled(!Self.mayCallOff(progress, callOff))
        }
        Button("Close") { send(.closed) }.keyboardShortcut(.cancelAction)
      case .over, .failed:
        Button("Close") { send(.closed) }.keyboardShortcut(.defaultAction)
      }
    }
  }

  private var confirmLabel: String {
    switch sheet.purpose {
    case .handOver: "Hand Over"
    case .takeBack: "Take Back"
    case .remove: "Remove"
    case .update: "Update"
    }
  }
}
