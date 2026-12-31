# Remote daemons, phase 3: features keep working on a host's project

Read `remote-daemons.md` and `remote-daemons-phase2.md` first. Once a host owns a project,
everything a person can do with that project today must still work from the Mac, or be
refused with a clear reason while the host is away. Nothing may fail silently.

## Areas

1. Settings the daemon reads: how a host gets them, and which are the host's own.
2. Followed templates.
3. Summary boards.
4. Import and export of a project or a loop.
5. Attachments and prompt images.
6. More than one workspace on the Mac.
7. "Delete Loops" on a host's project, refused today.
8. App panes: connecting to a host's session must not replace the host's own CLI.

## Rules

- With the flag off and nothing handed over, behaviour and v1 reply bytes stay the same.
- New commands go only to a host that listed the capability for them; an older host is
  refused in words, never sent something it cannot read.
- What a host sends is untrusted: validate sizes, names and paths. Files that travel are
  size limited, checked by hash, and never leave the project's own folder on arrival.
- Secrets in settings never travel. List every setting and say for each: sent, host's own,
  or not relevant.
- The IPC folder is compiled without `Remote` on Windows; wire types there need only
  Foundation. Build the contracts package before opening a pull request.

## Order

First a survey, with file and line, of what each area does today for a host's project and
what breaks, plus the smallest design for each. It is added below and reviewed before any
code. Then one small pull request per area.

---

# Survey and design (approved 2026-12-25)

From reading the code; nothing here was run. Line numbers are of `c6718c29`, except those of
`ProjectRegistry.swift` and `ProjectHub.swift`, which are of `f0fb2a5f` (phase 2). "Host's
project" means one in the Mac's `remote-delegated.json`. Kit paths are below
`GraphcodeKit/Sources`, app paths below `graphcode/Sources`.

## What decides most of it

- On the host the project is a local folder. Its daemon takes every local branch, with the
  host's `~/.graphcode`: its `settings.json`, templates, flag files and memory folder.
- The Mac runs no store for it. Whatever the app or the CLI reads from the Mac's own disk is
  missing, or is the copy from before the handover.
- The app speaks v1. `OrchestratorClient.send` (287) returns once the bytes are written, and a
  refusal comes later as an `errorOccurred` that names no command. So the app takes a refused
  import, or a refused "Delete Loops", for one that worked.
- One v2 message holds 1 MiB. A larger command is refused (`Remote/HostLink.swift:217`), and a
  graph that outgrows it can no longer be shown on the Mac (472).

| Area | On a host's project today | Result |
| --- | --- | --- |
| 1 Settings | Host has no `settings.json`, so it uses defaults | Silently wrong |
| 2 Templates | Home templates are on the Mac | Loop keeps its old text, card says the file is gone |
| 3 Boards | Work, but are off by default | Silently off, existing boards are cleared |
| 4 Export | Memory is read from the Mac's disk | Silently old or empty |
| 4 Import | Reaches the host up to 1 MiB | Over it, the app still shows success |
| 5 Images | Arrive, in the folder of the Mac's name | Agent may be denied the folder; left behind on delete |
| 6 Workspaces | Second workspace cannot connect | Refused, but it cannot say who is connected |
| 7 Delete Loops | Refused | App has already removed the row |
| 8 Panes | Pane delivers the Python CLI; attended loops start in the pane | CLI fixed in phase 4; attended loops cannot be opened there |

## 1. Settings

**Today.** `GraphcodeSettingsStore.load` reads `<support>/settings.json` at each use and answers
defaults without one. Before a handover the Mac's settings governed these launches. After it
the host's do: `ProjectRegistry.swift` 2032 to 2051, `ZmxSessionLauncher.swift` 1525 and 1717,
`Sessions/CLISessionBackend.swift:215`, `Sessions/SummaryModelWriter.swift`,
`Domain/SessionBriefing.swift`. Somebody who chose stricter permissions than the defaults gets
the defaults, which allow more. That makes this the most urgent area.

