import Foundation
import GraphcodeKit
import MailroomKit

// graphcode — the CLI half of docs/03-architecture.md#cli-graphcode.
//
// It talks to `graphcoded`, never to the app. That's the whole point: `graphcode node
// create …` has to behave identically whether or not a window happens to be open, which
// only holds if the socket target is the process that outlives the app.
//
// Parsing and rendering live in `GraphcodeKit.GraphcodeCommand` so they're unit-testable
// without spawning this binary; what's left here is the socket round-trip and exit codes.

/// Exit codes, so a caller can tell "you typed it wrong" from "graphcoded wasn't there"
/// from "it may well have been applied" — the distinction that decides whether retrying is
/// safe. Usage and daemon-reported errors stay on 1: that is what every existing caller
/// already treats as failure, and moving it would break them to say nothing new.
enum ExitCode {
  static let usage: Int32 = 1
  /// `EX_UNAVAILABLE`. graphcoded could not be reached and nothing was written, so
  /// retrying the whole command is safe.
  static let unavailable: Int32 = 69
  /// `EX_TEMPFAIL`. The command went out but its outcome never came back. It may have been
  /// applied — `node create`, `node send` and `node memo` are not idempotent, so this is
  /// the one case a wrapper must not blindly retry.
  static let ambiguous: Int32 = DaemonSocketClient.ambiguousExitCode
}

func fail(_ message: String, code: Int32 = ExitCode.usage) -> Never {
  FileHandle.standardError.write(Data("graphcode: \(message)\n".utf8))
  exit(code)
}

#if os(Windows)
  if let code = WindowsCardTransfer.runIfRequested(Array(CommandLine.arguments.dropFirst())) {
    exit(code)
  }
#endif

#if !os(Windows)
  // Not in the help: the Mac's daemon runs it on a host, one process for each call.
  if Array(CommandLine.arguments.dropFirst()) == ["handover-call"] {
    HandoverCallRunner.answerStandardInput()
  }
#endif

NodRuntimeLocator.installAvailability()

let command: GraphcodeCommand
do {
  command = try GraphcodeCommand.parse(Array(CommandLine.arguments.dropFirst()))
} catch let error as GraphcodeCommand.ParseError {
  fail(GraphcodeCommand.describe(error))
} catch {
  fail("\(error)")
}

if case .help = command {
  print(GraphcodeCommand.helpText)
  exit(0)
}

// Before the daemon too: the list is read from disk, and the daemon this would dial
// belongs to just one of the workspaces it lists.
if case .listWorkspaces(let json) = command {
  print(
    json
      ? GraphcodeCommand.renderJSON(Workspace.all(), current: .current)
      : GraphcodeCommand.render(Workspace.all(), current: .current))
  exit(0)
}

// Also before the daemon: reap reads graphs from disk and talks to zmx directly, and
// the machine that needs it most — out of PTYs, daemon flailing — may not have a
// daemon to dial.
if case .reap(let dryRun) = command {
  final class Box: @unchecked Sendable { var report = OrphanedSessionReaper.Report() }
  let box = Box()
  let semaphore = DispatchSemaphore(value: 0)
  Task {
    box.report = await OrphanedSessionReaper.reap(dryRun: dryRun)
    semaphore.signal()
  }
  semaphore.wait()
  let report = box.report
  if let aborted = report.aborted { fail(aborted) }
  if report.orphans.isEmpty {
    print("no orphaned sessions")
  } else if dryRun {
    for orphan in report.orphans { print("orphan\t\(orphan)") }
    print("\(report.orphans.count) orphaned session(s) — run `graphcode reap` to kill them")
  } else {
    for name in report.reaped { print("reaped\t\(name)") }
    for name in report.survived { print("survived\t\(name) — kill it by hand: zmx kill \(name)") }
    print("freed \(report.reaped.count) of \(report.orphans.count) orphaned session(s)")
  }
  exit(report.survived.isEmpty ? 0 : 1)
}

