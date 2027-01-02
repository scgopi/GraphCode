import AppKit
import SwiftUI

/// The words the notice and Settings share, so the two cannot come to say different things.
enum UsageCountsText {
  static let fields: [(name: String, meaning: String)] = [
    ("v", "GraphCode's version"),
    ("os", "macOS and its major version"),
    ("channel", "stable or beta"),
    ("firstThisWeek", "whether this is the first report this week"),
    ("firstThisMonth", "whether this is the first report this month"),
    ("created", "how many loops were created with each agent"),
  ]

  static let never =
    "Never read for this, and never sent: prompts, transcripts, agent output, code, loop titles, goals, file or "
    + "project paths, repository or branch names, usernames, emails, computer names, IP "
    + "addresses, or any ID for you, this Mac or this install. The server does not look at or "
    + "keep the address a report comes from."
}

struct UsageFieldList: View {
  var body: some View {
    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 5) {
      ForEach(UsageCountsText.fields, id: \.name) { field in
        GridRow {
          Text(field.name).font(.system(.caption, design: .monospaced))
          Text(field.meaning).font(.caption).foregroundStyle(.secondary)
        }
      }
    }
  }
}

/// Nothing is counted or sent before one of its two buttons is pressed.
struct UsageNoticeView: View {
  let onAnswer: (Bool) -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text("GraphCode counts installs, not people")
        .font(.title2.weight(.semibold))
      Text(
        "Once a day, GraphCode sends a small anonymous report, so we can see how many installs "
          + "are in use and which agents they run. It is system metadata only, never your "
          + "content. This is all of it:"
      )
      .fixedSize(horizontal: false, vertical: true)
      UsageFieldList()
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
      Text(UsageCountsText.never)
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
      Text("You can turn this off now, or at any time in Settings › General › Usage counts.")
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      HStack {
        Link("Read more", destination: UsageCountsModel.publicPage)
          .font(.callout)
        Spacer()
        Button("Turn Off") { onAnswer(false) }
        Button("Keep On") { onAnswer(true) }
          .keyboardShortcut(.defaultAction)
      }
      .padding(.top, 4)
    }
    .padding(24)
    .frame(width: 500)
    .interactiveDismissDisabled()
  }
}

/// Waits for the first-launch tour: one window shows one sheet at a time.
struct UsageNoticeHost: ViewModifier {
  let isTourShowing: Bool
  private var model: UsageCountsModel { .shared }

  func body(content: Content) -> some View {
    content
      .sheet(
        isPresented: Binding(get: { model.needsNotice && !isTourShowing }, set: { _ in })
      ) {
        UsageNoticeView { model.answer(isOn: $0) }
      }
      .onReceive(
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
      ) { _ in model.reload() }
  }
}

struct UsageCountsSettingsSection: View {
  let model: UsageCountsModel

  var body: some View {
    Section {
      Toggle(
        "Send anonymous usage counts once a day",
        isOn: Binding(get: { model.isOn }, set: { model.answer(isOn: $0) })
      )
      .disabled(model.block != nil)
      if let blocked { Text(blocked).font(.caption).foregroundStyle(.secondary) }
      UsageFieldList()
      DisclosureGroup("The next report, exactly as it would be sent") {
        Text(model.previewJSON)
          .font(.system(.caption, design: .monospaced))
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      .font(.caption)
    } header: {
      Text("Usage counts")
    } footer: {
      VStack(alignment: .leading, spacing: 6) {
        Text(
          "System metadata only, never your content. " + UsageCountsText.never
            + " Turning this off stops the reports in every workspace and deletes what was "
            + "counted but not sent."
        )
        Link("Read more", destination: UsageCountsModel.publicPage)
      }
      .font(.caption2)
      .foregroundStyle(.secondary)
    }
  }

  private var blocked: String? {
    switch model.block {
    case .environment(let name): "Turned off by the environment variable \(name)."
    case .debugBuild: "Debug builds never send anything."
    case .testRun: "Test runs never send anything."
    case nil: nil
    }
  }
}
