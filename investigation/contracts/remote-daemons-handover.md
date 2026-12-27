# Handover and rollback: design of part 4c

Status: approved with the decisions at the end, which win over the text above them. The steps
are built and tested against fakes; nothing is measured on real daemons yet. Scope is in
`remote-daemons-phase4.md`. "Hub" is the code on `feat/remote-daemons-hub`.

## Principles

- The ownership record on the host decides. The one moment that matters is the `own` step.
  Before it a handover can be undone; after it, it only goes forward.
- One file on the Mac per project, `<support dir>/handover/<SHA-256 of the Mac's name>.json`:
  direction, two attempt ids (fence, own), the numbers expected, the host's path, the
  manifest's hash, the step, whether it is undoing, and the last failure in words. It is
  written with `DurableFile` before the step starts. A damaged file is kept and reported, and
  the project stays frozen.
- So the file says "this step may have run". Every step can be repeated, and resuming means
  running the recorded step again.
- While neither side is known to be the owner, neither side acts.

## Handover, Mac to host

`n` is the number on the host at the start, 0 without a record.

| # | Step | What it does | After a kill or a cut link here | Undo |
| --- | --- | --- | --- | --- |
| 1 | check | A person confirmed the warning. Host can run the daemon, folder exists, owner is the Mac, no other handover, graph as the host will name it is at most 768 KiB, host's daemon knows `settings.v1`, no other workspace of this Mac uses the host. The confirmation names the projects the host already runs, since this Mac's settings will apply to them; one that was not named is refused. Changes nothing | Mac owns, working | Forget the file |
| 1b | host files | GraphCode's files are installed on the host and nothing is started, so a slow copy does not keep the project frozen. They must be exactly this Mac's version, and the step says so when they are not | Mac owns, working | Stay there; nothing runs them |
| 2 | freeze | The Mac holds new commands, stops polls, sweeps and launches, waits for dials under way, saves the graph with its queued mail durably | Mac owns, frozen. It is still frozen after a restart | Thaw, deliver what was held |
| 3 | fence | `own mac`, `n` to `n+1`, and the Mac does not note the new number. Every launch script of every updated Mac now finds itself outdated, and the host's daemon finds `theirs(mac)` | No updated Mac and no host daemon can launch; a released one still can, hence the warning. Sessions keep running | Note `n+1` as seen, or remove the record if `n` was 0 |
| 4 | copy | Graph and Mailroom under the host's name, and each loop's memory folder, into `~/.graphcode/handover/<attempt>/` on the host | As 3, plus a folder nobody reads | Delete that folder |
| 5 | compare | The host hashes what it has. The Mac hashes its own files again, and checks that the copied graph, translated back, equals its own | As 4 | As 4 |
| 6 | install | On the host, moves the copy into `projects/` and `memory/`. What was there goes to `replaced/` | As 3. The fence keeps the host's daemon away from it | Put `replaced/` back |
| 7 | service | Install and start the host's daemon if it has none | As 3 | Remove it, if this handover started it |
| 7b | settings | This Mac's settings go to the host's daemon, which keeps the ones it had. Asked once here, where it can still be waited for in peace, and again right before `own`, because the connection may be another one by then and afterwards the host may open the project by itself | As 3 | Nothing: a host that had a daemon had this Mac's settings already, and any other loses its daemon |
| 8 | **own** | `own host`, `n+1` to `n+2` | **Unknown until read.** The Mac stays frozen and asks again with the same attempt id | None from here on |
| 9 | release | Note `n+2`, put the project on the delegated list with the host's path, `followHosts` | Host owns. The Mac shows it or is still frozen, and never acts | |
| 10 | start | The host opens the project and adopts its sessions by name. Wait until it answers with this graph | Host owns; see question 3 | |
| 11 | deliver | Held messages go to the host with their ids, then new ones may pass. See "Order over the switch" | Host owns. Repeats are recognised by id | |
| 12 | finish | Delete the staging folder. The Mac's own copy stays | Host owns | |
| 13 | close | The host marks the attempt as over, then the Mac deletes its file | Host owns | |

## Rollback, host to Mac

`m` is the number on the host at the start.