let client: DaemonSocketClient
do {
  client = try DaemonSocketClient()
} catch DaemonSocketClient.ClientError.daemonNotRunning {
  fail("graphcoded isn't running. Start it with `make daemon-install`.", code: ExitCode.unavailable)
} catch {
  fail("couldn't reach graphcoded: \(error)", code: ExitCode.unavailable)
}
defer { client.closeConnection() }

/// What this run is waiting for right now, and how many frames it has sent — the two
/// things a timeout has to say for the daemon's log to be searchable for it (#289):
/// `graphcoded.log` records every request under the client's pid (`peer=`) and its
/// sequence on the connection (`seq=`), so "pid 4321, frame 2, waiting for the mailbox
/// answer" names the daemon's line to look at.
let startedAt = Date()
var phase = "connecting to graphcoded"
var framesSent = 0

func sendCommand(_ command: DaemonCommand) throws {
  try client.send(command)
  framesSent += 1
}

/// The calling loop's identity, when this CLI ran inside one — the `status` graph
/// render uses it for the board's "unread for you" line, the same attribution every
/// mailroom verb derives from `ZMX_SESSION`.
let mailroomReader = SurfaceRef.nodeID(
  fromZmxSessionName: ProcessInfo.processInfo.environment["ZMX_SESSION"] ?? "")

let exchange = DaemonExchange(client)

/// The answer to `command`, or stops with the reason why it was refused or is not known to have
/// been carried out.
func ask(_ command: DaemonCommand) throws -> (graph: LoopGraph?, mailbox: Mailbox?) {
  framesSent += 1
  switch try exchange.ask(command) {
  case .refused(let message): fail(message)
  case .unknown(let message): fail(message, code: ExitCode.ambiguous)
  case .done(let graph, let mailbox):
    if let note = exchange.note {
      FileHandle.standardError.write(Data("graphcode: \(note)\n".utf8))
    }
    return (graph, mailbox)
  }
}

/// Joins the project every verb addresses, and stops here when the daemon refuses it: a path
/// that names no folder, a remote project graphcode has never been told about, a spelling of
/// one it has. Nothing past the open has been sent then.
@discardableResult
func openProject(_ projectPath: String) throws -> LoopGraph? {
  phase = "waiting for the project snapshot"
  return try ask(.openProject(path: projectPath)).graph
}

/// Has the daemon carry `command` out and returns the graph with what it changed, or stops
/// with the reason why this very command was refused.
@discardableResult
func carryOut(_ command: GraphCommand, in projectPath: String) throws -> LoopGraph? {
  phase = "waiting for the daemon to acknowledge the command"
  return try ask(.graphCommand(projectPath: projectPath, command: command)).graph
}

/// Asks the daemon for posts — the read half of every mail verb, answered on this
/// connection alone. A `.graphChanged` no longer carries the room, only its digest
/// (`LoopGraph.mailroomDigest`), so a verb that prints posts asks for exactly the posts
/// it prints: one loop's unread slice, one post, or the whole room. A refusal (the
/// project not open, a path the daemon does not know) arrives as an error and stops
/// here, the way `openProject`'s does.
/// Runs an export's async bundle build to completion from this synchronous top level —
/// the `reap`/`importNodes` semaphore pattern — because a remote project's sessions
/// arrive over ssh.
func awaitBundle(
  _ build: @escaping @Sendable () async throws -> GraphExportBundle?
) -> GraphExportBundle? {
  final class Box: @unchecked Sendable {
    var bundle: GraphExportBundle?
    var refusal: String?
  }
  let box = Box()
  let built = DispatchSemaphore(value: 0)
  Task {
    do {
      box.bundle = try await build()
    } catch {
      box.refusal = error.localizedDescription
    }
    built.signal()
  }
  built.wait()
  if let refusal = box.refusal { fail(refusal) }
  return box.bundle
}

