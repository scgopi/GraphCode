import AppKit
import ComposableArchitecture
import GraphcodeKit
import SwiftUI
import Testing

@testable import graphcode

/// New loop as a page: when it is on screen, and what becomes of what was typed.
@MainActor
struct NewLoopPageTests {
  typealias Bench = LeftSidebarBench
  private let path = "/tmp/left/graphcode"
  private let other = "/tmp/left/looping"

  private func makeStore() -> TestStoreOf<AppFeature> {
    let store = TestStore(initialState: Bench.state()) {
      AppFeature()
    } withDependencies: {
      $0.gitClient.listWorktrees = { _ in [] }
      $0.templateLibrary.load = { _ in [] }
      $0.templateLibrary.watch = { _ in AsyncStream { $0.finish() } }
      $0.orchestratorClient.send = { _ in }
      $0.continuousClock = ImmediateClock()
      $0.date = .constant(Bench.now)
    }
    store.exhaustivity = .off
    return store
  }

  private func form(_ store: TestStoreOf<AppFeature>, _ path: String) -> ProjectFeature.State? {
    store.state.projects[id: path]
  }

  private func type(_ text: String, _ store: TestStoreOf<AppFeature>) async {
    await store.send(
      .projects(.element(id: path, action: .binding(.set(\.draftGoal, text)))))
  }

  private func openPage(_ store: TestStoreOf<AppFeature>) async {
    await store.send(.sidebar(.newLoopTapped(in: path)))
    await store.skipReceivedActions(strict: false)
    await store.send(.projects(.element(id: path, action: .draftTypeChosen(.goalBased))))
  }

  @Test func whatWasTypedStaysWhileSomethingElseIsOpen() async throws {
    let store = makeStore()
    await openPage(store)
    #expect(store.state.newLoopPath == path)
    await type("Make the link test stable", store)

    await store.send(.projectHeaderTapped(path))
    await store.skipReceivedActions(strict: false)
    #expect(store.state.newLoopPath == nil, "the folder behind the page is open now")

    await store.send(.sidebar(.newLoopTapped(in: path)))
    await store.skipReceivedActions(strict: false)
    #expect(store.state.newLoopPath == path)
    #expect(form(store, path)?.draftGoal == "Make the link test stable")

    await store.send(.sidebar(.tabTapped(.chats)))
    await store.skipReceivedActions(strict: false)
    #expect(store.state.newLoopPath == nil)
    #expect(form(store, path)?.draftGoal == "Make the link test stable")
    await store.skipInFlightEffects(strict: false)
  }

  @Test func onlyOnePageIsOnScreen() async throws {
    let store = makeStore()
    await openPage(store)
    await type("One", store)
    await store.send(.sidebar(.newLoopTapped(in: other)))
    await store.skipReceivedActions(strict: false)
    #expect(store.state.newLoopPath == other)
    #expect(form(store, path)?.hasDraftAside == true)
    #expect(store.state.projects.filter(\.isFormOnScreen).count == 1)
    await store.skipInFlightEffects(strict: false)
  }

  @Test func escapeKeepsWhatWasTypedAndClosesAnEmptyPage() async throws {
    let store = makeStore()
    await openPage(store)
    await store.send(.projects(.element(id: path, action: .newNodeFormPutAside)))
    #expect(form(store, path)?.showingNewNodeForm == false)

    await openPage(store)
    await type("One", store)
    await store.send(.projects(.element(id: path, action: .newNodeFormPutAside)))
    #expect(store.state.newLoopPath == nil)
    #expect(form(store, path)?.hasDraftAside == true)
    await store.send(.projects(.element(id: path, action: .cancelNewNodeForm)))
    await openPage(store)
    #expect(form(store, path)?.draftGoal == "")
    await store.skipInFlightEffects(strict: false)
  }

  @Test func anotherFolderTakesWhatWasTypedButNotTheBranch() async throws {
    let store = makeStore()
    await openPage(store)
    await type("One", store)
    await store.send(
      .projects(.element(id: path, action: .binding(.set(\.draftPredicate, "make test")))))
    await store.send(
      .projects(.element(id: path, action: .binding(.set(\.draftWorktree, .newBranch)))))
    await store.send(.sidebar(.newLoopMoved(from: path, to: other)))
    await store.skipReceivedActions(strict: false)
    #expect(store.state.newLoopPath == other)
    #expect(form(store, path)?.showingNewNodeForm == false)
    let moved = try #require(form(store, other))
    #expect(moved.draftLoopType == .goalBased && moved.draftGoal == "One")
    #expect(moved.draftPredicate == "make test")
    #expect(moved.draftWorktree == .none)
    await store.skipInFlightEffects(strict: false)
  }

  @Test func aLoopUnderAnotherOneStaysInItsFolder() async throws {
    let store = makeStore()
    let parent = try #require(form(store, path)?.graph.nodes.first)
    await store.send(.projects(.element(id: path, action: .addChildNodeTapped(parent.id))))
    await store.skipReceivedActions(strict: false)
    #expect(store.state.newLoopPath == path)
    #expect(form(store, path)?.draftStaysReason != nil)
    await store.send(.sidebar(.newLoopMoved(from: path, to: other)))
    await store.skipReceivedActions(strict: false)
    #expect(store.state.newLoopPath == path)
    await store.skipInFlightEffects(strict: false)
  }