| Setting | Verdict | Why |
| --- | --- | --- |
| `claudePermissionMode`, `copilotPermissions`, `codexApprovals`, `openCodePermissions`, `piProjectTrust`, `antigravityPermissions` | Sent | Decide each launch |
| `copilotPreferredVersion` | Sent | Launch argument. The host checks it with `normalizedCopilotPreferredVersion` |
| `defaultBackend` | Sent; `nod` only with `nod` below | Loops made by the CLI. Without Nod the host keeps its own |
| `autoSelectsModel` | Sent | Model of each launch |
| `briefsSessionsAboutTheGraph` | Sent | Launch text |
| `endsResolvedSessionsAfterMinutes` | Sent, 0 to 10080 | The host's daemon ends the sessions |
| `daemonHeartbeatEnabled`, `mailroomEnabled` | Sent | The host's store enforces them |
| `summarisesLoops`, `summaryUsesModel`, `visualisesSummaries` | Sent | Area 3. The last two spend the host login's money, as the loops do |
| Flag file `session-naming.on` | Sent as a yes or no | `GraphStore.swift` 1301, 1451, 2235, 2969, 5697 |
| `defaultModelTier` | Not relevant | Only the app reads it, for a new loop's form |
| `worktreePolicies` | Not relevant | Only the app reads it, and its keys are the person's folders |
| `showsActivityStrip`, `betaUpdates` | Not relevant | App only |
| `keepsMacAwakeWhileLoopsRun` | Not relevant | A host's loops do not need the Mac awake, and without a store they no longer hold it |
| `keepsLinuxHostsUpToDate` | Not relevant | The Mac updates its hosts; a host updates nobody |
| `nod`: `modelsByLoopType`, `levelsByLoopType`, `contextsByLoopType`, `compositeChildModel`, `goalEvaluatorModel`, `shell`, `network`, `editsInWorktree`, `editsOutsideWorktree`, `messagesOtherLoops`, `spendCapUSD`, `instructions` | Sent while Nod is on, to a host that lists `nod.v1` | What Nod may do. That it is there is Nod's switch on the host. A missing or unknown rule is the strict one. The models are those kept for GitHub Copilot, also when the Mac's default is another engine |
| `nod.tokenCap` | Never sent | Only for services that report tokens instead of dollars, which no host offers |
| `nod.engine`, `nod.engineID`, `nod.loopEngineID` | Never sent | A host offers GitHub Copilot only, with its own sign-in |
| `nod.lastPicked`, `nod.savedStarts`, `nod.savedContexts` | Never sent | They can name another provider. A host drops its own, so that nothing there wins over the Mac. The levels and sizes saved with Copilot's models go as `levelsByLoopType` and `contextsByLoopType` |
| `nod.shellAllowlist`, `nod.projectAllowlists`, `nod.disabledMCPServers` | Never sent | The host's own, and free text that may hold a secret |
| Nod's `ramp.on`, `multiplex.on` | Not sent as files | `nod` above; the Mac's own codespace connections |
| `remote-daemons.on`, `host-daemon.on` | Host's own | Written by host setup |
| Backend logins, API keys, `PATH`, anything in the keychain | Host's own | Never read, never sent |

There is no credential among the settings that are sent. They are a fixed list of fields, not
the file, so a field added later stays on the Mac until somebody adds it here. A test fails
when `GraphcodeSettings` or `NodSettings` has a field that is in no list.

**Design.**
- `DaemonCommand.hostSettings(HostSettings)`, for hosts that list `settings.v1`. The fields are
  optional strings, numbers and booleans, so a value the host does not know is skipped and
  logged instead of failing the rest. At most 16 KiB.
- The Mac sends them when the link is ready, before it opens projects, and when their hash
  differs on the hub's 10 second pass. Nothing is queued: after a break the current ones go.
- The host keeps them durably in `settings-from-mac.json`. `GraphcodeSettingsStore.load` lays
  them over `settings.json` only where `host-daemon.on` exists. The host's own file is never
  written. The Mac's value wins, as it does today for a remote project.
- For the permission fields a skipped value must not fall back to a default that allows more:
  the host then uses the strictest mode it has for that backend, and says so.
- The handover sends the settings before the host's daemon opens the project, so that no loop
  starts there with the defaults.
- Older host: the project opens and works, and the project's settings page says "HOST runs its
  own graphcode settings; update graphcode there to use yours". While the host is away it says
  that changes arrive when HOST can be reached. Both come from a small status file the Mac's
  daemon writes, since a new event would break older apps.
