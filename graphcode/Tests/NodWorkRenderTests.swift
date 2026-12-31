import AppKit
import ComposableArchitecture
import Foundation
import GraphcodeKit
import SwiftUI
import Testing

@testable import graphcode

/// Pictures of what Nod asks and what it shows of its work, as `NodChatRenderTests` draws them.
@MainActor
@Suite
struct NodWorkRenderTests {
  private func render<V: View>(_ name: String, width: CGFloat, height: CGFloat, _ view: V)
    async throws
  {
    let host = NSHostingView(
      rootView: view.frame(width: width, height: height).environment(\.colorScheme, .dark))
    host.frame = CGRect(x: 0, y: 0, width: width, height: height)
    let window = NSWindow(
      contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    try await Task.sleep(for: .milliseconds(250))
    host.layoutSubtreeIfNeeded()
    let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: rep)
    #expect(rep.pixelsWide >= Int(width))
    window.contentView = nil
    let directory = URL(fileURLWithPath: "/tmp/nod-chat-renders")
    guard FileManager.default.fileExists(atPath: directory.path) else { return }
    let png = try #require(rep.representation(using: .png, properties: [:]))
    try png.write(to: directory.appendingPathComponent("w-\(name).png"))
  }

  private func pane(
    _ log: NodLog, isActive: Bool = true,
    configure: (inout NodChatFeature.State) -> Void = { _ in }
  ) -> some View {
    var state = NodChatFeature.State(
      nodeID: UUID(), loopTitle: "Relay", loopType: .goalBased, goal: "Done when it saves first")
    state.transcript = log.transcript
    configure(&state)
    let store = Store(initialState: state) {
      NodChatFeature()
    } withDependencies: {
      $0.nodClient = .replaying(log.records)
    }
    let slots = NodGraphSlots(loops: { _ in [] })
    return NodChatPaneView(store: store, projectName: "graphcode")
      .environment(\.nodPaneFocus, NodPaneFocus(isActive: isActive, request: 1))
      .environment(\.nodGraphSlots, slots)
  }

  @Test
  func askingForAPermission() async throws {
    var log = NodLog.working
    log.say("The tests pass. I will push the branch so the checks can run.", turn: 1, id: "m1")
    log.ask(
      "a1", kind: "network", subject: "git push origin fix/relay-saves-first",
      reason: "this sends your commits to GitHub.")
    try await render("permission", width: 940, height: 620, pane(log))
    try await render("permission-narrow", width: 420, height: 620, pane(log))
    var build = NodLog.working
    build.ask("a1", subject: "swift test --filter RelayTests", reason: "")
    try await render(
      "permission-always", width: 940, height: 520,
      pane(build) { $0.card = NodCardDraft(id: "a1", rule: 1) })
    try await render(
      "permission-why", width: 940, height: 520,
      pane(build) {
        $0.card = NodCardDraft(id: "a1", showsReason: true)
        $0.editPolicy = .reviewHunks
      })
    var unlisted = NodLog.working
    unlisted.ask("a1", kind: "mcpTool", subject: "tracker.create_issue", reason: "")
    try await render("permission-until-restart", width: 940, height: 520, pane(unlisted))
  }

  private static let script =
    "python3 - <<'PY'\nfrom pathlib import Path\nfor path in Path('.').glob('*.log'):\n"
    + "  lines = path.read_text().splitlines()\n  print(path.name, len(lines))\nPY"

