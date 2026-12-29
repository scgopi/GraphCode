import GraphcodeKit
import SwiftUI

/// The new-loop form's agent menu (design 6a), grouped by what opens when the loop does:
/// Chat (Nod, with its engine and model) or Terminal (the CLIs). A backend that can't host
/// the chosen loop type stays listed but greyed, with the missing capability beside it,
/// because "why can't I use Pi for this?" is answered by the row, not by its absence.
struct RunsAsAgentMenu: View {
  @Binding var backend: CLISessionBackendKind
  @Binding var modelTier: ModelTier?
  let loopType: LoopType
  var projectPath: String?
  var nodSettings: NodSettings
  /// Read once by the form rather than here: a Keychain query per redraw of the form
  /// would be a query per keystroke in its text fields.
  var nodSignedIn: Bool

  var body: some View {
    Menu {
      ForEach(
        AgentMenuSection.sections(
          for: loopType, nodEnabled: FeatureRamps.isEnabled(.nod), projectPath: projectPath),
        id: \.surface
      ) { section in
        Section(section.title) {
          ForEach(section.entries, id: \.backend) { entry in
            if entry.backend == .nod {
              nodItems(entry)
            } else {
              Button {
                backend = entry.backend
              } label: {
                Text(entry.label)
                if let note = entry.note { Text(note) }
              }
              .disabled(!entry.isEnabled)
            }
          }
        }
      }
    } label: {
      Text(
        AgentMenuSection.label(
          backend: backend, tier: modelTier, loopType: loopType, nod: nodSettings))
    }
  }

  @ViewBuilder
  private func nodItems(_ entry: AgentMenuSection.Entry) -> some View {
    let start = nodSettings.start(for: loopType)
    Button {
      backend = .nod
    } label: {
      Text(entry.label)
      Text(
        entry.note
          ?? start.engine.displayName + (nodSignedIn ? " ✓" : " · not signed in"))
    }
    .disabled(!entry.isEnabled)
    Menu("Model") {
      Picker("Model", selection: $modelTier) {
        Text("Default · \(start.model.displayName)")
          .tag(ModelTier?.none)
        ForEach(ModelTier.allCases, id: \.self) { tier in
          Text(NodModelCatalog.model(for: tier, engine: start.engine).displayName)
            .tag(ModelTier?.some(tier))
        }
      }
      .pickerStyle(.inline)
    }
    .disabled(!entry.isEnabled)
  }
}

/// The menu's content as plain values, so the grouping and greying are checked without
/// drawing a menu.
struct AgentMenuSection: Equatable {
  struct Entry: Equatable {
    let backend: CLISessionBackendKind
    let isEnabled: Bool
    /// The capability that's missing for this loop type, e.g. "no sub-agents".
    let note: String?

    var label: String { backend.displayName }
  }

  let surface: AgentSurface
  let entries: [Entry]

  var title: String {
    switch surface {
    case .chat: "Chat"
    case .terminal: "Terminal"
    }
  }

  /// The Chat group exists only while Nod's beta ramp is on; an empty group is dropped.
  static func sections(
    for loopType: LoopType, nodEnabled: Bool = true, projectPath: String? = nil
  ) -> [AgentMenuSection] {
    AgentSurface.allCases.compactMap { surface in
      let backends = CLISessionBackendKind.agentsOffered(nodEnabled: nodEnabled)
        .filter { $0.surface == surface }
      guard !backends.isEmpty else { return nil }
      return AgentMenuSection(
        surface: surface,
        entries:
          backends
          .map { backend in
            let refusal = NodAvailability.placeRefusal(of: backend, forProjectAt: projectPath)
            let isEnabled = refusal == nil && backend.canHost(loopType)
            return Entry(
              backend: backend, isEnabled: isEnabled,
              note: isEnabled ? nil : refusal?.note ?? missingNote(backend, loopType))
          })
    }
  }

  static func missingNote(_ backend: CLISessionBackendKind, _ loopType: LoopType) -> String {
    guard backend.isSpiked else { return "not available yet" }
    switch loopType {
    case .goalBased: return "no goal mode"
    case .timeBased: return "no recurrence"
    case .composite: return "no sub-agents"
    case .sketch, .turnBased: return "can't host this type"
    }
  }

  /// "Nod · Sonnet" for Nod, whose model is part of the choice; the CLI's name otherwise.
  static func label(
    backend: CLISessionBackendKind, tier: ModelTier?, loopType: LoopType, nod: NodSettings
  ) -> String {
    guard backend == .nod else { return backend.displayName }
    return "Nod · " + nod.start(for: loopType, tier: tier).model.displayName
  }
}

extension NodStart {
  /// What the loop will run on and why, before it is made.
  func sentence(for loopType: LoopType) -> String {
    let start = "\(engine.title), \(model.displayName)"
    switch reason {
    case .pickedForThisLoop, .keptByAFork, .nobodyChose:
      return String(localized: "Starts with \(start).")
    case .lastPicked:
      return String(localized: "Starts with \(start), as last used.")
    case .chosen:
      let kind = loopType.displayName.lowercased()
      return String(localized: "Starts with \(start), your default for \(kind) loops.")
    case .notOffered(let id):
      let missing = NodModelCatalog.copilotModel(id: id).displayName
      return String(
        localized: "Starts with \(start). Your default, \(missing), is not offered at the moment.")
    case .choiceUnusable(let chosen, let obstacle):
      let why =
        obstacle == .off
        ? String(localized: "is switched off")
        : obstacle == .needsAPerson
          ? String(localized: "works only while you are present")
          : String(localized: "is not signed in")
      return String(localized: "Starts with \(start). \(chosen.title), your default, \(why).")
    case .lastPickUnusable(let last, let obstacle):
      switch obstacle {
      case .off:
        return String(
          localized: "Starts with \(start). \(last.title), which you used last, is switched off.")
      case .signedOut:
        return String(
          localized: "Starts with \(start). \(last.title), which you used last, is not signed in.")
      case .needsAPerson:
        return String(
          localized:
            "Starts with \(start). \(last.title), which you used last, works only while you are present."
        )
      case .modelGone:
        return String(
          localized:
            "Starts with \(start). The model you used last is not offered at the moment.")
      }
    }
  }
}