- Four refusals name `~/.graphcode/settings.json` (`GraphStore.swift` 1289, 3151, 3294, 3333).
  On a marked host they say "in Settings on the Mac" instead.
- `nod` on a host's project is refused in words at creation while the Mac has Nod off or its
  files have not arrived (`NodAvailability`).
- `nod` on a project that the Mac runs over ssh is refused, and the app offers the window that
  hands the project over. A machine that can never take one (`HostRefusal.isForGood`) is written
  to `unfit-hosts.json` on the Mac and gets the reason alone. With Nod off nothing is written or
  asked for this.

### GraphCode Nod's chat

- `DaemonCommand.nod(projectPath, nodeID, request)`, for hosts that list `nodChat.v1`. The app
  asks its own daemon, which passes it over the link it has. An older host is never sent it.
- The Mac's daemon passes it on only for the app itself, which it knows by its signature. A
  program on a host reaches that daemon through `hub.sock`, and may not read a chat of another
  host or answer what it asks.
- A request names a loop, never a path. The host answers only for a Nod loop of that project and
  only while Nod is on.
- `events` returns bytes of the loop's log from a place on, at most 512 KiB at once, with the
  log's first record as its name. Another name means another log, which starts again at 0. A
  record longer than one answer comes in several, up to 32 MiB.
- `command` has an id. The host writes it down before it carries the command out, keeps the last
  200 and their outcomes in `from-mac.json`, and never does one twice. One whose outcome was lost
  in a crash is answered `unknown`; the chat says so and keeps the text. At most 256 KiB.
- `file` takes a file for a message in pieces, up to 20 MB each and 1 GB for one loop, into the
  loop's own `attachments`. The app sends only files a person added to that message.
- "Always allow" goes into the host's own list, for that project.
- `card` returns what a card on the canvas shows.

## 2. Followed templates

**Today.** A timed or composite loop reads its template again at each run
(`GraphStore.resolvedForLaunch` 780, `resolveCompositeFollow` 871) from the project's
`.graphcode/templates` and `<support>/templates` (`TemplateStorage.swift:61`). The Mac cannot
read the first for a remote project; the host can, which is a gain. The second is on the Mac, so
on the host a timed loop keeps its text and is marked `missing`, and a composite does nothing.

**Design.**
- `DaemonCommand.followedTemplates(projectPath, [file])`, for hosts that list `templates.v1`:
  the whole set each time, only home templates that a loop of this project follows, each with
  id, file name, text and SHA-256. At most 50 files, 256 KiB each, 768 KiB together.
- Sent when the project opens and when the set's hash changes, on the same 10 second pass.
- The host checks sizes and hashes and stores them by project as `<id>.md` in
  `templates-from-mac/`. The sent file name is only shown, never used as a path. They are
  looked up last, after the project's own and the host's home.
- Mac away: the host uses the last set it got. Template deleted on the Mac: it leaves the set,
  and the card says `missing`, as today.
- Too large, or an older host: the loop keeps its text, the card's warning stands, and the
  status file of area 1 has the real reason.

## 3. Summary boards

**Today.** Summaries and boards are part of `LoopNode`, so they already reach the Mac. Claude,
Codex and Copilot summaries are read on the host from local files instead of over ssh
(`ClaudeSessionLog.swift:224`, `CodexSessionLog.swift:294`, `CopilotSessionLog.swift:439`),
which is cheaper. Only the switches are missing: with them off, `refreshSummary` (1978) and
`refreshBoards` (2037) clear what is there.

**Design.** Area 1 is the fix. This area adds a test that a host with the sent switches keeps
and draws boards and that one without them behaves as now. The model call uses the host's CLI
and login; when that fails, the plain summary stays, as on a Mac.

## 4. Export and import

**Export today.** The app (`ProjectFeature+Transfer.swift` 193, 197) and the CLI build the bundle
themselves. The graph is the last one shown, conversations come over ssh and are right, but
memory comes from the Mac's disk (`ProjectPersistence+Export.swift:234`): old or empty. With the
host away, conversations are left out without a word.

**Export design.** For a host's project memory is read over the same kind of ssh call as the
conversations, from the folder of the host's name: for each loop its id, length, SHA-256 and
`LOG.txt`, at most 1 MiB a loop and 16 MiB together, ids checked against the graph. If the host
cannot be reached, or a loop's memory fails its check, the export is refused: "HOST cannot be
reached, so its loops' memory cannot be exported". A Mac's own remote project exports as today.

