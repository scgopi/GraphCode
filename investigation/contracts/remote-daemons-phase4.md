# Remote daemons, phase 4: host setup, ownership, handover, rollback

Read `remote-daemons.md` and `remote-daemons-phase2.md` first. This phase makes it possible
to hand a project to its host and to take it back. Must-hold items 1, 2 and 3 are its
acceptance tests.

## Rules for every part

- Setup and handover start only when a person asks for them and the flag is on. Ownership
  checks, resuming an interrupted handover, and rollback are never gated.
- A host with no project handed over is left exactly as it is today: same files, same
  Python `graphcode`, same `RemoteSocketForwarder`.
- Everything a host sends is untrusted input. Validate it, and quote it in shell scripts.
- Every remote step has a time limit, can be repeated safely, and says what failed and what
  to do about it. A dropped connection at any point leaves a state the next run recognises.
- Never stop, replace or delete a session, a zmx, a file or a service GraphCode did not
  create on that host. Never use sudo.
- Hosts: Linux x86_64 and arm64, glibc 2.35 or newer, zsh on the login shell's PATH.
  Anything else is refused before the host is changed.

## 4a. Host setup (branch `feat/remote-daemons-host-setup`)

New files under `GraphcodeKit/Sources/Remote/`.

- Check first, changing nothing: system, architecture, glibc, zsh, zmx, disk space, home
  directory writable, systemd user session, and any graphcoded already running there.
- The Mac gets the Linux files for exactly its own version, checks their SHA-256, copies
  them over the existing connection, and the host checks them again. The host needs no
  internet access. The source is replaceable, so tests and a trial can use a local folder.
- Versions sit side by side in `~/.graphcode/versions/<version>/`; one symlink picks the
  current one and is replaced in one step. Keep the previous version for going back.
- Prefer the host's own zmx when it works, since running sessions belong to it. Never
  replace a zmx that has sessions.
- The flag file is written before the daemon first starts.
- Service: a systemd user unit with `KillMode=process`, restart on failure and lingering
  when the host allows it without sudo. Otherwise a detached start, plus a clear statement
  that the daemon will not return by itself after a reboot.
- Upgrade and restart keep every session: same names, same process IDs. If the new daemon
  is not healthy within its time limit, go back to the previous version.
- Remove: stops only this daemon and its service, and restores what setup replaced. It is
  refused while the host still owns a project.
- `~/.graphcode/bin/graphcode` is the Python client today, and every loop launch from a Mac
  may rewrite it. Once the host has its own daemon, no Mac may replace the real CLI, and
  loops already running must keep working with it.

- Setup installs and tests, but does not take `~/.graphcode/graphcoded.sock`. Until the
  first handover that path carries other projects' traffic to the Mac, so setup checks the
  daemon's health in a private support directory. The first handover starts the service.
- From then on the host is marked, in a file setup writes, as having its own daemon. Only
  on a marked host, flag on or off, and in `main.swift` and `DaemonInstanceLock.swift`:
  - holding `graphcoded.lock` wins over a live socket at start, which can only be a Mac's
    forward;
  - the daemon checks that the socket path is still its own and binds again when it is not,
    in one step (bind beside it, then rename), without dropping connections, logged, and
    with a growing wait so that it never fights another process in a tight loop;
  - it removes the path on exit only if it is still its own.
  Without the mark, startup and shutdown are what they were.
- The CLI is a read-only launcher file, never a link.

## 4b. Ownership record (same loop, separate pull request)

- One record per project on the host: project path, owner, and a number that rises with each
  handover. Written durably, changed only under a lock, and only if the number the writer
  read is still the current one. A damaged record is kept and reported, and counts as "not
  mine" for everybody.
- The host daemon and every Mac check it before launching a loop or changing the graph. The
  Mac keeps the last number it saw, so an old copy cannot act as the owner.
- Find out what a GraphCode released before this does to a handed-over project: opening it
  on a second Mac, launching loops, claiming `graphcoded.sock`, replacing the CLI. Show it
  by running the released build in an isolated setup. Find a way to block it on the host. If
  there is none, say so with evidence; the handover then has to warn and wait for a person.

## 4c. Handover and rollback (branch `feat/remote-daemons-handover`, after 2d, 4a and 4b)

- No released version can be blocked completely (`remote-daemons-released-macs.md`). So the
  handover names the danger, asks for every Mac that has opened the project to be updated or
  to have it removed, and waits for a person to confirm. It never edits a shell startup file.
- After a handover the host's daemon looks for sessions it did not start in the project's
  folder, and for its own loops running twice. It reports them and stops none.
- Refuse, before anything changes, a project whose graph as sent over v2 is above 768 KiB:
  v2 frames stop at 1 MiB, and a graph that grew past it could not be opened from the Mac.
  Say how large it is. A graph that nears the limit after the handover is reported early.
- Handover: check, freeze on the Mac, copy graph, Mailroom, memory, attachments and queued
  mail, compare both sides, change the owner, start on the host, release the Mac. The Mac
  copy is kept. Before the owner changes, undo returns to exactly the state before.
- Order matters to the Mac's hub. Putting the project on the delegated list retires the Mac's
  store and clears mail still waiting in it, so that mail is on the host's disk first. Taking
  the project off the list opens the Mac's own file, so the host's graph is in it first. Run
  the hub's `followHosts` at once after either change; do not wait for its 10 second pass.
- Messages still waiting in the Mac's `RelayOutbox` when a project is taken back are not moved
  by the hub. Rollback sends them to the host before it copies the graph, or puts them in the
  Mac's store under the same ids. It does not finish while any are left.
- After a rollback the host must no longer accept the Mac's name for the project
  (`hub-names.json`). Rollback checks that before it reports success, so a loop still running
  there cannot change the host's old copy by that name.
- Freezing holds new commands with a clear message and loses none. Running sessions are not
  restarted: the host's daemon adopts them.
- Rollback is the same in reverse. With the host offline it waits and says so. It never uses
  the Mac's old copy.
- Each step is recorded durably before it starts. Killing either daemon, or cutting the
  link, after any step ends in exactly one owner and no second launch.

## Proof for the phase

The loopback ssh rig with throwaway homes and scripted sessions: stop after every step in
both directions; open the project from a second Mac setup; change things while the Mac is
away, roll back and compare everything; turn the flag off in the middle. Setup, upgrade,
restart and removal also run on real Linux in CI. The trial on a person's own Linux machine
comes with the beta.