func nodModels(_ wish: NodWish?, in projectPath: String?) throws -> NodModelAnswer {
  phase = "waiting for the list of models"
  framesSent += 1
  switch try exchange.ask(.nodModels(projectPath: projectPath, wish: wish)) {
  case .refused(let reason): fail(GraphcodeCommand.describeModelRefusal(reason))
  case .unknown(let reason): fail(reason, code: ExitCode.ambiguous)
  case .done:
    guard let models = exchange.nodModels else { fail("graphcoded did not name its models") }
    return models
  }
}

func fetchMailbox(_ projectPath: String, _ query: MailboxQuery) throws -> Mailbox {
  phase = "waiting for the mailbox answer"
  guard let mailbox = try ask(.mailbox(projectPath: projectPath, query: query)).mailbox else {
    fail("graphcoded never answered the mailbox request", code: ExitCode.ambiguous)
  }
  return mailbox
}

/// The project as the daemon names it, for the mail renderers' header line — or, on
/// the one path where the open answered with nothing to name it by, as the caller
/// spelled it.
func projectRef(_ opened: LoopGraph?, _ projectPath: String) -> ProjectRef {
  opened?.project ?? ProjectRef(path: projectPath, name: projectPath)
}

/// How the machine that owns `path` is, or `nil` when that is this Mac or nobody says. On a
/// connection of its own, so that a daemon which does not know the question costs a second
/// and nothing else.
func hostLine(for path: String) -> String? {
  guard RemoteDaemons.isServing, RemoteProjectLocation.parse(projectPath: path) != nil,
    let asking = try? DaemonSocketClient(timeout: 1, dialAttempts: 1)
  else { return nil }
  defer { asking.closeConnection() }
  try? asking.send(.announce(capabilities: [ClientCapability.hostsV1.rawValue]))
  let answer = try? asking.waitForEvent {
    if case .hostsChanged = $0 { return true } else { return false }
  }
  guard case .hostsChanged(let hosts) = answer else { return nil }
  return hosts.first { $0.project(path) != nil }?.summary(of: path)
}

func runAndPrintGraph(projectPath: String, _ command: GraphCommand) throws {
  try openProject(projectPath)
  if let graph = try carryOut(command, in: projectPath) {
    print(GraphcodeCommand.render(graph, mailroomReader: mailroomReader))
  }
}