**Import today.** Conversations are installed on the host over ssh first, then `importNodes`
goes through the hub. That works up to 1 MiB. Over it the hub refuses, the conversations are
already installed, and the app shows the import as done (138 to 146) beside an error text that
does not say what it belongs to.

**Import design.** Before anything is installed, the client measures the request and the graph
that would result. Over 768 KiB, the limit the handover uses, it refuses: "This bundle is N KB.
A project that HOST runs takes at most 768 KB at a time; export fewer loops". After sending, the
app reports success only when the new loops appear in the project's graph. If an error or no
answer comes within 30 seconds, it says that the import may have happened and to look first.
Retry in the app starts over with new ids today, which could add the loops twice. After an
unknown outcome it sends the same prepared request again, and the host refuses ids it has.

The checked transfer commands stay refused for every remote project, as today
(`ProjectRegistry.swift:1810`). They serve the Windows app.

## 5. Attachments and prompt images

**Today.** `RemoteAttachmentUpload` (38, 104) copies an image over ssh, 10 MB at most and
checked by SHA-256, into `~/.graphcode/memory/<slug of the Mac's name>/<loop>/attachments`. The
host's daemon uses the slug of its own path, so deleting the loop leaves the images. And
`ZmxSessionLauncher.workspacePaths` (1826) grants a loop's memory folder only for a remote path,
which the host does not have. So a Copilot or Codex loop started there may be denied an image
pasted later.

**Design.** `attachmentsDirectory`, `request` and `removalInvocation` take the project's name on
the host from `DelegatedProjects` when it has one. Draft images, pasted images and discarding a
draft all go through these. If the list is unreadable or the host's name is not known yet, the
upload is refused in words. On a marked host `workspacePaths` grants the loop's memory folder,
as it does for a remote project today. Images from before the handover keep their absolute
paths, which are granted one by one already (1844). When a loop is deleted, the host also
removes the folder of the Mac's name, which it knows from `hub-names.json`. A host that is away
is already refused in words.

## 6. More than one workspace

**Today.** Each workspace has its own daemon, `hub-id` and delegated list; a host has one daemon
and one `hub.sock`. The second workspace gets "another Mac, or another graphcode workspace on
this one, is already connected to HOST" (`HostLink.swift:561`). Its own, not handed over,
projects on that host are worse off: their loops reach the host's daemon, which does not know
the project and says so in words that do not help.

**Design.** One workspace at a time for each host, refused in words:
- `HostTunnelDial.prepareCommand` prints the id in `hub.owner` with `taken`. The Mac compares it
  with the `hub-id` files of `Workspace.all()` and names the workspace, or says "another Mac".
  The id must be a UUID; otherwise today's sentence stays.
- The handover's check refuses while another workspace on this Mac has a project on that host,
  and names it. Adding a project on a host that another workspace has a handed-over project on
  is refused the same way. Both read the other workspaces' lists and change nothing.
- Sharing one host between workspaces needs a hub that serves several, which is not proposed.

## 7. Delete Loops

**Today.** Refused (`ProjectRegistry.swift:1597`), while the app has removed the row and the
recent entry before it sent the command (`AppFeature.swift` 444 to 449). The project comes back
at the next start.

**Design.** The hub sends the existing `deleteProjectGraph` to the host. Every host that lists
`relay.v1` knows it, so no capability is needed. The host does what a Mac does for its own
project: ends the sessions, removes memory, deletes the graph.
- While the host is away it is refused with the reason. It is never saved for later: loops may
  have been added by then.
- After the host's answer the Mac deletes `hosted/` for it, messages waiting for it, and its own
  graph from before the handover. That last one matters: taken off the list, the project would
  otherwise come back with its old loops and start them.
- **The project stays on the list, and the host stays its owner.** Opening the folder again gives
  an empty graph run by the host. Going back to the Mac is the rollback of phase 4. So this area
  never changes an owner.
- Answer lost: "HOST may have deleted the loops; open the project to see". Repeating is safe.
- For a host's project the app removes the row only when the project is gone from the
  `recentProjectsListed` that answers it. Until then the row stays and the error is shown.

