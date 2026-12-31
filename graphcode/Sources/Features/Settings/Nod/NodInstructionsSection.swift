import AppKit
import GraphcodeKit
import SwiftUI

/// What `graphcode-nod --instructions` says about one of the person's files. Its rules for what
/// may be sent are not repeated here.
struct NodInstructionFile: Decodable, Equatable, Sendable {
  struct Problem: Decodable, Equatable, Sendable {
    var path: String
    var problem: String
  }

  var source: String
  var path: String
  var isThere: Bool
  var problems: [Problem]
  var note: String?
  /// A folder whose files Copilot takes along with this one.
  var others: String?

  static func all() async -> [Self] {
    guard let program = NodRuntimeLocator.binaryURL(),
      let data = await NodModelDiscovery.output(
        of: program, ["--instructions"], limit: .seconds(10))
    else { return [] }
    return parse(data)
  }

  static func parse(_ data: Data) -> [Self] {
    struct Answer: Decodable { var instructions: [NodInstructionFile] }
    return (try? JSONDecoder().decode(Answer.self, from: data))?.instructions ?? []
  }

  static func short(_ path: String, home: String = NSHomeDirectory()) -> String {
    path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
  }

  /// The quiet lines under the name: what is wrong, for this file or one it brings in.
  var notes: [String] {
    guard isThere else { return ["File not found"] }
    let problems = problems.map {
      $0.path == path ? $0.problem : "\(Self.short($0.path)): \($0.problem)"
    }
    let others = others.map { ["With Copilot, also the files in \(Self.short($0))."] } ?? []
    return problems + others + (note.map { [$0] } ?? [])
  }
}

/// Settings › Agents › Nod › Instructions: which files go along with every chat.
struct NodInstructionsSection: View {
  @Binding var settings: NodSettings
  var read: @Sendable () async -> [NodInstructionFile]

  @State private var files: [NodInstructionFile] = []

  static let sentence =
    "These files are sent to the chat's provider with each request."
  static let footer =
    "Changes apply the next time a chat starts. If you switch off a file that a Codex chat "
    + "already uses, that chat starts a fresh conversation from what was said. Loops on another "
    + "machine use the files there."

  var body: some View {
    Section {
      ForEach(Self.shown(files), id: \.self) { source in
        row(source, files.first { $0.source == source.rawValue })
      }
    } header: {
      VStack(alignment: .leading, spacing: 2) {
        Text("Instructions")
        Text(Self.sentence)
          .font(.caption2)
          .foregroundStyle(.secondary)
      }
    } footer: {
      Text(Self.footer)
        .font(.caption2)
        .foregroundStyle(.secondary)
    }
    // Which of them fit depends on those before them.
    .task(id: settings.instructions) {
      let found = await read()
      if !Task.isCancelled { files = found }
    }
  }

  /// Those of one provider only where the person has one.
  static func shown(_ files: [NodInstructionFile]) -> [NodInstructionSource] {
    NodInstructionSource.allCases.filter { source in
      source.onlyWith == nil
        || files.contains { $0.source == source.rawValue && $0.isThere }
    }
  }

  private func row(_ source: NodInstructionSource, _ file: NodInstructionFile?) -> some View {
    HStack {
      VStack(alignment: .leading, spacing: 1) {
        Text(source.title)
        if let file {
          path(file)
          if let engine = source.onlyWith { note("Only in \(engine.title) chats") }
          ForEach(file.notes, id: \.self) { note($0) }
        } else if source == .project {
          note("CLAUDE.md, AGENTS.md and rules in the project's folder and those above it")
        }
      }
      Spacer()
      Toggle(source.title, isOn: isOn(source))
        .labelsHidden()
        .toggleStyle(.switch)
        .tint(NodStyle.muted)
        .controlSize(.small)
    }
  }

  @ViewBuilder
  private func path(_ file: NodInstructionFile) -> some View {
    let short = NodInstructionFile.short(file.path)
    if file.isThere {
      Button(short) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: file.path)])
      }
      .buttonStyle(.plain)
      .font(.caption)
      .foregroundStyle(.secondary)
      .modifier(NodBareWords())
      .help("Show in Finder")
    } else {
      note(short)
    }
  }

  private func note(_ words: String) -> some View {
    Text(words)
      .font(.caption)
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
  }

  private func isOn(_ source: NodInstructionSource) -> Binding<Bool> {
    Binding(get: { settings.loads(source) }, set: { settings.setLoads(source, $0) })
  }
}

extension NodInstructionSource {
  var title: String {
    switch self {
    case .graphcode: "GraphCode"
    case .claude: "Claude Code"
    case .copilot: "GitHub Copilot"
    case .codex: "Codex"
    case .gemini: "Gemini"
    case .project: "Each project's own"
    }
  }
}