  @Test
  func whatAlwaysLeavesBehind() async throws {
    var asked = NodLog.working
    asked.ask("p1", subject: Self.script, reason: "Reads files outside this folder.")
    try await render(
      "always-1-card", width: 940, height: 560, pane(asked) { $0.projectPath = "/work/graphcode" })
    try await render(
      "always-1-card-narrow", width: 420, height: 620,
      pane(asked) { $0.projectPath = "/work/graphcode" })
    var two = NodLog.working
    two.ask("p1", subject: "cd app\nswift test --filter Relay", reason: "")
    try await render(
      "always-2-rules-script", width: 940, height: 520,
      pane(two) { $0.card = NodCardDraft(id: "p1", rule: 0, showsCommand: true) })

    var folded = NodLog.working
    var kept: [String: NodKeptAlways] = [:]
    let long = "rsync -a --delete --exclude node_modules build/output/ staging/releases/current/"
    for (id, kind, subject) in [
      ("p1", "shell", Self.script), ("p2", "shell", "make bundle"), ("p3", "shell", long),
      ("p4", "shell", "swift test --filter Relay"), ("p5", "mcpTool", "tracker/create_issue"),
      ("p6", "shell", "make lint"), ("p7", "shell", "make clean"),
    ] {
      folded.ask(id, kind: kind, subject: subject, reason: "")
      folded.add("permissionResolved", ["askID": id, "decision": "alwaysAllow"])
      let ask = try #require(folded.transcript.ask(id: id))
      let receipt = NodRuleReceipt(pattern: subject)
      kept["1:\(id)"] = NodKeptAlways(
        rule: NodAlwaysRule.rules(for: ask).last, receipts: id == "p6" ? [] : [receipt])
    }
    folded.add("permissionForgotten", ["kind": "shell", "subject": "make clean"])
    for (name, width) in [("always-folded", 940.0), ("always-folded-narrow", 420.0)] {
      try await render(
        name, width: width, height: 1_700,
        pane(folded) { state in
          state.keptAlways = kept
          state.folds = Dictionary(
            uniqueKeysWithValues: (["act:ask:p1"] + (1...7).map { "ask:p\($0)" })
              .map { ("1." + $0, true) })
        })
    }
    let card = try #require(folded.transcript.permission { $0.ask.askID == "p1" })
    var state = NodChatFeature.State(nodeID: UUID(), loopTitle: "Relay", loopType: .goalBased)
    state.transcript = folded.transcript
    state.keptAlways = kept
    try await render(
      "always-folded-open", width: 700, height: 200,
      NodAlwaysLine(
        card: card, store: Store(initialState: state) { NodChatFeature() }, isOpen: .constant(true)
      )
      .padding(20).background(NodStyle.paneBackground))
    try await render(
      "always-settings", width: 560, height: 150,
      Form {
        NodAllowedRow(pattern: "= " + Self.script, project: "/work/graphcode") {}
        NodAllowedRow(pattern: "swift test *", project: "/work/graphcode") {}
        NodAllowedRow(pattern: "= swift build && make") {}
      }
      .formStyle(.grouped))
  }

  @Test
  func reviewingEdits() async throws {
    var log = NodLog.working
    log.say("This makes the relay save before it answers.", turn: 1, id: "m1")
    log.hunk(
      "h0", turn: 1, file: "Sources/RelayLog.swift", header: "@@ -3 +3 @@", diff: "-a\n+b",
      added: 1, removed: 1)
    log.add("hunkResolved", ["hunkID": "h0", "decision": "accept"])
    log.hunk(
      "h5", turn: 1, file: "Sources/Other.swift", header: "@@ -3 +3 @@", diff: "-a\n+b", added: 1,
      removed: 1)
    log.add("hunkResolved", ["hunkID": "h5", "decision": "reject"])
    for id in ["h1", "h2"] {
      log.hunk(
        id, turn: 1, file: "Sources/RelayConnection.swift",
        header: "@@ -118,5 +118,6 @@ func handle",
        diff: [
          "@@ -118,5 +118,6 @@", "   let message = try decode(frame)",
          "-  await reply(.accepted(message.id))", "-  try store.append(message)",
          "+  try store.append(message)", "+  try store.sync()",
          "+  await reply(.accepted(message.id))", "   log(message)",
        ].joined(separator: "\n"),
        added: 3, removed: 2)
    }
    try await render("review", width: 940, height: 720, pane(log))
    try await render("review-narrow", width: 420, height: 720, pane(log))
    try await render(
      "review-comment", width: 940, height: 640,
      pane(log) {
        let line = NodDiffLine.lines(
          header: "@@ -118,5 +118,6 @@",
          diff: "   let message = try decode(frame)\n-  await reply(.accepted(message.id))")[1]
        $0.card = NodCardDraft(id: "h1", line: line)
        $0.commentingHunkID = "h1"
        $0.hunkComment = "Keep the reply first when the message was seen before."
      })
  }

