import GraphcodeKit
import SwiftUI

/// Settings › Agents › Nod (design 7a): engine and models, permissions, the shell
/// allowlist, the spend cap and MCP servers, all bound to `GraphcodeSettings.nod`. The
/// runtime reads the same file, so what this pane says is what Nod does.
struct NodSettingsPane: View {
  @Binding var settings: NodSettings
  @Bindable var setup: NodSetupModel
  var mcpServers: [NodMCPServer]
  var readInstructions: @Sendable () async -> [NodInstructionFile] = NodInstructionFile.all

  @State private var newPattern = ""
  @State private var showsSetup = false

  var body: some View {
    Form {
      engineSection
      modelsSection
      NodInstructionsSection(settings: $settings, read: readInstructions)
      permissionsSection
      allowlistSection
      spendSection
      mcpSection
    }
    .formStyle(.grouped)
    .task { await setup.checkPrograms() }
    .sheet(isPresented: $showsSetup) {
      NodSetupView(model: setup) { showsSetup = false }
        .preferredColorScheme(.dark)
    }
  }

  private var engineSection: some View {
    Section {
      ForEach(NodEngine.offered, id: \.self) { engine in
        HStack(spacing: 10) {
          Image(systemName: settings.engine == engine ? "largecircle.fill.circle" : "circle")
            .foregroundStyle(settings.engine == engine ? NodStyle.action : .secondary)
          VStack(alignment: .leading, spacing: 1) {
            Text(engine.displayName)
            Text(
              (engine == .codex ? setup.chatGPTAccount?.email : nil)
                ?? NodModelCatalog.familySummary(for: engine)
            )
            .font(.caption)
            .foregroundStyle(.secondary)
          }
          Spacer()
          if setup.isSignedIn(engine) {
            Text("signed in").font(.caption).foregroundStyle(NodStyle.met)
            if engine == .codex {
              Button("Sign out") { Task { await setup.signOutOfChatGPT() } }
            } else if !engine.isInstalledProgram {
              Button("Sign out") { setup.signOut(engine) }
            }
          } else {
            Text(stateWords(engine))
              .font(.caption).foregroundStyle(.secondary)
            Button(engine.isInstalledProgram ? "Set up…" : "Sign in…") {
              setup.beginSetup()
              settings.switchEngine(to: engine)
              showsSetup = true
            }
          }
        }
        .contentShape(Rectangle())
        .onTapGesture { settings.switchEngine(to: engine) }
      }
    } header: {
      Text("Engine & models")
    } footer: {
      Text(settings.whatNewLoopsUse)
        .font(.caption2)
        .foregroundStyle(.secondary)
    }
  }

  private func stateWords(_ engine: NodEngine) -> String {
    switch setup.programs[engine] {
    case .notInstalled: return "not installed"
    case .tooOld, .tooNew, .unusable: return "cannot be used"
    default: return "not signed in"
    }
  }

  private var judgesGoals: Bool { !settings.engine.answersOnlyInChats }

  private var modelsSection: some View {
    Section {
      ForEach(LoopType.allCases, id: \.self) { loopType in
        Picker(loopType.displayName, selection: startBinding(for: loopType)) {
          ForEach(
            NodSavedStartOption.all(for: loopType, in: settings.offering(loopType)), id: \.start
          ) {
            Text($0.title).tag($0.start)
          }
        }
      }
      if settings.engine.runsWithNobodyThere {
        Picker("Composite children", selection: $settings.compositeChildModel) {
          modelOptions(
            stored: settings.compositeChildModel,
            otherwise: settings.wordsWithoutChoice(for: .goalBased, isCompositeChild: true))
        }
      }
      if judgesGoals {
        Picker("Goal evaluator", selection: $settings.goalEvaluatorModel) {
          modelOptions(
            stored: settings.goalEvaluatorModel,
            otherwise: settings.recommendedGoalEvaluatorModel.map {
              String(localized: "Not chosen: \($0.displayName)")
            } ?? String(localized: "Not chosen: same as the chat"))
        }
      }
    } header: {
      Text("Default model per loop type")
    } footer: {
      Text(
        "Each provider keeps its own models. A model picked in the new-loop menu wins."
          + (!judgesGoals
            ? " Antigravity checks no goals: its goal loops end with graphcode node done or "
              + "their check command."
            : " The goal evaluator checks each clause of a goal every time Nod tries to stop, so "
              + "a fast model is usually enough.")
      )
      .font(.caption2)
      .foregroundStyle(.secondary)
      if let pick = settings.lastPicked {
        Text("Last used: \(pick.engine.title), \(NodModelCatalog.model(of: pick).displayName).")
          .font(.caption2)
          .foregroundStyle(.secondary)
      }
    }
  }

  @ViewBuilder
  private func modelOptions(stored: String?, otherwise: String) -> some View {
    let models = NodModelCatalog.models(for: settings.engine)
    Text(otherwise).tag(String?.none)
    ForEach(models) { model in
      Text(model.displayName).tag(String?.some(model.id))
    }
    if let stored, !models.contains(where: { $0.id == stored }) {
      Text(
        "\(NodModelCatalog.copilotModel(id: stored).displayName), not offered at the moment"
      )
      .tag(String?.some(stored))
    }
  }

