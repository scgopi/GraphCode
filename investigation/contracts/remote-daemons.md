# Remote daemons contract

A remote host runs its own `graphcoded`, which owns that host's projects, so its loops
keep working while the Mac is away. The Mac daemon is a hub that shows those projects and
carries traffic between machines. No loop may lose a connection or feature it has today.

## Flag

- Everything ships behind one ramp, `remoteDaemons`, in `docs/ramps.json` and
  `FeatureRamps.Feature`. Both channels start at 0. Beta is raised only after every
  "must hold" test passes on a real Linux host. Stable is a separate, later decision.
- The app mirrors the ramp into `<support directory>/remote-daemons.on`, as `nod` and
  `sessionNaming` do. GraphcodeKit reads it through `RemoteDaemons.isRampedOn`. A remote
  host's file is written by the Mac's provisioner before it runs anything else there.
- With the flag off, behaviour is what it was before, daemon fixes included. Tests cover
  the flag both off and on.
- Exception: turning the flag off, or moving to stable, stops new handovers only. A project
  already handed over stays with its host until rollback has finished, so ownership checks
  and rollback are never gated.
- Even with the flag on, a person chooses each project to hand over.

## Must hold

1. Loops survive a daemon restart or upgrade: same sessions, same process IDs. A systemd
   unit needs `KillMode=process`; without systemd, sessions start detached.
2. One daemon owns a project at any time, recorded on the host with a number that rises at
   each handover. An interrupted migration resumes or undoes; it never leaves two owners.
3. Rollback copies graph, Mailroom and memory back and verifies them before the owner
   changes. If the host is offline, rollback waits.
4. Mail queued for a busy loop is delivered once it is idle, with no client connected.
5. The daemon answers every command under concurrent connections.
6. A second `graphcoded` cannot take over a live socket, and `--version` starts nothing.
7. Every loop can reach every loop it can reach today. A host daemon forwards what it does
   not own through the Mac. Messages and posts for an offline machine are saved, survive a
   restart, and are applied once. Edits to an offline host's loops are refused.

## Measured on 2026-12-25 (macOS, isolated daemons, scripted sessions)

- Mail for a busy loop was not delivered within 80 s of it going idle with no client
  attached; with one attached it took 60 s. `ProjectRegistry.stopPresencePolling` and the
  `connections.isEmpty` guard in `GraphStore.pollPresence` stop the check that drains it.
  A goal poll that finds the goal unmet does not drain either.
- 3 of 200 commands failed with one client and 27 of 200 with 20 (3 s client timeout).
  Cause not proven. Suspect: descriptor-keyed `OutboundChannels` closing a reused
  descriptor (`removeConnection`, then `OutboundChannels.close` in `main.swift`). See #292.
- `graphcoded --version` started a second daemon that replaced the live socket. Stopping it
  removed the socket and left the first daemon running but unreachable.
- After a v2 replay a connection received no live events until it sent `openProject`, which
  returns the whole graph. The hub therefore always reopens and does not rely on replay.
- `LoopGraph.revision` restarts at 0 with the daemon. The hub stamps its own.

## Known constraints

- The Unix daemon does not speak protocol v2 yet; only the Windows entry point does.
- The daemon looks for `zmx` only in `<support directory>/bin`. Remote hosts have it on the
  login shell's `PATH`.
- `/bin/zsh` is hardcoded in session launch, the agent lookup and the predicate evaluator.
  Hosts are required to have zsh, as remote launches already need it, but not at that path.
- The app starts its own `ssh -R` and can overwrite the host's `~/.graphcode/bin/graphcode`.
- The host resolves symlinks, so the hub stores the project path the host returns.
