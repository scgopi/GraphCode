import Foundation
import GraphcodeKit

/// New loop as a page beside the sidebar. Going somewhere else puts it aside with all that was
/// typed, and New loop brings it back.
extension ProjectFeature.State {
  var isFormOnScreen: Bool { showingNewNodeForm && !isFormAside }

  /// Whether New loop goes on with what was put aside. Not for a loop that hangs off another one.
  var hasDraftAside: Bool {
    showingNewNodeForm && isFormAside && draftParentNodeID == nil && !draftDeclaresEntry
  }

  /// Another type keeps what was written. A composite has a name in place of a task.
  mutating func chooseType(_ type: LoopType) {
    let written = draftLoopType == .composite ? "" : currentBriefText
    draftLoopType = type
    if type != .composite, !written.isEmpty { setBriefText(written) }
    if !draftBackend.canHost(type) {
      draftBackend = CLISessionBackendKind.hosting(type).first ?? .claudeCode
    }
  }

  /// The task and what done looks like, as the one text the loop is given.
  var goalSummary: String {
    let done = draftDoneWhen.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !done.isEmpty else { return draftGoal }
    let task = draftGoal.trimmingCharacters(in: .whitespacesAndNewlines)
    return task.isEmpty ? done : "\(task)\n\nDone when: \(done)"
  }

  /// Nothing was typed that would be a loss.
  var isDraftBlank: Bool {
    [
      currentBriefText, draftDoneWhen, draftPredicate, draftMetric, draftBudget, draftStopAfter,
      draftCheck, draftTitle, draftBranch,
    ].allSatisfy { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
      && draftAttachments.items.isEmpty && templates.applied == nil
  }

  /// Why this draft cannot go to another folder.
  var draftStaysReason: String? {
    if draftParentNodeID != nil { return "It belongs to another loop here" }
    if openCompositeID != nil { return "It belongs to the group that is open" }
    if !draftAttachments.items.isEmpty { return "Remove the pictures first" }
    if templates.applied != nil { return "Remove the template first" }
    return nil
  }

  /// What was typed for another folder. Its branch stays behind.
  mutating func takeDraft(from other: Self) {
    draftLoopType = other.draftLoopType
    draftTitle = other.draftTitle
    draftCheck = other.draftCheck
    draftGoal = other.draftGoal
    draftDoneWhen = other.draftDoneWhen
    draftPredicate = other.draftPredicate
    draftMetric = other.draftMetric
    draftMetricDirection = other.draftMetricDirection
    isMetricExpanded = other.isMetricExpanded
    draftBudget = other.draftBudget
    isBudgetExpanded = other.isBudgetExpanded
    draftFirstInstruction = other.draftFirstInstruction
    draftPausesBeforeWritesOnly = other.draftPausesBeforeWritesOnly
    draftSketchNote = other.draftSketchNote
    draftInterval = other.draftInterval
    draftUsesHeartbeat = other.draftUsesHeartbeat
    draftCustomInterval = other.draftCustomInterval
    draftTimedTask = other.draftTimedTask
    draftStopAfter = other.draftStopAfter
    draftSchedule = other.draftSchedule
    draftScheduleTime = other.draftScheduleTime
    draftBackend = other.draftBackend
    draftModelTier = other.draftModelTier
    draftNodPick = other.draftNodPick
  }
}