  private var permissionsSection: some View {
    Section {
      LabeledContent("Read files & search") { Text("Always").foregroundStyle(.secondary) }
      Picker("Edit files in the loop's worktree", selection: $settings.editsInWorktree) {
        ForEach(NodSettings.EditPolicy.allCases, id: \.self) { Text($0.displayName).tag($0) }
      }
      Picker("Edit outside the worktree", selection: $settings.editsOutsideWorktree) {
        askOptions
      }
      Picker("Shell commands", selection: $settings.shell) { askOptions }
      Picker("Message other loops", selection: $settings.messagesOtherLoops) {
        ForEach(NodSettings.MessagePolicy.allCases, id: \.self) { Text($0.displayName).tag($0) }
      }
      Picker("Network", selection: $settings.network) { askOptions }
    } header: {
      Text("Permissions")
    } footer: {
      Text(settings.editsInWorktree.explanation)
        .font(.caption2)
        .foregroundStyle(.secondary)
    }
  }

  @ViewBuilder private var askOptions: some View {
    ForEach(NodSettings.Ask.allCases, id: \.self) { Text($0.displayName).tag($0) }
  }

  private var allowlistSection: some View {
    Section {
      ForEach(settings.shellAllowlist, id: \.self) { allowed($0) }
      ForEach(settings.projectAllowlists.keys.sorted(), id: \.self) { project in
        ForEach(settings.projectAllowlists[project] ?? [], id: \.self) {
          allowed($0, project: project)
        }
      }
      HStack {
        TextField("Add a pattern, e.g. npm test *", text: $newPattern)
          .font(.system(.body, design: .monospaced))
          .onSubmit(addPattern)
        Button("Add", action: addPattern)
          .disabled(newPattern.trimmingCharacters(in: .whitespaces).isEmpty)
      }
    } header: {
      Text("Shell allowlist")
    } footer: {
      Text(
        "With Claude on Ask, commands matching a pattern run without asking, also in a chat "
          + "that has to stay on Ask although Auto is chosen. The list does not count in "
          + "Claude's Auto, nor with Copilot, Codex and Antigravity. There you allow a command "
          + "when it asks, once or for that chat. A * never covers a private place, a file "
          + "being written or a second command. Unattended types (Timed, and Composite "
          + "children) can't stop to ask. A command they'd have to ask about fails the run and "
          + "shows up on the card. It never waits silently."
      )
      .font(.caption2)
      .foregroundStyle(.secondary)
    }
  }

  private func allowed(_ pattern: String, project: String? = nil) -> some View {
    NodAllowedRow(pattern: pattern, project: project) {
      settings.removeAllowlistPattern(pattern, project: project)
    }
  }

  private var spendSection: some View {
    Section {
      LabeledContent("Cap per run") {
        HStack(spacing: 4) {
          Text("$")
          TextField(
            "", value: spendBinding, format: .number.precision(.fractionLength(2))
          )
          .frame(width: 70)
          .multilineTextAlignment(.trailing)
        }
      }
      if NodEngine.offered.contains(where: \.isInstalledProgram) {
        LabeledContent("Token limit per run") {
          TextField("", value: tokenBinding, format: .number)
            .frame(width: 100)
            .multilineTextAlignment(.trailing)
        }
      }
    } header: {
      Text("Spend cap")
    } footer: {
      Text(
        "Applies to Timed loops and Composite children; 0 is no cap. A loop that reaches it "
          + "stops and says so on its card. Copilot reports premium requests instead of "
          + "dollars and is capped by its plan."
          + (NodEngine.offered.contains(where: \.isInstalledProgram)
            ? " Your own programs report tokens only: their limit counts in every chat." : "")
      )
      .font(.caption2)
      .foregroundStyle(.secondary)
    }
  }

  private var mcpSection: some View {
    Section {
      ForEach(mcpServers) { server in
        HStack {
          VStack(alignment: .leading, spacing: 1) {
            Text(server.name)
            Text(Self.mcpDetail(server))
              .font(.caption)
              .foregroundStyle(.secondary)
          }
          Spacer()
          switch server.source {
          case .builtIn:
            Text("always on").font(.caption).foregroundStyle(.secondary)
          case .project:
            if server.needsSignIn {
              Text("needs sign-in").font(.caption).foregroundStyle(NodStyle.attentionInk)
              Button("Connect") {}
                .disabled(true)
                .help("Nod runs the server's sign-in the first time it starts in that project.")
            }
            Toggle("", isOn: mcpBinding(server.name))
              .labelsHidden()
              .toggleStyle(.switch)
              .tint(NodStyle.muted)
              .controlSize(.small)
          }
        }
      }
    } header: {
      Text("MCP servers")
    } footer: {
      Text(
        "The graphcode server is how Nod sees the graph. It's read-only plus ask and handoff, "
          + "both gated by the permissions above."
      )
      .font(.caption2)
      .foregroundStyle(.secondary)
    }
  }

