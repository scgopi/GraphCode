import ComposableArchitecture
import GraphcodeKit
import SwiftUI
import UniformTypeIdentifiers

/// A plan to approve or change: steps can be rewritten, removed, added and dragged. What a
/// person wrote is marked as theirs, so Nod keeps it.
struct NodPlanCard: View {
  let proposed: NodEvent.PlanProposed
  let store: StoreOf<NodChatFeature>
  let isActive: Bool
  /// Whether this chat's plan can become loops of its own.
  let canRunAsLoops: Bool

  @State private var editing: String?
  @State private var text = ""
  @State private var hovered: String?
  @State private var dragged: String?
  @State private var isAdding = false

  private var plan: NodEditablePlan {
    store.planEdits[proposed.planID] ?? NodEditablePlan(proposed)
  }
  private var draft: NodCardDraft { store.state.cardDraft(proposed.planID) }

  var body: some View {
    let plan = plan
    NodAskCard(label: "Needs you", isActive: isActive) {
      NodNeedsYou(text: proposed.version.map { "Plan, version \($0)" } ?? "Plan ready")
      NodCardTitle(text: plan.title)
      ForEach(changes(at: nil), id: \.self) { changed($0).padding(.top, 4) }
      VStack(alignment: .leading, spacing: 0) {
        ForEach(Array(plan.steps.enumerated()), id: \.element.id) { index, step in
          row(step, number: index + 1)
            .overlay(alignment: .bottom) {
              Rectangle().fill(NodStyle.hairline).frame(height: 1)
            }
            .onDrag {
              dragged = step.id
              return NSItemProvider(object: step.id as NSString)
            }
            .onDrop(
              of: [UTType.text],
              delegate: NodStepDrop(target: step.id, dragged: $dragged, onMove: move))
        }
      }
      .padding(.top, 5)
      if let words = draft.changes {
        changeRequest(words).padding(.top, 11)
      } else {
        add.padding(.top, 6)
        buttons.padding(.top, 9)
      }
    }
  }

  // MARK: Steps

  private func row(_ step: NodPlanStep, number: Int) -> some View {
    HStack(alignment: .top, spacing: 10) {
      Text("\(number)")
        .font(.nod(size: 13).monospacedDigit())
        .foregroundStyle(NodStyle.muted)
        .frame(width: 16, height: 20, alignment: .leading)
      VStack(alignment: .leading, spacing: 3) {
        if editing == step.id {
          NodCardField(
            placeholder: "Step", text: $text, onSubmit: { finish(step.id) },
            onCancel: { editing = nil })
        } else {
          Text(NodGoalClauses.marked(step.text))
            .font(NodTokens.Typography.cardText.scaledFont)
            .lineSpacing(NodTokens.Typography.cardText.scaledLineSpacing)
            .foregroundStyle(NodStyle.ink)
            .fixedSize(horizontal: false, vertical: true)
            .frame(minHeight: 20)
        }
        if !step.files.isEmpty {
          NodFlowRow(spacing: 6) {
            ForEach(step.files, id: \.self) { file in
              NodFileChip(name: (file as NSString).lastPathComponent).help(file)
            }
          }
        }
        if step.doneCheck, number > 1 {
          note("Checks step\(number > 2 ? "s 1 to \(number - 1)" : " 1")")
        }
        if step.editedByHuman { note("Written by you") }
        ForEach(changes(at: number), id: \.self) { changed($0) }
      }
      Spacer(minLength: 0)
      HStack(spacing: 0) {
        tool("pencil", "Edit step") {
          text = step.text
          editing = step.id
        }
        tool("xmark", "Remove step") { change { $0.remove(stepID: step.id) } }
      }
      .opacity(hovered == step.id && editing == nil ? 1 : 0)
    }
    .padding(.vertical, 7)
    .contentShape(Rectangle())
    .onHover { hovered = $0 ? step.id : hovered == step.id ? nil : hovered }
  }