  @Test
  func askingAQuestion() async throws {
    var log = NodLog.working
    log.say("Two ways would work.", turn: 1, id: "m1")
    log.question(
      "q1", turn: 1,
      [
        (
          "Where should the relay keep messages until they are delivered?", false,
          ["In a file for each loop", "In one SQLite file", "Only in memory"]
        )
      ],
      details: [
        "In a file for each loop": "Simple, and a damaged file loses one loop's mail only.",
        "In one SQLite file": "Faster with many loops, one more thing to back up.",
        "Only in memory": "Nothing to clean up, but a restart loses what waits.",
      ])
    try await render(
      "question", width: 940, height: 760,
      pane(log) { $0.card = NodCardDraft(id: "q1", picks: [0]) })
    try await render("question-narrow", width: 420, height: 860, pane(log))

    var several = NodLog.working
    several.question(
      "q1", turn: 1,
      [
        ("First?", false, ["A"]),
        ("Which hosts should get the update?", true, ["studio", "mini", "linux-box"]),
      ])
    try await render(
      "question-several", width: 940, height: 560,
      pane(several) {
        $0.card = NodCardDraft(id: "q1", question: 1, picks: [0, 2])
      })
  }

  @Test
  func thePlan() async throws {
    var log = NodLog.working
    log.say("Here is what I would do.", turn: 1, id: "m1")
    log.plan("p1", "Save before answering", steps: ["Old"])
    log.plan(
      "p2", "Save before answering",
      steps: [
        "Write each message to disk in `RelayStore.append`",
        "Answer only after `sync()` came back",
        "Read what waits again when the relay starts",
        "Run `swift test --filter RelayTests`",
      ], version: 2, changes: ["Step 2 answers later than before", "The cache is gone"])
    log.endTurn(1)
    try await render("plan", width: 940, height: 920, pane(log))
    try await render("plan-narrow", width: 420, height: 1000, pane(log))
    try await render(
      "plan-changes", width: 940, height: 900,
      pane(log) { $0.card = NodCardDraft(id: "p2", changes: "Leave the cache") })
    log.add("planResolved", ["planID": "p2", "mode": "here", "steps": 4])
    try await render("plan-approved", width: 940, height: 420, pane(log))
  }

  private var busy: NodLog {
    var log = NodLog.working
    log.think(
      "t1", turn: 1,
      "The relay answers before it saves. If it stops between the two, "
        + "the sender thinks the message arrived.\n\nSo `append` has to come first, and then a `sync`.",
      ms: 12_000)
    log.tool("a", turn: 1, tool: "Read", title: "Read Relay.swift", ms: 300)
    log.say("The relay answers too early. I will change the order.", turn: 1, id: "m1")
    log.checklist(
      "l1", turn: 1,
      [
        ("Read the relay and its tests", "done"), ("Save before answering", "done"),
        ("Read what waits at the start", "current"), ("Test a stop in the middle", "open"),
        ("Update the notes", "open"),
      ])
    log.hunk(
      "e1", turn: 1, file: "Sources/Relay.swift", header: "@@ -1 +1 @@", diff: "-a\n+b", added: 4,
      removed: 2, auto: true)
    log.helper("h1", turn: 1, "Read the Swift tests", line: "Reading RelayTests.swift")
    log.helper("h2", turn: 1, "Look for other callers", line: "Searching for reply(")
    log.helper(
      "h3", turn: 1, "Check the notes", line: "Nothing to change", status: "done", ms: 14_000)
    log.add("helperText", ["helperID": "h3", "text": "The notes say **save first** already."])
    return log
  }