  static func mcpDetail(_ server: NodMCPServer) -> String {
    switch server.source {
    case .builtIn: return "built in · siblings, edges, mailroom"
    case .project(let name): return "from .mcp.json · \(name)"
    }
  }

  private func addPattern() {
    if settings.addAllowlistPattern(newPattern) { newPattern = "" }
  }

  private func startBinding(for loopType: LoopType) -> Binding<NodPick?> {
    Binding(
      get: { settings.offering(loopType).saved(for: loopType) },
      set: { settings.setSaved($0, for: loopType) })
  }

  private var spendBinding: Binding<Double> {
    Binding(get: { settings.spendCapUSD }, set: { settings.setSpendCap($0) })
  }

  private var tokenBinding: Binding<Int> {
    Binding(get: { settings.tokenCap }, set: { settings.setTokenCap($0) })
  }

  private func mcpBinding(_ name: String) -> Binding<Bool> {
    Binding(
      get: { !settings.disabledMCPServers.contains(name) },
      set: { isOn in
        settings.disabledMCPServers.removeAll { $0 == name }
        if !isOn { settings.disabledMCPServers.append(name) }
      })
  }
}

/// One line in the menu of a loop type: a model of the selected engine, or what "Use for new
/// chats" saved, which can be another engine's and has a level.
struct NodSavedStartOption: Equatable {
  var start: NodPick?
  var title: String

  static func all(for loopType: LoopType, in settings: NodSettings) -> [Self] {
    let models = NodModelCatalog.models(for: settings.engine)
    var options = [Self(start: nil, title: settings.wordsWithoutChoice(for: loopType))]
    options += models.map {
      Self(start: NodPick(engine: settings.engine, model: $0.id), title: $0.displayName)
    }
    if let saved = settings.saved(for: loopType), !options.contains(where: { $0.start == saved }) {
      options.append(Self(start: saved, title: title(of: saved, in: settings)))
    }
    return options
  }

  private static func title(of saved: NodPick, in settings: NodSettings) -> String {
    let id = saved.model ?? ""
    let model = NodModelCatalog.model(id: id, engine: saved.engine)
    var words = (model ?? NodModelCatalog.copilotModel(id: id)).displayName
    if saved.engine != settings.engine { words = "\(saved.engine.title), \(words)" }
    if let level = saved.level { words += ", \(level.title)" }
    if let context = saved.context { words += ", \(context.title)" }
    return model == nil ? "\(words), not offered at the moment" : words
  }
}

extension NodSettings {
  /// The settings whose engine's models a loop of this type can start on.
  func offering(_ loopType: LoopType) -> NodSettings {
    loopType == .timeBased ? withNobodyThere : self
  }

  var whatNewLoopsUse: String {
    let kept = " Existing loops keep the engine they started on."
    let attended = start(for: .goalBased).engine
    let alone = start(for: .goalBased, isCompositeChild: true).engine
    let whenAlone =
      " Timed loops and composite children run without you, so they use \(alone.displayName)."
    return "New loops use the model chosen for them below, then the one used last, then the "
      + "selected engine." + (alone == attended ? "" : whenAlone) + kept
  }

  /// What starts a loop of this type while nothing is chosen for it.
  func wordsWithoutChoice(for loopType: LoopType, isCompositeChild: Bool = false) -> String {
    var settings = self
    if isCompositeChild {
      settings.compositeChildModel = nil
    } else {
      settings.setSaved(nil, for: loopType)
    }
    let start = settings.start(for: loopType, isCompositeChild: isCompositeChild)
    guard start.reason == .lastPicked else {
      return String(localized: "Not chosen: \(start.model.displayName)")
    }
    return String(localized: "Last used")
  }
}

extension NodSettings.Ask {
  var displayName: String {
    switch self {
    case .always: "Always"
    case .ask: "Ask"
    case .never: "Never"
    }
  }
}

extension NodSettings.EditPolicy {
  var displayName: String {
    switch self {
    case .reviewHunks: "Review hunks"
    case .auto: "Auto"
    }
  }

  var explanation: String {
    switch self {
    case .reviewHunks:
      "Edits are staged, not written. A hunk lands in the loop's worktree only when you "
        + "accept it."
    case .auto:
      "Edits arrive already accepted and stay reviewable until the turn ends. Copilot asks "
        + "nothing while its permissions in Settings › Agents › Copilot CLI are on YOLO, and a "
        + "command can then write outside the worktree too. Otherwise, or with commands or the "
        + "network on Never, Copilot decides itself when to ask you, as Claude, Codex and "
        + "Antigravity do. All of them stay on Ask unless messages to other loops are set to "
        + "Send. Claude's checks usually cost nothing extra. Where Anthropic's server can't make "
        + "them, Sonnet does, which costs a little extra on your key. In Claude's Auto, Network "
        + "on Never stops commands such as curl, git push or npm install. A program that uses "
        + "the network by itself is left to Claude's check."
    }
  }
}

extension NodSettings.MessagePolicy {
  var displayName: String {
    switch self {
    case .draftForMe: "Draft for me"
    case .send: "Send"
    case .never: "Never"
    }
  }
}
