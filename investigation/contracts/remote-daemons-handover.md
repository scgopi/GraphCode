# Handover and rollback: design of part 4c

Status: proposed, from reading the code. Nothing is built or measured yet. Scope is in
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
| 1 | check | A person confirmed the warning. Host can run the daemon, folder exists, owner is the Mac, no other handover, graph as the host will name it is at most 768 KiB. Changes nothing | Mac owns, working | Forget the file |
| 2 | freeze | The Mac holds new commands, stops polls, sweeps and launches, waits for dials under way, saves the graph with its queued mail durably | Mac owns, frozen. It is still frozen after a restart | Thaw, deliver what was held |
| 3 | fence | `own mac`, `n` to `n+1`, and the Mac does not note the new number. Every launch script of every updated Mac now finds itself outdated, and the host's daemon finds `theirs(mac)` | No updated Mac and no host daemon can launch; a released one still can, hence the warning. Sessions keep running | Note `n+1` as seen, or remove the record if `n` was 0 |
| 4 | copy | Graph and Mailroom under the host's name, and each loop's memory folder, into `~/.graphcode/handover/<attempt>/` on the host | As 3, plus a folder nobody reads | Delete that folder |
| 5 | compare | The host hashes what it has. The Mac hashes its own files again, and checks that the copied graph, translated back, equals its own | As 4 | As 4 |
| 6 | install | On the host, moves the copy into `projects/` and `memory/`. What was there goes to `replaced/` | As 3. The fence keeps the host's daemon away from it | Put `replaced/` back |
| 7 | service | Install and start the host's daemon if it has none | As 3 | Remove it, if this handover started it |
| 8 | **own** | `own host`, `n+1` to `n+2` | **Unknown until read.** The Mac stays frozen and asks again with the same attempt id | None from here on |
| 9 | release | Note `n+2`, put the project on the delegated list with the host's path, `followHosts` | Host owns. The Mac shows it or is still frozen, and never acts | |
| 10 | start | The host opens the project and adopts its sessions by name. Wait until it answers with this graph | Host owns; see question 3 | |
| 11 | deliver | Held messages go to the host with their ids, then new ones may pass | Host owns. Repeats are recognised by id | |
| 12 | finish | Delete the staging folder and the file. The Mac's own copy stays | Host owns | |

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
| 10 | let go | The host forgets the project, its pair in `hub-names.json` and the freeze file. Check that it now refuses the Mac's name | Mac owns. The record already stops the host | |
| 11 | deliver | Held messages from both sides reach the Mac's store with their ids | Mac owns | |
| 12 | finish | Delete staging and the file; see question 2 | Mac owns | |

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

## Commands during a freeze

- Messages and Mailroom posts are saved to disk, in a `RelayOutbox` of their own, and
  answered as saved. They go to the new owner in order, with their ids. Relayed ones from
  another host get "try again later", so they stay saved with their sender.
- Everything else is refused at once with what is happening and that it can be repeated.
  It is not queued: a late "delete loop" could hit a changed graph.

## What is copied

| Data | Where it is now | Copied |
| --- | --- | --- |
| Graph, with `savedMail` | Mac `projects/` | Yes, names translated |
| Mailroom | Mac `projects/*.mailroom.json` | Yes |
| Memory log, playbook and its snapshots, first-pass marker | Mac `memory/<slug>/<loop>/` | Yes. Without the marker a Copilot loop would get its first task twice |
| Attachments of a remote project | Already on the host, by absolute path | No. Checked, and missing ones are reported |
| Session ids | Already on the host, `sessions/` | No |
| `RelayLedger` ids | Each daemon's own | No. Each is asked before the owner is |

The slug differs between the names, so the host's memory lands beside the folder that running
sessions were pointed at. That folder stays, because their open prompts name it.

## Tests

`HandoverEngine` runs steps against two protocols, one for each machine. The fakes keep a
disk, a record with the real rules of `own`, and a log of launches. For every step, in both
directions and while undoing: killed before, killed after, link cut before, link cut after
the work but before the answer. After each: resume, then check one owner, at most one launch
per loop, every message delivered once, and all data equal. Undo must give the start state.

## Pull requests

1. Record, step engine, fakes and the tests above. New files only.
2. The bundle: collect, manifest, stage, compare, install, put back. New files only.
3. After phase 2 arrives: the real endpoints, freeze and start in the daemon.
4. The proof over the loopback ssh rig, and reports of foreign or doubled sessions.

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