  @Test
  func theWorkInFlight() async throws {
    var log = busy
    log.user("Then update the notes", id: "u2")
    log.user("And tell Docs about it", id: "u3")
    try await render("work", width: 940, height: 900, pane(log))
    try await render("work-narrow", width: 420, height: 1000, pane(log))
    try await render(
      "work-open", width: 940, height: 1000,
      pane(log) { $0.folds = ["1.act:thought:t1": true, "1.thought:t1": true] })
    try await render(
      "queue-edit", width: 940, height: 500,
      pane(log) {
        $0.editingQueued = NodQueuedEdit(
          message: log.transcript.queued[0], draft: "", attachments: [])
        $0.draft = "Then update the notes and the diagram"
      })
    log.think("t9", turn: 1, "hm", final: false)
    try await render("work-thinking", width: 940, height: 900, pane(log))
    log.endTurn(1)
    try await render("work-done", width: 940, height: 640, pane(log))
  }
}

extension NodWorkRenderTests {
  /// What a person saw as eighteen lines: commands with their permissions, thoughts, a message.
  private func steps(isOver: Bool) -> NodLog {
    var log = NodLog(startingAt: Date().addingTimeInterval(-70))
    log.session(engine: "antigravity")
    log.options(commands: NodLog.allCommands + ["stopCommand"])
    log.user("Is the branch ready to go out?", id: "u1")
    log.turn(1)
    log.say("I check the branch, and then the file it changes.", turn: 1, id: "m1")
    log.think("t1", turn: 1, "", ms: 1_000)
    let script =
      "cd app && make test 2>&1 | tail -20; if [ $? = 0 ]; then echo \"all passed\"; fi"
    log.tool("a", turn: 1, tool: "Bash", title: script, status: nil)
    log.ask("p1", subject: script, reason: "Runs a program in this folder")
    log.add("permissionResolved", ["askID": "p1", "decision": "alwaysAllow"])
    log.pass(8)
    log.add(
      "toolResult",
      [
        "callID": "a", "status": "ok", "summary": "exit 0", "durationMs": 9_200,
        "output": "Build complete\nExecuted 214 tests, with 0 failures\nall passed",
      ])
    log.think(
      "t2", turn: 1, "The tests pass, so I look at **Relay.swift** before the push.", ms: 2_000)
    log.tool("r", turn: 1, tool: "Read", title: "Read Relay.swift", summary: "146 lines", ms: 200)
    log.tool("e", turn: 1, tool: "Edit", title: "Edit Relay.swift", ms: 100)
    log.hunk(
      "h", turn: 1, file: "Sources/Relay.swift", header: "@@ -4,1 +4,1 @@",
      diff: "-  send(message)\n+  save(message)", added: 1, removed: 1, auto: true)
    log.tool("n", turn: 1, tool: "Bash", title: "git push --dry-run", status: nil)
    log.add(
      "permissionDecided",
      [
        "kind": "network", "subject": "git push --dry-run", "decision": "allow",
        "reason": "It changes nothing", "by": "provider",
      ])
    log.add(
      "toolResult",
      [
        "callID": "n", "status": "error", "summary": "exit 128",
        "output": "fatal: could not read from remote repository", "durationMs": 1_400,
      ])
    log.add(
      "mailSent",
      ["messageID": "x", "toNodeID": UUID().uuidString, "to": "Release", "text": "Ready."])
    log.tool(
      "l", turn: 1, tool: "Bash", title: "make lint", status: nil,
      purpose: "Final format check before the push")
    guard isOver else { return log }
    log.pass(3)
    log.add(
      "toolResult", ["callID": "l", "status": "ok", "summary": "exit 0", "durationMs": 3_000])
    log.say("The tests pass. The push still needs your key.", turn: 1, id: "m2")
    log.endTurn(1)
    return log
  }

  @Test
  func allStepsInOneLine() async throws {
    let line = "1.act:thought:t1"
    let all = ["1.tool:a": true, "1.tool:e": true, "1.tool:n": true, "1.thought:t2": true]
    let done = steps(isOver: true)
    let running = steps(isOver: false)
    for (size, width) in [("wide", 940.0), ("narrow", 420.0)] {
      try await render("steps-closed-\(size)", width: width, height: 420, pane(done))
      try await render("steps-running-\(size)", width: width, height: 420, pane(running))
      try await render(
        "steps-running-open-\(size)", width: width, height: 760,
        pane(running) { $0.folds = [line: true] })
      try await render(
        "steps-open-\(size)", width: width, height: 760,
        pane(done) { $0.folds = [line: true] })
      try await render(
        "steps-open-all-\(size)", width: width, height: 1_500,
        pane(done) { $0.folds = all.merging([line: true]) { $1 } })
    }
  }