## 8. App panes

**The CLI, today.** Each pane runs `remoteDeliveryScript` first
(`GhosttyTerminalView+Remote.swift:38`), which writes the Python client to
`~/.graphcode/bin/graphcode`. Phase 4 made that a read-only file and lets the installer skip it
on a marked host. It still writes `.shim-stamp` and a briefing nobody reads.

**Attended loops, today.** The daemon never starts a turn-based loop or a sketch; the Mac's pane
does (`restoreScript` 250), with the Mac's settings, briefing and names. After a handover that
would be a second launcher, so phase 4 stops it with "Another machine runs this project now".
The host's daemon does not start it either, because it expects a pane to
(`platformPanesLaunchAttendedSessions`, `GraphStore.swift:142`). **So a turn-based loop whose
session is not running cannot be opened at all on a host's project.**

**Design.**
- For a host's project the pane delivers nothing and launches nothing. It attaches, or waits.
- `platformPanesLaunchAttendedSessions` becomes true on macOS only. No Linux pane launches a
  session, and Windows already works this way. `resumeSession` then starts the loop on the
  host, with the host's claim and its check for a session that has ended.
- Who sends it: the pane's script on the host, through the host's own CLI, with a new verb
  `graphcode node open <project> <loop>`. Every new attempt asks again, so it also works after
  the host was away or restarted, without the app keeping track. The app's one message on
  opening (`AppFeature.openNode` 749) would be lost while the host is away.
- An older host CLI refuses the verb. The pane shows "Update graphcode on HOST to open this
  loop here" and tries again only on Enter.
- A stopped loop is not started: the pane says so and stays, and Enter asks again. The app
  takes a pane that ends for a loop that finished, so none that cannot open its loop ends.
- Flag off and nothing handed over: the pane's script stays byte for byte the same. A test
  compares it.

## Pull requests

| # | Content | Needs the Hub's files |
| --- | --- | --- |
| 1 | Area 5: images go to the host's folder | No |
| 2 | Area 4: export from the host, import limits, honest result in the app | No |
| 3 | Area 8: pane delivers and launches nothing, Linux daemon starts attended loops | `main.swift`, for the verb |
| 4 | Area 1, host side: wire type, stored file, strict fallback, the list test | `ProjectRegistry.swift`, one case |
| 5 | Area 1, Mac side: sending, status file, wording; area 3's test | `HostLink.swift`, `ProjectHub.swift` |
| 6 | Area 2: templates | Same as 4 and 5 |
| 7 | Area 7: Delete Loops | `ProjectRegistry.swift`, `ProjectHub.swift` |
| 8 | Area 6: naming the other workspace; removing the old image folder (area 5) | `HostLink.swift` wording, `ProjectRegistry.swift` |

1 and 2 can start at once. The rest waits for phase 2 on main; 3 also for phase 4's pane check.
**No project should be handed over by a person before 4 and 5 are in**, because of the
permission defaults.

## Decisions (2026-12-25)

The design is approved with these answers to its five questions, and these conditions.

1. Settings for the host's whole daemon: accepted. If the host already runs projects of its
   own, the handover's confirmation names them and says that this Mac's settings, permissions
   included, will apply to them too. Nothing is sent before that is confirmed.
2. The handover refuses a host that lacks `settings.v1`: yes. No handover before pull requests
   4 and 5 are in; that is a hard rule for the release order too.
3. Delete Loops keeps the host as owner of an empty project: accepted. The Mac deletes its own
   earlier copy only after the host's answer, never after a lost one.
4. `graphcode node open`: yes, asked for by the pane. The app must not keep track of it.
5. Handover takes both refusals of area 6 into its check. HostFeatures supplies one function
   that answers which workspace uses a host; Handover calls it.

### Conditions

- Area 8: `platformPanesLaunchAttendedSessions` changes for a marked host. For a Linux daemon
  without the mark, prove what happens today before changing it, and that creating or loading a
  turn-based loop or a sketch never starts it by itself. Only `node open` or a person does.
- Area 1: on a missing or unreadable permission field the strictest mode counts, also before
  the first settings have arrived. A loop that waits because of it says why.
- Area 4: an import whose answer is lost is never reported as done.
- Wire types live in the IPC folder with Foundation only.