  @Test func everyDoorOpensThePage() async throws {
    let parent = try #require(Bench.state().projects[id: path]?.graph.nodes.first)
    let doors: [(String, AppFeature.Action)] = [
      (path, .sidebar(.newLoopTapped(in: path))),
      (path, .projects(.element(id: path, action: .addNodeButtonTapped(parentBackend: nil)))),
      (path, .projects(.element(id: path, action: .addEntryLoopTapped))),
      (path, .projects(.element(id: path, action: .addChildNodeTapped(parent.id)))),
      (
        LoopGraphScope.globalPath,
        .projects(
          .element(id: LoopGraphScope.globalPath, action: .addNodeButtonTapped(parentBackend: nil)))
      ),
    ]
    for (folder, door) in doors {
      let store = makeStore()
      await store.send(door)
      await store.skipReceivedActions(strict: false)
      #expect(store.state.newLoopPath == folder, "\(door)")
      await store.skipInFlightEffects(strict: false)
    }
  }

  @Test func anotherTypeKeepsWhatWasWritten() {
    var state = ProjectFeature.State(
      graph: LoopGraph(project: ProjectRef(path: path, name: "graphcode")))
    state.chooseType(.sketch)
    state.setBriefText("Look at the links")
    for type in [LoopType.goalBased, .timeBased, .turnBased, .sketch] {
      state.chooseType(type)
      #expect(state.currentBriefText == "Look at the links", "\(type)")
    }
    state.chooseType(.composite)
    #expect(state.draftTitle == "", "a task is no name")
    state.chooseType(.goalBased)
    #expect(state.currentBriefText == "Look at the links")
  }

  @Test(arguments: [
    ("Make it stable", "", "Make it stable"),
    ("Make it stable", " It passes 20 times ", "Make it stable\n\nDone when: It passes 20 times"),
    ("", "It passes", "It passes"),
  ])
  func theGoalHasTheTaskAndWhatDoneLooksLike(_ task: String, _ done: String, _ goal: String) {
    var state = ProjectFeature.State(
      graph: LoopGraph(project: ProjectRef(path: path, name: "graphcode")))
    state.draftLoopType = .goalBased
    state.draftGoal = task
    state.draftDoneWhen = done
    #expect(state.draft.goal?.summary == goal)
    #expect(state.draft.isValid)
  }
}

extension NewLoopPageTests {
  @Test func aTemplateReplacesTheWholeGoalAndTakingItAwayBringsItBack() {
    var state = ProjectFeature.State(
      graph: LoopGraph(project: ProjectRef(path: "/tmp/left/graphcode", name: "graphcode")))
    state.draftLoopType = .goalBased
    state.draftGoal = "Mine"
    state.draftDoneWhen = "It passes"
    let feature = ProjectFeature()
    feature.applyTemplate(
      &state, PromptTemplate(name: "Theirs", body: "Another goal", shape: .goalBased))
    #expect(state.draft.goal?.summary == "Another goal")
    _ = feature.reduce(into: &state, action: .templateChipRemoved)
    #expect(state.draft.goal?.summary == "Mine\n\nDone when: It passes")
  }
}

/// What was chosen on the page is what the loop is created with.
@MainActor
struct NewLoopPageDraftTests {
  private func created(
    asked: LockIsolated<[String]> = LockIsolated([]), _ change: (inout ProjectFeature.State) -> Void
  ) async throws -> NodeDraft {
    var state = ProjectFeature.State(
      graph: LoopGraph(project: ProjectRef(path: "/tmp/left/graphcode", name: "graphcode")))
    state.showingNewNodeForm = true
    state.draftBackend = .claudeCode
    state.draftTitle = "Named"
    change(&state)
    let sent = LockIsolated<[NodeDraft]>([])
    let remembered = UserDefaults.standard.string(forKey: ProjectFeature.lastLoopTypeKey)
    defer { UserDefaults.standard.set(remembered, forKey: ProjectFeature.lastLoopTypeKey) }
    let store = TestStore(initialState: state) {
      ProjectFeature()
    } withDependencies: {
      $0.gitClient.createWorktree = { repository, path, branch in
        asked.withValue { $0.append(path) }
        return WorktreeRef(
          id: path, repositoryPath: repository, worktreePath: path, branch: branch)
      }
      $0.orchestratorClient.send = { command in
        if case .graphCommand(_, .createNode(let draft)) = command {
          sent.withValue { $0.append(draft) }
        }
      }
    }
    store.exhaustivity = .off
    await store.send(.createNodeConfirmed)
    await store.finish()
    #expect(!store.state.showingNewNodeForm)
    return try #require(sent.value.first)
  }