  @Test
  func theFileAnotherChatIsChanging() async throws {
    var log = NodLog.working
    log.say("I will change the same file.", turn: 1, id: "m1")
    log.conflict("c1", turn: 1)
    try await render("conflict", width: 940, height: 480, pane(log))
    var answered = NodLog.working
    answered.ask("a1", subject: "swift build", reason: "")
    answered.add("permissionResolved", ["askID": "a1", "decision": "allowOnce"])
    answered.ask("a2", subject: "rm -rf build", reason: "")
    answered.add("permissionResolved", ["askID": "a2", "decision": "deny"])
    answered.question("q1", turn: 1, [("Where?", false, ["In a file"])])
    answered.add(
      "questionResolved",
      ["askID": "q1", "answers": [["questionID": "q0", "choices": ["In a file"]]]])
    answered.conflict("c1", turn: 1)
    answered.add("conflictResolved", ["askID": "c1", "decision": "wait"])
    answered.question("q2", turn: 1, [("And?", false, ["x"])])
    answered.endTurn(1)
    try await render("answered", width: 940, height: 560, pane(answered))
    var inChat = NodLog.working
    inChat.tool("a", turn: 1, tool: "Bash", title: "rm -rf build", status: nil)
    inChat.ask("a1", subject: "rm -rf build", reason: "")
    inChat.user("Leave the folder, use a new one.", id: "s1", delivery: "steer")
    inChat.add("permissionResolved", ["askID": "a1", "decision": "deny", "inChat": true])
    inChat.add("toolResult", ["callID": "a", "status": "error", "summary": "refused"])
    inChat.question("q1", turn: 1, [("Which colour?", false, ["Red"]), ("Where?", false, ["Top"])])
    let words = "Blue, and only on Mondays."
    inChat.user(words, id: "s2", delivery: "steer")
    inChat.add(
      "questionResolved",
      [
        "askID": "q1", "inChat": true,
        "answers": ["q0", "q1"].map { ["questionID": $0, "choices": [words]] as [String: Any] },
      ])
    inChat.conflict("c1", turn: 1)
    inChat.add("conflictResolved", ["askID": "c1", "decision": "cancel", "inChat": true])
    inChat.say("I use blue on Mondays.", turn: 1, id: "m1")
    inChat.endTurn(1)
    #expect(inChat.transcript.openCard == nil)
    try await render("answered-in-chat", width: 940, height: 560, pane(inChat))
    try await render("answered-in-chat-narrow", width: 420, height: 680, pane(inChat))
    let activities = inChat.transcript.turns.flatMap { $0.items }.compactMap { item in
      switch item {
      case .tool, .question, .conflict: return "1.act:\(item.id)"
      default: return nil
      }
    }
    try await render(
      "answered-in-chat-open", width: 940, height: 760,
      pane(inChat) { $0.folds = Dictionary(uniqueKeysWithValues: activities.map { ($0, true) }) })
    var alone = NodLog.working
    alone.tool("a", turn: 1, tool: "Bash", title: "ls")
    alone.unasked("q1", turn: 1, ["Red or blue?", "Which file should the new colour go into?"])
    alone.say("I chose Blue.", turn: 1, id: "m1")
    alone.endTurn(1)
    try await render("unasked", width: 940, height: 420, pane(alone))
  }

  @Test
  func theMenus() async throws {
    var state = NodChatFeature.State(nodeID: UUID(), loopTitle: "Relay", loopType: .goalBased)
    var log = NodLog.working
    log.usage(cost: 1.42, context: 0.2)
    state.transcript = log.transcript
    let store = Store(initialState: state) { NodChatFeature() }
    let menus = HStack(alignment: .top, spacing: 20) {
      NodModeMenu(store: store, onDone: {})
    }
    .padding(20)
    .frame(maxHeight: .infinity, alignment: .top)
    .background(NodStyle.paneBackground)
    try await render("menus", width: 1080, height: 420, menus)
  }
}