do {
  switch command {
  case .help:
    break

  case .listProjects(let json):
    try sendCommand(.listRecentProjects)
    let event = try client.waitForEvent {
      if case .recentProjectsListed = $0 { return true } else { return false }
    }
    if case .recentProjectsListed(let projects) = event {
      print(json ? GraphcodeCommand.renderJSON(projects) : GraphcodeCommand.render(projects))
    }

  case .status(let projectPath):
    if let opened = try openProject(projectPath) {
      print(GraphcodeCommand.render(opened, mailroomReader: mailroomReader))
      if let line = hostLine(for: opened.project.path) { print("  \(line)") }
    }

  case .listModels(let projectPath, let json):
    if let projectPath { try openProject(projectPath) }
    let models = try nodModels(nil, in: projectPath)
    print(json ? GraphcodeCommand.renderJSON(models) : GraphcodeCommand.render(models))

  case .createNode(let projectPath, let draft, let into, let wish):
    // A loop that fans work out into more loops is the origin of them, and the graph
    // should show that rather than five entry points that appeared from nowhere. `zmx`
    // injects `ZMX_SESSION` into every session it starts and graphcode names sessions
    // after the node id, so when this command is run *from inside a loop* we can work out
    // which loop without the agent having to pass anything. Run from a human's shell there
    // is no such variable, and the node is correctly parentless.
    var attributed = draft
    attributed.createdBy =
      SurfaceRef.nodeID(
        fromZmxSessionName: ProcessInfo.processInfo.environment["ZMX_SESSION"] ?? "")
    var warnings = GraphcodeCommand.createWarnings(for: attributed)
    if let wish {
      try openProject(projectPath)
      let models = try nodModels(wish, in: projectPath)
      if let refusal = models.refusal { fail("node creation refused: \(refusal)") }
      guard let pick = models.pick else { fail("graphcoded named no model") }
      attributed.nodPick = pick
      attributed.modelTier = nil
      warnings += models.warnings.map { "graphcode: \($0)" }
    }
    // On stderr so stdout stays the rendered graph a script may be parsing.
    for warning in warnings {
      FileHandle.standardError.write(Data("\(warning)\n".utf8))
    }
    // Named a composite, and the very same command is addressed at its sub-graph
    // instead — which is what makes the CLI able to build one at all. Without this
    // there was no surface anywhere that could put a loop inside a composite, so the
    // type could be created and never filled.
    let create = GraphCommand.createNode(attributed)
    try runAndPrintGraph(
      projectPath: projectPath,
      into.map { .subGraphCommand(nodeID: $0, command: create) } ?? create)

  case .createEdge(let projectPath, let from, let to, let spec):
    try runAndPrintGraph(
      projectPath: projectPath, .createEdge(from: from, to: to, spec: spec))

  case .stopNode(let projectPath, let nodeID):
    try runAndPrintGraph(projectPath: projectPath, .stopNode(nodeID))

  case .restartNode(let projectPath, let nodeID):
    let before = try openProject(projectPath)
    if let after = try carryOut(.restartNode(nodeID), in: projectPath) {
      print(GraphcodeCommand.render(after, mailroomReader: mailroomReader))
      if let note = GraphcodeCommand.restartNote(nodeID, before: before, after: after) {
        print(note)
      }
    }

  case .openNode(let projectPath, let nodeID, let how):
    guard let opened = try openProject(projectPath) else { fail("\(projectPath) was not shown") }
    if let reason = GraphcodeCommand.refusalToOpen(
      nodeID, in: opened, how: how)
    {
      fail(reason, code: GraphcodeCommand.openRefusedExitCode)
    }
    if how == .check { break }
    try carryOut(.resumeSession(nodeID), in: projectPath)

  case .restartSessions(let projectPath):
    try runAndPrintGraph(projectPath: projectPath, .restartSessions)

  case .deleteNode(let projectPath, let nodeID):
    try runAndPrintGraph(projectPath: projectPath, .deleteNode(nodeID))

  case .sendMessage(let projectPath, let nodeID, let text, let followUp):
    // Attributed the same way `node create` attributes `createdBy`: run from inside a
    // loop, ZMX_SESSION names the sender, and the target sees who's talking.
    let sender = SurfaceRef.nodeID(
      fromZmxSessionName: ProcessInfo.processInfo.environment["ZMX_SESSION"] ?? "")
    try openProject(projectPath)
    let sent = try carryOut(
      .messageNode(nodeID, text: text, from: sender, followUp: followUp), in: projectPath)
    if let waiting = sent.flatMap(GraphcodeCommand.renderWaiting) {
      print(waiting)
      break
    }
    // A follow-up to a busy loop is accepted, not typed: it's in the loop's memory now
    // and its session hears it when it next goes idle — "delivered" would overclaim.
    print(
      followUp
        ? "accepted — typed in when the loop next goes idle" : "accepted — typing it in now")

  case .updateNode(let projectPath, let nodeID, let update):
    // Attributed like `node create`/`node send`: run from inside a loop, ZMX_SESSION
    // names the author — which is also what lets the daemon refuse a loop loosening
    // its own stop condition.
    var attributed = update
    attributed.updatedBy = SurfaceRef.nodeID(
      fromZmxSessionName: ProcessInfo.processInfo.environment["ZMX_SESSION"] ?? "")
    let opened = try openProject(projectPath)
    // The same advice `node create` prints — turning the flag on from `update` is the
    // same surprise. Best-effort: the node must be visible at the top level.
    if let graph = opened {
      for warning in GraphcodeCommand.updateWarnings(
        for: attributed, currentNode: graph.nodes.first(where: { $0.id == nodeID }))
      {
        FileHandle.standardError.write(Data("\(warning)\n".utf8))
      }
    }
    if let graph = try carryOut(.updateNode(nodeID, update: attributed), in: projectPath) {
      print(GraphcodeCommand.render(graph, mailroomReader: mailroomReader))
    }

  case .promoteNode(let projectPath, let nodeID, let promotion):
    // Attributed like `node update` attributes `updatedBy` — which is also what lets
    // the daemon refuse a loop handing itself a stop condition through promotion.
    let promoter = SurfaceRef.nodeID(
      fromZmxSessionName: ProcessInfo.processInfo.environment["ZMX_SESSION"] ?? "")
    try openProject(projectPath)
    if let graph = try carryOut(
      .promoteNode(nodeID, promotion: promotion, promotedBy: promoter), in: projectPath)
    {
      print(GraphcodeCommand.render(graph, mailroomReader: mailroomReader))
    }

  case .memoNode(let projectPath, let nodeID, let text):
    let author = SurfaceRef.nodeID(
      fromZmxSessionName: ProcessInfo.processInfo.environment["ZMX_SESSION"] ?? "")
    try openProject(projectPath)
    try carryOut(.memoNode(nodeID, text: text, from: author), in: projectPath)
    print("noted")

  case .completeNode(let projectPath, let nodeID, let result):
    let reporter = SurfaceRef.nodeID(
      fromZmxSessionName: ProcessInfo.processInfo.environment["ZMX_SESSION"] ?? "")
    try openProject(projectPath)
    let done = try carryOut(.completeNode(nodeID, result: result, from: reporter), in: projectPath)
    if let graph = done,
      let node = graph.nodesAtAnyDepth.first(where: { $0.id == nodeID })
    {
      if node.isResolved {
        print("resolved: \(node.state)")
      } else if node.pendingCompletion != nil {
        print("held: resolves when the loops it created have resolved")
      } else if node.goal?.effectivePredicate != nil {
        print("reported: the goal's predicate decides")
      } else {
        print("not resolved: \(node.state)")
      }
    } else {
      print("reported")
    }

  case .refineNode(let projectPath, let nodeID, let text):
    let refiner = SurfaceRef.nodeID(
      fromZmxSessionName: ProcessInfo.processInfo.environment["ZMX_SESSION"] ?? "")
    try openProject(projectPath)
    try carryOut(.refineNode(nodeID, text: text, from: refiner), in: projectPath)
    print("refined — the next wake works from the new playbook")

  case .rollbackRefinement(let projectPath, let nodeID):
    let requester = SurfaceRef.nodeID(
      fromZmxSessionName: ProcessInfo.processInfo.environment["ZMX_SESSION"] ?? "")
    try openProject(projectPath)
    try carryOut(.rollbackRefinement(nodeID, from: requester), in: projectPath)
    print("rolled back to the previous playbook")

  case .pilotComposite(let projectPath, let nodeID):
    try runAndPrintGraph(projectPath: projectPath, .pilotComposite(nodeID))

  case .armComposite(let projectPath, let nodeID):
    try runAndPrintGraph(projectPath: projectPath, .armComposite(nodeID))

  case .mailroomPost(let projectPath, let topic, let text):
    // Attributed like `node send`: run from inside a loop, ZMX_SESSION names the
    // sender and readers see who posted; from a human's shell there is no variable
    // and the note reads as from "a human" — which is exactly the human's voice on
    // the board.
    let author = SurfaceRef.nodeID(
      fromZmxSessionName: ProcessInfo.processInfo.environment["ZMX_SESSION"] ?? "")
    try openProject(projectPath)
    if let graph = try carryOut(
      .mailroomPost(text: text, topic: topic, from: author), in: projectPath)
    {
      print(
        GraphcodeCommand.renderWaiting(graph)
          ?? GraphcodeCommand.renderPosted(graph, topic: topic))
    }

  case .mailroomInbox(let projectPath, let headlines, let mark, let json, let full):
    // Attributed like `node send` — and required, the one place an mailroom verb
    // refuses a human shell up front: the cursor is the calling loop's, so with no
    // ZMX_SESSION there is nobody to advance it for, and the daemon's refusal would
    // arrive only after the round trip. Reading without a cursor is `mail list`.
    let reader = SurfaceRef.nodeID(
      fromZmxSessionName: ProcessInfo.processInfo.environment["ZMX_SESSION"] ?? "")
    guard let reader else {
      fail(
        "mail inbox needs a loop identity — run it from inside a loop's session "
          + "($ZMX_SESSION); a human reading the board wants `graphcode mail list`")
    }
    let opened = try openProject(projectPath)
    if mark {
      // The quiet sync: everything marked read, nothing printed — the backlog is not
      // the loop's problem any more, and the one line says the cursor actually moved.
      // Still page by page through the mailbox, headlines only: a cursor moves only
      // through mail that was handed over, so "everything" is walked, not jumped to.
      var mailbox: Mailbox?
      repeat {
        mailbox = try fetchMailbox(
          projectPath,
          MailboxQuery(
            selection: .unread(reader: reader), fullBodies: false, advanceCursor: true))
      } while (mailbox?.remaining ?? 0) > 0
      if let highest = mailbox?.highestDeliveredID {
        print("marked read up to #\(highest)")
      } else if (mailbox?.digest.latestID ?? 0) == 0 {
        print("marked read — the room is empty")
      } else {
        print("marked read — nothing was unread")
      }
    } else {
      // One request does both halves: the daemon hands over a page of unread posts
      // and moves the cursor to the highest one *in that page*, in the same actor
      // turn — so nothing can land between the read and the mark and be marked read
      // unseen, and a backlog longer than a page stays unread past it. `fullBodies`
      // nil leaves the triage to the room: a loop cannot know how much mail it has
      // before reading it, and the first inbox of a loop born after a busy week is
      // the whole room. `--json` and `--full` insist on every body, `--headlines` on
      // triage lines.
      let fullBodies: Bool? = json || full ? true : headlines ? false : nil
      let mailbox = try fetchMailbox(
        projectPath,
        MailboxQuery(
          selection: .unread(reader: reader), fullBodies: fullBodies, advanceCursor: true))
      if json {
        print(GraphcodeCommand.renderMailroomJSON(mailbox))
      } else {
        print(
          GraphcodeCommand.renderMailroom(
            mailbox, project: projectRef(opened, projectPath), unread: true,
            headlines: headlines))
      }
    }

  case .mailroomRead(let projectPath, let postID):
    // Read-only: no cursor moves — the deep-read half of `inbox --headlines` triage,
    // priced at one line of context per post a loop actually decides to care about.
    try openProject(projectPath)
    let mailbox = try fetchMailbox(projectPath, MailboxQuery(selection: .post(id: postID)))
    guard let post = mailbox.posts.first else {
      fail(
        "no post #\(postID) on this board — `graphcode mail list \(projectPath)` "
          + "shows the ids that exist")
    }
    print(GraphcodeCommand.render(post))

  case .mailroomList(let projectPath, let search, let json):
    // Read-only: no cursor moves. This is the human's window onto the room; `inbox`
    // is the loop's. `--search` filters what is shown, never what is remembered, and
    // every body comes whole — a human asked to see the room, not to have it triaged.
    let opened = try openProject(projectPath)
    let mailbox = try fetchMailbox(
      projectPath, MailboxQuery(selection: .board, search: search, fullBodies: true))
    if json {
      print(GraphcodeCommand.renderMailroomJSON(mailbox))
    } else {
      print(
        GraphcodeCommand.renderMailroom(
          mailbox, project: projectRef(opened, projectPath), unread: false, search: search))
    }

  case .mailroomWatch(let projectPath, let on, let topic):
    // Attributed like `node send` — and required like `sync`: the subscription is
    // the calling loop's, because the mail is delivered to a session, not a shell.
    let watcher = SurfaceRef.nodeID(
      fromZmxSessionName: ProcessInfo.processInfo.environment["ZMX_SESSION"] ?? "")
    guard let watcher else {
      fail(
        "mail watch needs a loop identity — run it from inside a loop's session "
          + "($ZMX_SESSION); the mail is delivered to the loop that watches")
    }
    try openProject(projectPath)
    try carryOut(.mailroomWatch(on: on, topic: topic, from: watcher), in: projectPath)
    if on {
      print(
        topic.map { "watching '\($0)' — matching posts are typed in when the loop goes idle" }
          ?? "watching all posts — they are typed in when the loop goes idle")
    } else {
      print("stopped watching")
    }

  case .reap, .listWorkspaces:
    break  // handled before the daemon dial above

  case .usage(let projectPath):
    // Refresh first: usage is pulled on demand rather than polled, so printing without
    // asking would show whatever was last read, which could be nothing at all.
    try openProject(projectPath)
    try sendCommand(.graphCommand(projectPath: projectPath, command: .refreshUsage))
    let event = try client.waitForEvent {
      if case .graphChanged = $0 { return true } else { return false }
    }
    if case .graphChanged(let graph) = event {
      print(GraphcodeCommand.renderUsage(graph))
    }

  case .exportNode(let projectPath, let nodeID, let output, let includeChildren):
    guard let graph = try openProject(projectPath) else { fail("Could not load graph") }

    // Async behind a semaphore, the `importNodes` pattern in reverse: a remote
    // project's sessions are fetched from its host over ssh, and a loop whose fetch
    // fails is exported without one — the count printed last is what actually rode.
    let persistence = ProjectPersistence(baseDirectory: SupportDirectory.url)
    guard
      let bundle = awaitBundle({
        try await persistence.createExportBundle(
          for: [nodeID],
          from: graph,
          projectPath: projectPath,
          includeChildren: includeChildren,
          createdBy: ProcessInfo.processInfo.environment["USER"]
        )
      })
    else { fail("Could not create export bundle") }

    guard let zipPath = bundle.writeToZip(at: output) else {
      fail("Could not write ZIP file to \(output)")
    }

    print("Exported to \(zipPath)")
    print("Nodes: \(bundle.manifest.contents.nodeIDs.count)")
    print("Memory logs: \(bundle.memoryByNodeID.count)")
    print("Sessions: \(bundle.sessionsByNodeID.count)")

  case .exportGraph(let projectPath, let output):
    guard let graph = try openProject(projectPath) else { fail("Could not load graph") }

    let persistence = ProjectPersistence(baseDirectory: SupportDirectory.url)
    guard
      let bundle = awaitBundle({
        try await persistence.createFullGraphExportBundle(
          for: graph,
          projectPath: projectPath,
          createdBy: ProcessInfo.processInfo.environment["USER"]
        )
      })
    else { fail("Could not create export bundle") }

    guard let zipPath = bundle.writeToZip(at: output) else {
      fail("Could not write ZIP file to \(output)")
    }

    print("Exported full graph to \(zipPath)")
    print("Nodes: \(bundle.manifest.contents.nodeIDs.count)")
    print("Edges: \(graph.edges.count)")
    print("Memory logs: \(bundle.memoryByNodeID.count)")
    print("Sessions: \(bundle.sessionsByNodeID.count)")

  case .importNodes(let projectPath, let fromZip, let asChildOf):
    guard let bundle = GraphExportBundle.readFromZip(at: fromZip) else {
      fail("couldn't read an export bundle from \(fromZip)")
    }

    let host: String?
    do {
      host = try HostedTransfer.owner(ofProjectPath: projectPath)
        .map(HostedTransfer.displayName(of:))
      if let host, let graph = try openProject(projectPath) {
        try HostedTransfer.checkSize(
          of: bundle.importRequest(asChildOf: asChildOf), into: graph, host: host)
      }
    } catch let error as HostedTransferError {
      fail(error.localizedDescription)
    }

    // Re-identified here so any carried sessions install under the fresh ids before
    // the request goes out; the daemon still performs the graph merge — it owns the
    // live graph, and a client that wrote the graph file itself had its import
    // clobbered by the daemon's next save. Same verdict pattern as `node send`: an
    // error event means refused, the changed graph means it landed. Async behind a
    // semaphore, the `reap` pattern: a remote target's sessions are delivered over
    // ssh, and the delivery has to finish before the daemon can ensure the loops.
    final class PreparedBox: @unchecked Sendable {
      var value: (request: GraphImportRequest, resumingSessions: Int)?
    }
    let box = PreparedBox()
    let prepared = DispatchSemaphore(value: 0)
    Task {
      box.value = await bundle.preparedImportRequest(
        asChildOf: asChildOf, projectPath: projectPath)
      prepared.signal()
    }
    prepared.wait()
    guard let (request, resumingSessions) = box.value else {
      fail("the bundle contains no loops")
    }
    let imported: LoopGraph?
    if let host {
      let confirming = try DaemonSocketClient(timeout: HostedTransfer.confirmationSeconds)
      defer { confirming.closeConnection() }
      do {
        imported = try HostedTransfer.deliver(
          request, as: .importNodes(request), toProjectPath: projectPath, host: host,
          over: confirming)
      } catch let error as HostedTransferError {
        fail(error.localizedDescription, code: ExitCode.ambiguous)
      }
    } else {
      try openProject(projectPath)
      imported = try carryOut(.importNodes(request), in: projectPath)
    }
    if let graph = imported {
      // The count of sessions actually installed — on this machine or, for a remote
      // target, delivered to the host over ssh — not of sessions the bundle carried.
      print(
        "imported \(bundle.graphSnapshot.nodes.count) loop(s) "
          + "and \(bundle.graphSnapshot.edges.count) edge(s) with fresh identities"
          + (resumingSessions == 0
            ? "" : "; \(resumingSessions) will resume their exported conversations"))
      print(GraphcodeCommand.render(graph, mailroomReader: mailroomReader))
    }
  }
} catch DaemonSocketClient.ClientError.timedOut {
  // Reached only if the daemon accepted the command and then never broadcast anything —
  // so the useful thing to say is that the command may well have been applied, rather
  // than implying it failed — and *where* it was waiting, with the numbers that find
  // this run in graphcoded.log.
  fail(
    GraphcodeCommand.renderTimeout(
      phase: phase, elapsed: Date().timeIntervalSince(startedAt),
      pid: ProcessInfo.processInfo.processIdentifier, framesSent: framesSent),
    code: ExitCode.ambiguous)
} catch FramedMessageIO.IOError.connectionClosed {
  // graphcoded went away mid-exchange — a restart landing between the write and the
  // broadcast. Whether it applied the command first is not knowable from here, and the
  // mutating verbs are not idempotent, so this says "check" rather than "retry".
  fail(
    """
    graphcoded closed the connection before answering. The command may still have been \
    applied — check with `graphcode status` rather than re-running it.
    """, code: ExitCode.ambiguous)
} catch {
  #if os(Windows)
    if DaemonSocketClient.isAmbiguousConnectionClose(error) {
      // The Windows transport uses its own error type for the same ambiguous mid-exchange
      // close that Unix reports through FramedMessageIO.
      fail(
        """
        graphcoded closed the connection before answering. The command may still have been \
        applied — check with `graphcode status` rather than re-running it.
        """, code: ExitCode.ambiguous)
    }
  #endif
  fail("\(error)")
}