| # | Step | What it does | After a kill or a cut link here | Undo |
| --- | --- | --- | --- | --- |
| 1 | reach | Wait for the host and say so. Nothing is frozen, the host keeps working, and a person may cancel | Host owns, working | Forget the file |
| 2 | hold | The Mac holds new commands, and the outbox is sent to the host until none of this project's are left | Host owns, working | Deliver what was held |
| 3 | freeze | A freeze file on the host. Its daemon holds commands, stops polls and launches, saves durably and confirms with the graph's hash | Host owns, frozen, also after its daemon restarts | Remove the freeze file |
| 4 | copy | Graph, Mailroom and memory into the Mac's `handover/<attempt>/`. Names, sizes and paths are checked: they come from another machine | As 3 | Delete that folder |
| 5 | compare | As above, the other way | As 3 | As 4 |
| 6 | install | Moves the copy into the Mac's own files; the old copy goes to `replaced/`. The list still keeps the Mac from opening them | As 3 | Put `replaced/` back |
| 7 | **own** | `own mac`, `m` to `m+1` | **Unknown until read.** Both stay frozen | None from here on |
| 8 | take | Note `m+1`, then take the project off the list, `followHosts` | Mac owns. Until the number is noted its launches are refused | |
| 9 | start | The Mac's store opens and adopts the sessions | Mac owns | |
| 10 | deliver | Messages the Mac held reach its store with their ids, and the Mac works normally, also when the host has gone away again | Mac owns | |
| 11 | let go | The host forgets the project, its pair in `hub-names.json` and the freeze file, and sends what it held. Check that it now refuses the Mac's name | Mac owns and works. The step stays recorded and is tried again, however long the host is away. The record already stops the host | |
| 12 | finish | Delete staging. The host's daemon stays, also after the last project, until a person removes it | Mac owns | |
| 13 | close | As in a handover | Mac owns | |

## Resume, undo, waiting

- Both daemons read their files before they open any project.
- A Mac that restarts goes on from the recorded step. Before `own`, a handover that cannot
  reach the host for 5 minutes, or finds the flag off, undoes itself. The Mac thaws without
  the host: noting `n+1` is local, and the rest of the undo waits for the host.
- An undo is not allowed once `own` may have been sent, until the record has been read.
- With the flag off `setOwner(.host)` refuses. Then `owner()` is read: if the attempt had
  won, go on; if not, undo. Rollback is never gated.
- If the Mac goes away in rollback steps 3 to 6, the host would stay frozen. After 15
  minutes its daemon thaws by raising the number itself, still as the owner. The Mac's later
  `own` then fails with `owner-changed`, and it copies again. An old copy cannot win.

- When the host is found to have thawed itself, at the copy or at any step up to `own`, the
  take back starts again at its freeze. After three such rounds in one pass it waits.
- An undo removes the copy before the service: the program that removes it goes with the
  service. The attempt is closed right before the service goes, for the same reason.

## On the Mac: who asks whom

| Part | What it does |
| --- | --- |
| `HandoverDirector` | What the app's desk talks to. Begins, calls off and goes on with handovers in tasks of its own, so a request returns as soon as the record is on the disk. When the daemon starts it goes on with every open record |
| `HandoverOnMac` | The registry, the files and the lists of this Mac. Each change takes its turn and does nothing if the record has moved on |
| `HandoverOnHost` | The host over ssh: `HostSetup` for owner, files and service, `handover-call` for the rest |

- One handover at a time for each host. Removing or updating GraphCode there counts as one.
- `handOver` asks the host again for its other projects. If they are not exactly those the
  person confirmed, nothing begins.
- A handover brings this Mac's own version. It never replaces a newer one: the person is told
  to update this Mac. The version that answers is the `installed` one in a handover, since it
  may not run yet, and the `healthy` one in a take back.
- After the files are installed the host is asked once more whether it has a graph of its own
  for the folder: without GraphCode there nobody could say so before.
- "No answer", "busy" and a lost connection are waited out, every 20 seconds. Everything else
  a host answers ends a handover before `own` with an undo.
- With the feature off a handover does not begin. Taking back, calling off, removing and
  updating work.
- The graph is encoded with its keys sorted. The manifest covers those bytes, and without a
  fixed order the same project sometimes gave another one, which refused a good copy.
- `GRAPHCODE_HOST_FILES`, as `VERSION=FOLDER`, takes the Linux files from a folder instead of
  the release, for builds that have none.