  @Test func aGoalOnABranchThatIsThere() async throws {
    let branch = WorktreeRef(
      id: "one", repositoryPath: "/tmp/left/graphcode", worktreePath: "/tmp/left/one",
      branch: "feat/one")
    let draft = try await created {
      $0.draftLoopType = .goalBased
      $0.draftGoal = "Make it stable"
      $0.draftDoneWhen = "It passes"
      $0.draftPredicate = "make test"
      $0.draftMetric = "count"
      $0.draftMetricDirection = .minimize
      $0.draftBudget = "50000"
      $0.draftWorktree = .existing(branch)
      $0.draftModelTier = .fast
    }
    #expect(draft.goal?.summary == "Make it stable\n\nDone when: It passes")
    #expect(draft.goal?.effectivePredicate == "make test")
    #expect(draft.goal?.tokenBudget == 50000)
    #expect(draft.goal?.metricCommand == "count" && draft.goal?.metricDirection == .minimize)
    #expect(draft.worktree == branch && draft.modelTier == .fast && draft.title == "Named")
  }

  @Test func aNewBranchIsMadeByItsName() async throws {
    let asked = LockIsolated<[String]>([])
    let draft = try await created(asked: asked) {
      $0.draftLoopType = .goalBased
      $0.draftGoal = "Make it stable"
      $0.draftWorktree = .newBranch
      $0.draftBranch = " fix/links "
    }
    #expect(asked.value == ["/tmp/left/graphcode-fix-links"])
    #expect(draft.worktree?.branch == "fix/links")
    #expect(draft.worktree?.worktreePath == "/tmp/left/graphcode-fix-links")
  }

  @Test func aNewBranchWithoutANameStaysInTheFolder() async throws {
    let asked = LockIsolated<[String]>([])
    let draft = try await created(asked: asked) {
      $0.draftLoopType = .goalBased
      $0.draftGoal = "Make it stable"
      $0.draftWorktree = .newBranch
      $0.draftBranch = "  "
    }
    #expect(asked.value.isEmpty && draft.worktree == nil)
  }

  @Test func thePageStartsInTheFolderItself() async {
    var state = ProjectFeature.State(
      graph: LoopGraph(project: ProjectRef(path: "/tmp/left/graphcode", name: "graphcode")))
    state.draftWorktree = .newBranch
    state.draftBranch = "old"
    let store = TestStore(initialState: state) {
      ProjectFeature()
    } withDependencies: {
      $0.gitClient.listWorktrees = { _ in [] }
      $0.templateLibrary.load = { _ in [] }
      $0.templateLibrary.watch = { _ in AsyncStream { $0.finish() } }
    }
    store.exhaustivity = .off
    await store.send(.addNodeButtonTapped(parentBackend: nil))
    #expect(store.state.draftWorktree == .none && store.state.draftBranch == "")
    await store.skipInFlightEffects(strict: false)
  }

  @Test(arguments: [
    (ProjectFeature.CompositeSchedule.weekdays, "Intended schedule: weekdays at 07:30"),
    (.onATrigger, "Intended schedule: on a trigger"),
  ])
  func aGroupKeepsItsScheduleAndTime(
    _ schedule: ProjectFeature.CompositeSchedule, _ expected: String
  ) async throws {
    let draft = try await created {
      $0.draftLoopType = .composite
      $0.draftTitle = "Nightly sweep"
      $0.draftSchedule = schedule
      $0.draftScheduleTime = "07:30"
    }
    #expect(draft.loopType == .composite && draft.title == "Nightly sweep")
    #expect(draft.triggerPrompt == expected)
  }

  @Test func aTurnThatPausesBeforeWriting() async throws {
    let draft = try await created {
      $0.draftLoopType = .turnBased
      $0.draftFirstInstruction = "Write the email"
      $0.draftPausesBeforeWritesOnly = true
      $0.draftCheck = "It is short"
    }
    #expect(draft.pausesBeforeWritesOnly && draft.checkDescription == "It is short")
    #expect(draft.firstInstruction == "Write the email" && draft.worktree == nil)
  }

  @Test func aTimedLoopKeepsItsIntervalAndItsEnd() async throws {
    let draft = try await created {
      $0.draftLoopType = .timeBased
      $0.draftTimedTask = "Read the crash reports"
      $0.draftInterval = .custom
      $0.draftCustomInterval = "2h"
      $0.draftStopAfter = "20 runs"
      $0.draftUsesHeartbeat = false
    }
    let prompt = try #require(draft.triggerPrompt)
    #expect(prompt.hasPrefix("/loop 2h Read the crash reports") && prompt.contains("20 runs"))
  }

  @Test func theResultOfTheTestIsShown() async {
    var state = ProjectFeature.State(
      graph: LoopGraph(project: ProjectRef(path: "/tmp", name: "tmp")))
    state.draftLoopType = .goalBased
    state.draftPredicate = "false"
    let store = TestStore(initialState: state) { ProjectFeature() }
    store.exhaustivity = .off
    await store.send(.doneCheckTestTapped)
    #expect(store.state.isTestingDoneCheck)
    await store.receive(\.doneCheckTested, timeout: .seconds(20))
    #expect(store.state.doneCheckOutcome?.passed == false && !store.state.isTestingDoneCheck)
  }
}