  private func tool(_ symbol: String, _ label: String, _ action: @escaping () -> Void) -> some View
  {
    Button(action: action) {
      Image(systemName: symbol).font(.nod(size: 11)).foregroundStyle(NodStyle.secondary)
        .frame(width: 26, height: 26)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(label)
    .accessibilityLabel(label)
  }

  private func note(_ text: String) -> some View {
    Text(text).font(.nod(size: 12.5)).foregroundStyle(NodStyle.secondary)
  }

  private func changed(_ text: String) -> some View {
    note("Changed: \(text.prefix(1).lowercased() + text.dropFirst())")
      .fixedSize(horizontal: false, vertical: true)
  }

  /// `Step 2 is smaller` belongs under step 2, the rest under the title.
  private func changes(at number: Int?) -> [String] {
    (proposed.changes ?? []).filter { change in
      let named = change.firstMatch(of: /^(?i)step (\d+)\b/).flatMap { Int($0.1) }
      let shown = named.map { $0 <= plan.steps.count } == true ? named : nil
      return shown == number
    }
  }

  private var add: some View {
    Group {
      if isAdding {
        NodCardField(
          placeholder: "What else should happen", text: $text,
          onSubmit: {
            change { $0.add(text) }
            isAdding = false
          }, onCancel: { isAdding = false })
      } else {
        NodToolButton(title: "Add a step", symbol: "plus") {
          text = ""
          editing = nil
          isAdding = true
        }
        .padding(.leading, -6)
      }
    }
  }

  private func finish(_ id: String) {
    change { $0.rewrite(stepID: id, to: text) }
    editing = nil
  }

  private func change(_ edit: (inout NodEditablePlan) -> Void) {
    var plan = plan
    edit(&plan)
    store.send(.card(.planEdited(plan)))
  }

  private func move(_ id: String, onto target: String) {
    change { plan in
      guard let from = plan.steps.firstIndex(where: { $0.id == id }),
        let to = plan.steps.firstIndex(where: { $0.id == target })
      else { return }
      plan.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
    }
  }

  // MARK: Answers

  private var buttons: some View {
    let loops = plan.compositeLoopCount
    let isStarting = store.startingPlans.contains(proposed.planID)
    let canRun =
      !plan.steps.isEmpty && !isStarting && !store.unavailableCommands.contains("runPlan")
    return NodCardFooter {
      NodCardButton(title: "Approve and start", weight: .primary) {
        store.send(.runPlanTapped(planID: proposed.planID, mode: .here))
      }
      .disabled(!canRun)
      if canRunAsLoops, loops > 1 {
        NodCardButton(title: isStarting ? "Starting \(loops) loops" : "Run as \(loops) loops") {
          store.send(.runPlanTapped(planID: proposed.planID, mode: .composite))
        }
        .disabled(!canRun)
      }
      NodCardButton(title: "Ask for changes", weight: .plain) {
        store.send(.card(.planChangesTapped))
      }
    } end: {
      if isActive { NodCardHint(text: "⌘Return approves").padding(.horizontal, 6) }
    }
  }

  private func changeRequest(_ words: String) -> some View {
    VStack(alignment: .leading, spacing: 9) {
      NodCardField(
        placeholder: "What should be different",
        text: Binding(get: { words }, set: { store.send(.card(.planChangesChanged($0))) }),
        onSubmit: { store.send(.card(.planChangesSent)) },
        onCancel: { store.send(.card(.planChangesCancelled)) })
      HStack(spacing: 8) {
        NodCardButton(title: "Send changes", weight: .primary) {
          store.send(.card(.planChangesSent))
        }
        NodCardButton(title: "Cancel", weight: .plain) {
          store.send(.card(.planChangesCancelled))
        }
      }
    }
  }
}

private struct NodStepDrop: DropDelegate {
  let target: String
  @Binding var dragged: String?
  let onMove: (_ id: String, _ target: String) -> Void

  func dropEntered(info: DropInfo) {
    guard let dragged, dragged != target else { return }
    onMove(dragged, target)
  }

  func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }

  func performDrop(info: DropInfo) -> Bool {
    dragged = nil
    return true
  }
}

/// A plan that was approved, or that a later one replaced.
struct NodPlanLine: View {
  let card: NodTranscript.PlanCard
  let loops: [NodGraphContext.Neighbour]
  let onOpen: (UUID) -> Void

  var body: some View {
    if let resolved = card.resolved {
      if resolved.mode == .here {
        NodSettledLine(
          "checkmark",
          Text("Plan approved, \(resolved.steps) step\(resolved.steps == 1 ? "" : "s")\(time)"))
      } else {
        HStack(spacing: 4) {
          NodSettledLine(
            "bubble.left",
            Text(
              "Running as \(resolved.loops.map { "\($0) loops" } ?? "loops")\(loops.isEmpty ? time : ":")"
            )
          )
          .fixedSize()
          ForEach(loops) { loop in
            Button {
              onOpen(loop.id)
            } label: {
              Text(loop.title).underline()
            }
            .buttonStyle(NodLinkButtonStyle())
          }
          Spacer(minLength: 0)
        }
        .lineLimit(1)
      }
    } else {
      NodSettledLine(
        "arrow.turn.down.right",
        Text("Plan\(card.plan.version.map { ", version \($0)" } ?? ""), replaced by a newer one"))
    }
  }

  private var time: String { card.resolvedAt.map { ", " + NodMoment.time($0) } ?? "" }
}