- `GRAPHCODE_TEST_HANDOVER_LIMIT`, in seconds, shortens two limits for the test over ssh: how
  long a host waits for its Mac, and how long the Mac waits for a call. It cannot lengthen
  them. The test runs with the real limits once a week.

## Late calls

The engine stops waiting for a call long before the call has to end, so a freeze can come after
the thaw. Every call therefore carries its position: the round and the step in it.

- A position only rises. A new round starts whenever the steps do not simply go on: into an
  undo, out of one when `own` turns out to have won, and back to the freeze after the host thawed
  itself. The round is in the Mac's file before the first call of that round.
- The same position again is a repeat and runs. A lower one has no effect.
- The Mac compares with its own file: same attempt, same position. No file, no effect.
- The host keeps `handover/<attempt>.mark` with the highest position seen and whether the
  attempt is over (`HandoverMarks`). It is read and written under one lock, which is held
  through the effect.
- The ownership record goes by its number instead.
- An undo closes the attempt too, once the host has been changed: from the fence on in a
  handover, from the freeze on in a rollback.
- **Cleaning up.** A call has no effect an hour after the host got it, by the host's clock. The
  longest limit of the engine is 30 minutes. So a mark is useless soon after its last call. Each
  call removes marks that are 7 days old, closed or not, which also covers a Mac that never
  came back.

What the real endpoints still have to keep to: `started` is taken before anything else is done,
and an effect that outlives its process, such as starting a service, is not covered by the lock.
Each effect under the lock has a limit of its own, shorter than the Mac's, and its process ends
there.

## The freeze on each side

| Part | Mac | Host |
| --- | --- | --- |
| What says that a project is held, also after a restart | `HandoverRecord.macHoldsProject` | `HandoverFreezes`, one file per project |
| What the daemon asks before it changes a project or starts a loop | `HandoverGate` | `HandoverGate` |
| What keeps late calls out | `HandoverTurns`, against the record | `HandoverMarks`, against the mark |
| What ends it without the other side | Undo, or a person | `HandoverThawClock`, 15 minutes after the last sign of life |

What the endpoints have to do with them, in this order:

1. **Freeze:** write the file (host; the Mac's record already says it), `gate.hold`, `gate.quiet`,
   then save the graph and the Mailroom durably. Always save, even when nothing changed: a graph
   file last written by an older version lacks fields and would be refused by the copy.
2. **Thaw, deliver, let go:** `gate.release` hands on what was saved and stops holding in the same
   moment. On the host the freeze file goes first for a thaw, so that a restart does not hold again.
   A daemon killed between the two finds the saved messages when it starts: the gate then holds the
   project by itself, and the daemon asks `isUnfinished` for each of its projects and releases
   those before anything else. On the Mac the record holds until the release is done, so this is
   left only when a person removes a damaged record.
3. **The host by itself:** raise the ownership number, then `thawItself` with the sign it saw, then
   `gate.release`. If the raise is refused, the Mac has won and the project stays frozen for
   `letGo`.
4. **Limits:** an effect on the Mac ends before the engine's limit. One on the host ends its process,
   since only that lets go of the lock. That is a process made for the one call, never the daemon. Effects done by the host's daemon need a limit in the
   request to it as well: ending the caller does not stop the daemon.

### In the daemon

`ProjectRegistry` has four calls, the same on both sides. The endpoints use nothing else of it.

| Call | What it does |
| --- | --- |
| `freeze(path, reason, limit)` | No store is made for the project from here on. Commands are held, and what is under way ends. `GraphStore.settle` stops what a timer or poll could start, in composites at any depth too, and saves durably. Then the store is given up |
| `start(path)` | Loads the graph from the disk and joins the clients again. Commands are still held |
| `release(path)` | Hands the held messages to the store, oldest first, and takes commands again |
| `thaw(path)` | `start`, then `release` |

- **One limit** covers all of a freeze, and it is shorter than the engine's. When something still
  runs at its end the freeze fails, its reason names what that was, and the project goes on with
  the store it had. A goal check that can take minutes is not waited for: it is cancelled, changes
  nothing, and the next owner asks again.
- **A settled store never works again.** It refuses commands, saves nothing and launches nothing,
  so a task that wakes late finds nothing to do. A thaw always makes a new store from the disk.
- **A repeated freeze** finds no store and writes the graph again. If that fails the project stays
  held, because only an undo may let it go.
- **Launches** are counted before their task is made, so none slips between the look and the save.
- **A window** that opens a held project is shown the last graph and is joined once there is a store.
- **At the start** a daemon opens no project that the disk says is held, and releases messages that
  a killed one left behind before it takes anything newer.

### Sessions during a freeze

A freeze does not stop agent sessions. What one does meanwhile:

| What it does | What becomes of it |
| --- | --- |
| Works on files | Goes on. The files are on the host either way |
| Sends a message or a post | Saved, and handed on after the freeze |
| Runs any other command, `node done` and `node create` included | Refused with the reason, and told that it can be repeated. A loop that does not repeat `node done` stays open until its goal is checked or a person closes it |
| Sets its presence, title or activity through its hooks | Kept as labels of its zmx session and in its own log, on the host. No daemon has to be there; the new owner reads them on its next poll |
| Ends | Found by the new owner, as after any restart of a daemon |

### On the host: one process for each call

The Mac runs `graphcode handover-call` over ssh. It is not in the help. One JSON line goes in on
stdin, followed by the files when there are any, and one marked line comes back, followed by the
files. Nothing of it is on the command line, which anybody on the machine can read, and it holds
no text of a loop outside the files themselves.

| Call | Who does it |
| --- | --- |
| `bundle`, `stage`, `manifest`, `install`, `putBack`, `discard`, `close` | The process itself |
| `inspect`, which belongs to no handover and changes nothing | The process itself, without the lock. It names the other projects the daemon runs, and a graph for this folder that no Mac handed over |
| `freeze`, `thaw`, `start`, `letGo` | The running daemon, asked over its own socket while the process holds the lock |

- **Format, not version.** A host is used when it knows the format of the call. An unknown one is
  refused, and the words name the way out: Update GraphCode on This Host.
- **The process may end itself** at its limit, since only that lets go of the lock. The daemon gets
  a shorter limit in the request. For a step of 300 seconds: daemon 210, process 240, Mac 300.
- **A lock that is taken** is waited for within the limit. Then the answer is `busy`: ask again.
- **A daemon that does not run** is started once, through the setup script, and asked again. If it
  does not come up, the answer says so in words. It counts as not running when nobody accepts on its
  socket. When it closes a connection without an answer it is asked once more on a new one, and
  after that it is started again only if the script finds no process of it: other projects may be
  at work in it. Otherwise the answer is `busy`.
- **Starting it while the call holds the lock is safe.** The script's verbs lock
  `host-setup/lock` and `host-setup/keeper`, and none of them opens the lock of the handover,
  `handover/lock`. The daemon only tries that one, and leaves the project alone when it is taken.
- **`hostHandover`** is the command to the daemon. Only a daemon marked as a host takes it, and only
  over protocol v2. To any other it is an unknown command, as it is to an older version.
- **`start`** needs a record that names this host and a graph that can be read, so that no empty
  project appears in place of the real one. It also lists the project as open.
- **`letGo`** needs a record that names the Mac. Messages held on the host are first saved on its
  disk for the Mac, with their ids. Only then are the project and its two names forgotten.

What the host's daemon does by itself, on its 10 second pass:

| What | When |
| --- | --- |
| Opens a project that it owns and that nobody opened there | The record names the host without doubt, nothing holds the project, and its graph can be read. A graph that cannot be read is reported in the log. A project that a person closed there stays closed |
| Goes on with a frozen project | 15 minutes after the Mac's last sign of life. No call may be under way, and under the same lock the record has to name the host with the number seen before. Then it raises the number. If that is refused the project stays frozen |

## Commands during a freeze

- Messages and Mailroom posts are saved to disk, in a `RelayOutbox` of their own, and
  answered as saved. They go to the new owner in order, with their ids. Relayed ones from
  another host get "try again later", so they stay saved with their sender.
- Everything else is refused at once with what is happening and that it can be repeated.
  It is not queued: a late "delete loop" could hit a changed graph.

### Names on the host

Loops that were started before a handover call the project what the Mac calls it. `install` leaves
that name on the host (`HandoverArrivals`), and it counts from the moment the ownership record
names the host. So the host's loops reach their project without the Mac, also when it goes away
right after `own`, and a list of the Mac without the project does not take the name away. It goes
with an undo, with `letGo` after the held messages are passed on under it, and when the project is
deleted there or forgotten. An update of the host keeps it.

### Order over the switch

Without this a loop on the host overtakes itself on the way to the host. Its older messages are in
two places: held on the Mac until `deliver`, and in the host's own outbox to the Mac, from where
they go to the Mac and back again. From `own` on the host's daemon could take the newer ones at
once.

The host brings them into one order: what the Mac held, then its own outbox for the project,
which it applies itself, then the new ones. From the start of its ownership it holds the new
messages of its loops until `deliver` is done, for at most 60 seconds.

1. They are saved on the host before their sender is told anything.
2. The sender's command neither waits for this nor fails because of it.
3. The 60 seconds count from the start of the ownership, also over a restart of the daemon. A
   clock that was changed cannot make them longer: they also end after 60 seconds of the daemon's
   own running time, and at once when the start lies in the future.
4. The end of `deliver`, the same call a second time, a take back and a removal all release
   them, oldest first. `close` does not end the hold, and the outbox needs no Mac.
5. It covers posts and direct messages. A command that carries no message does not wait.
6. More messages than the queue takes, and a Mac that never comes back, each have a test.

On the way back the host holds until `letGo` and hands on the oldest first. The Mac owns the
project a little earlier, and from then on its name no longer leads to the host's own project. So
a message sent before `letGo` is done is saved behind the held ones, and only when none is left
does it go to the Mac directly.

A message that the Mac applied before the freeze, and whose answer was lost, is still in the
host's outbox, and only the Mac's `relay/applied.log` knows its id. So the bundle carries the ids
the Mac has applied for this host, under the manifest, and their number, length and form are
checked on arrival. It carries all that the ledger keeps for the host, not the last 1,000: during
the freeze the doubtful message has to wait, while those for other projects go on being applied.

On the way back the bundle carries the ids the host has applied, of every origin. The Mac's own
are never in doubt, because `hold` sends its outbox until nothing of the project is left. But a
third machine can repeat to the Mac what the Mac had passed on and the host had applied.

The Mac says that `deliver` is done only when the host has every message it held. With the link
cut they lie in the Mac's own outbox for the host, so the Mac asks for up to 60 seconds and then
goes on without a word. The host's 60 seconds are over by then.

A host that does not know the call for the end of `deliver` ends its hold after the 60 seconds,
and so does one whose Mac never sends it. A message that was answered as saved and cannot be
applied later, because its loop is gone for example, is told to the loop that sent it, and is
always written to the daemon's log. When a person sent it, or the loop is gone, the app shows it.

An older message that cannot be applied holds up the new ones for at most 5 minutes from when the
daemon began to hold them. The log says once for each reason what they wait for and how many there
are. The older one stays saved and comes later.

### Messages left on a host

A daemon that is removed from a host, by an undo or by a person, can leave messages for the Mac
in its outbox that it had answered as saved. The Mac fetches them.

- Before the removal the Mac writes a note, `handover/leftovers/<hash of the host>.json`. It goes
  when the daemon stays, and when the messages are in.
- The removal does not wait for them. The Mac fetches in the background, also after a restart of
  its daemon and with the flag off, for at most 30 days. Its log says what it waits for. When the
  30 days are over the app names the host once.
- All messages count: for the project, for other projects, for a third machine. Each takes the
  way of a message over the link, with the same checks and the same ids, so none has more rights
  and none is applied twice. One that is refused is logged and told to its sender.
- Only messages and posts are taken from the file, and none longer than an outbox saves. Anything
  else in it, an edit for example, is logged and never applied.
- The host's file is put aside, never deleted, as `outbox-....log.taken-<checksum>`, and only when
  every message in it is applied and saved, or refused for good. The checksum has to be the one of
  the bytes the Mac has read. Broken lines stay in it and their number is logged.
- The host gives the file out only when no daemon of GraphCode runs there or can come back. While
  somebody else's `graphcoded` runs there the Mac waits.

Known limit: after an undone handover a new message of a loop on the host goes straight to the
Mac. It may pass older ones that the Mac has not fetched yet. None is lost or applied twice.

Two cases stay open:

- The message of an edge is not held. It may pass earlier messages of the same loop, for at most
  those 60 seconds.
- When the Mac is away for longer than that, what it still holds arrives after newer messages. A
  possible addition is that such a message says when it was sent. It would explain the order and
  not repair it, so it is not part of this.

## What is copied

| Data | Where it is now | Copied |
| --- | --- | --- |
| Graph, with `savedMail` | Mac `projects/` | Yes, names translated |
| Mailroom | Mac `projects/*.mailroom.json` | Yes |
| Memory log, playbook and its snapshots, first-pass marker | Mac `memory/<slug>/<loop>/` | Yes. Without the marker a Copilot loop would get its first task twice |
| Attachments of a remote project | Already on the host, by absolute path | No. Checked, and missing ones are reported |
| Session ids | Already on the host, `sessions/` | No |
| `RelayLedger` ids | Each daemon's own | Yes, `relayed.json`: written down at the freeze, and laid into the new owner's ledger before it applies its first message for the project |

The slug differs between the names, so the host's memory lands beside the folder that running
sessions were pointed at. That folder stays, because their open prompts name it.

## Tests

`HandoverEngine` runs steps against two protocols, one for each machine. The fakes keep a
disk, a record with the real rules of `own`, and a log of launches. For every step, in both
directions and while undoing: killed before, killed after, link cut before, link cut after
the work but before the answer. After each: resume, then check one owner, at most one launch
per loop, every message delivered once, and all data equal. Undo must give the start state.

## Proof over loopback ssh

The rig is the one in `graphcode/Tests` that comes with phase 2 (`LoopbackSSH`, `HostDaemon`); the
skill `loopback-ssh-tests` lists it. No second rig is built. What it still needs: a second Mac (its
own support folder and list, same host), a fake `zmx` on both sides that logs each launch with the
loop's id and refuses nothing, and a daemon on the Mac's side that can be killed, which has to be a
process of its own because the test host cannot kill itself.

A run starts from a project with a composite, three loops with sessions, a Mailroom, memory with an
older playbook, one attachment that is missing on the host, and one message waiting in each queue.

| # | Scenario | How it is caused | What is checked besides the list below |
| --- | --- | --- | --- |
| 1 | Handover, work on the host, rollback | Nothing fails | Every file equal, the host's work included |
| 2 | Mac's daemon killed in each step, both directions | SIGKILL when the record names the step | Goes on by itself after the restart |
| 3 | Host's daemon killed in each step, both directions | SIGKILL as above | Frozen stays frozen after its restart |
| 4 | Link cut in each step, both directions | SIGKILL to the rig's sshd process of that connection | |
| 5 | Link silent in each step | SIGSTOP to the same process | Ends at the call's limit. A late call changes nothing |
| 6 | Called off in each step | `cancel` after 2 and 4 | Everything as at the start, or finished if `own` had won |
| 7 | A second Mac opens the project | Before the fence, after it, after `own` | It launches nothing after the fence |
| 8 | A launch under way at the fence | Fake `zmx` waits between its two owner checks | It starts nothing |
| 9 | Flag turned off in each step | The ramp's override | Undone, or finished if `own` had won. Rollback goes through |
| 10 | Mac away during a rollback | Mac's daemon stopped, the clock's limit shortened | The host works again, and the later rollback has its new work |
| 11 | Host away for good after `own` in a rollback | sshd stopped | The Mac works and the last steps stay recorded |

After every run:

- Exactly one side may act, by the ownership record, the Mac's list and the freeze.
- Each loop's id was launched at most once while its session lived.
- Every message sent, before, during and after, was delivered once.
- Nothing is left in `staged`, no freeze, no record, and the mark is closed.
- Nothing was written outside the throwaway folders.

Every scenario also has to fail once with its safeguard taken out, or it proves nothing.

## Pull requests

1. Record, step engine, fakes and the tests above. New files only.
2. The bundle: collect, manifest, stage, compare, install, put back. New files only. Also the
   host files step, rounds and late calls.
3. The freeze state on both sides, new files only. After phase 2 arrives: the real endpoints,
   freeze and start in the daemon.
4. The proof over the loopback ssh rig, and reports of foreign or doubled sessions.

## Still open, for after the beta

- **The host's projects changed since a person was asked.** `HandoverDirector.handOver` refuses and
  says "Look at the new list and confirm it", but the sheet then has only **Close**. The person has to
  choose **Hand Over to Its Host…** again to see the list. Better: the sheet asks for the offer again
  by itself and shows it.
- **An outcome that nobody was there for.** The outcome of a handover is told once, to the apps that
  are connected then, and its record is gone. When the app was closed, a handover that was undone
  leaves no mark on the project's row, and neither does its reason. Who runs the project can be seen
  at any time: with **Take Back to This Mac…** in the project's menu its host runs it, and otherwise
  this Mac does. A sheet that was open while the daemon was not connected says so. Better: the daemon
  keeps the last outcome of each project until an app has shown it.

## Questions for the orchestrator

1. **Launches already under way.** A launch script checks the owner and acts seconds later.
   One that passed before the fence, whose ssh was then cut, can still act after `own`.
   Proposed: the script leaves a mark with its process id while it acts, and `own` waits for
   living ones. That is `ZmxSessionLauncher` and `HostSetupScript`, HostSetup's files. Without
   it I can only wait a fixed time.
2. **The host's other projects lose the Mac.** The tunnel runs only while the list has an
   entry for the host. From step 7 to 9, and for good after the last rollback, the host's
   daemon holds `graphcoded.sock` with no tunnel, so loops of projects the Mac still owns
   cannot reach it. Proposed: the Hub also connects hosts named in a handover file, and the
   last rollback ends with `HostSetup.remove()`.
3. **Mac dies right after `own`.** Nobody opens the project until the Mac is back. Proposed:
   the host's daemon opens every project whose record says `host`, on its 10 second pass.
4. **Undo of a first handover.** The fence leaves a record where there was none, and a second
   updated Mac would then count as outdated. Proposed: `HostSetupScript` gets an action that
   removes a record if that same attempt created it.
5. **A graph already on the host for that folder**, from someone using GraphCode there.
   Proposed: refuse at step 1 unless this Mac put it there in an earlier handover.
6. **Who writes the raised number when the host thaws itself?** Proposed: its daemon runs the
   same `own` script, so there is still one writer.

## Decisions

1. **Launch under way at the fence.** No mark files: a host with nothing handed over must keep
   the same files, and the first handover is exactly the case where no mark would exist yet.
   Instead the launch script checks the owner a second time as the last thing before it starts
   or types into a session, and `own` runs no earlier than 30 seconds after the fence was
   answered. What is left is a process that was suspended for that long. The report of doubled
   sessions covers it; say so in the file. HostSetup changes the script.
2. **Host's other projects.** Yes. The Hub gets one entry point, "also keep these hosts
   connected", read from the handover files, from step 7 until release and after the last
   rollback until the host's daemon is gone. If `HostSetup.remove()` fails, the connection
   stays and it is tried again. HostSetup and Hub each change their own files.
3. **Mac dies right after `own`.** Yes, on its 10 second pass, only for a record that reads
   `host` without doubt and whose installed graph file is there and readable. Otherwise report
   it. Never start an empty graph for it.
4. **Undo of a first handover.** Yes, a script action that removes the record, only if this
   attempt made it and `own` was never sent. See condition A.
5. **A graph already on the host.** Yes, refuse, and say what is there.
6. **Host thaws itself.** Yes, through the same script. The 15 minutes count from the Mac's
   last sign of life for this attempt, which the Mac renews during a long copy, and start
   again when the host's daemon restarts.

## Conditions

A. **Reading the record does not settle an unknown `own`.** The request can still be waiting
   on the host for the lock, and win after the Mac has read "mac" and undone. So before an undo
   the Mac first raises the number itself (`own mac`, a new attempt id, from the number it
   read). If that wins, the late request must fail; if it loses, read again. After `own` may
   have been sent the record is never removed, only raised. The same in a rollback. Test it: a
   delayed `own` that arrives after the undo.
B. **An unknown fence.** When the Mac thaws without the host it cannot know whether the number
   is `n` or `n+1`. It notes nothing until it has read it, or keeps both as possible for its
   own attempt only. Launches are impossible without the host anyway. Test both cases.
   A request has won only if the attempt and the number in the record are both its own. The
   script gets an action that raises the number for the owner already there, flag on or off.
C. Every wait has an end, and each state in which a project stays frozen has words for a person
   and a way to cancel or go on.
D. The held messages of a frozen project survive a restart of the Mac's daemon in every step.
   Test a kill with messages held, in both directions, and count each delivered once.
E. `replaced/` is kept after finish. Nothing that was a person's data is deleted; staging is.
