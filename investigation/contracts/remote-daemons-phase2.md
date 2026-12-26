# Remote daemons, phase 2: protocol, tunnel, saved messages, hub

Read `remote-daemons.md` first; its "Must hold" list still applies, item 7 above all: every
loop can reach every loop it can reach today. This phase builds the connection between a
host's daemon and the Mac's. It hands no project over: that needs phase 4's ownership record.

## Rules for every part

- The flag decides whether a project may be handed over. The delegated list decides whether
  what serves it runs: tunnel, link, hub, saved messages and protocol v2 run while the list
  has an entry, flag on or off, so that turning the flag off never strands a project. The
  same holds on a host that setup has marked as having its own daemon. The list is empty on
  every install, so turning the flag on changes nothing yet. Protocol v2 on Unix also runs
  with the flag alone.
- With the flag off and nothing handed over, wire bytes, sockets, processes and files are what they were.
- Shipped apps and CLIs speak v1 and reconnect in a loop on an event they cannot decode.
  Never send a new command or event to a peer that did not announce the matching capability.
- Every await on a network, process or peer has a time limit. Nothing here may hold up a
  local project: a dead host costs its own projects only.
- Never wait with `Process.waitUntilExit()`, and never rely on SIGTERM to end a shell.
- Paths, ids and message text come from another machine. Validate them; never put them into
  a shell script unquoted.

## Shape

- The Mac runs one ssh (or `gh codespace ssh`) per host with two socket forwards:
  - `-L`: a private Mac socket to the host daemon's `~/.graphcode/graphcoded.sock`.
  - `-R`: `~/.graphcode/hub.sock` on the host to the Mac daemon's socket.
- So each side is an ordinary v2 client of the other, and there are no reverse requests.
- The host daemon owns `graphcoded.sock` on a delegated host. `RemoteSocketForwarder` must
  never claim or remove that path there.

## Names

- `ssh://user@host/path` or `codespace://name/path` is the Mac's name for a project; the
  absolute path the host daemon returns is the host's name. Store both; never derive one
  from the other after the first open, because the host resolves symlinks.
- Translate in both directions wherever a path is a project's name: commands, events,
  `LoopGraph.project`, mailbox replies. Never rewrite message text, prompts or titles.
- Loops already running on the host know the Mac's name, so the host accepts both.

## Relayed commands

- `RelayedCommand { id: UUID, origin: String, hops: Int, projectPath: String, command: GraphCommand }`.
  `id` is made once by the first sender and reused on every retry. More than 2 hops is an error.
- Capability `relay.v1`. A client announces it with the existing `announce(capabilities:)`.
  A daemon states it in an optional `capabilities` list in its v2 hello response: Unix
  only, while `RemoteDaemons.isServing`, left out otherwise so those bytes do not change.
- Send `relayedCommand` only on a connection whose hello listed `relay.v1`, checked again
  on every reconnect. When it is not listed, the host is refused with a reason (update
  GraphCode there) and saved messages stay saved.
- Ignore names in the list that are not known. Accept the field in a hello response only.
- The answer to a relayed command says whether it is final. A response means applied. An
  error with the code `relayRefused` means the host will never apply it, and only that
  removes a saved message without delivery. Any other error, known or not, means try again
  later; no answer means the outcome is unknown, and the retry carries the same id. A command
  too large to send at all is refused by the sender.
- Only messages and Mailroom posts may be saved for later: `messageNode`,
  `broadcastMessage`, `mailroomPost`. Everything else is answered now or refused now with an
  error naming the offline machine.
- The receiver applies an id once, even across a restart. The record of the id is written
  durably with, or before, the acknowledgement. A crash between applying and recording may
  not lose a message; a duplicate there must be recognised by its id in the stored result.
- The sender keeps an item until it is acknowledged. Order holds per origin and target.
- Limits: 1,000 items or 8 MiB per host, no expiry. When full, refuse the new message with
  a clear error; never drop a saved one silently.

## Parts

### 2a. Protocol v2 on Unix (branch `feat/remote-daemons-protocol-v2`)
Owns `graphcoded/Sources/main.swift`, `IPC/DaemonWireProtocol.swift`,
`IPC/DaemonConnectionChannel.swift`, `IPC/DaemonProtocol.swift`.
- The Unix daemon accepts v1 and v2 on the same socket, sharing the Windows handshake code
  instead of copying it. The replay store is connected on Unix too.
- Keep `BufferedUnixSocketConnection`'s rule: a descriptor closes once, after its reader ends.
- A first frame that never arrives must not hold a handshake place for ever.
- Add `RelayedCommand`, its `DaemonCommand` case and the `relay.v1` capability. Push these
  types first and post the commit on the Mailroom, because 2b and 2c build on them. Until 2c
  is connected, a relayed command is refused with a clear error.
- A frame over the 1 MiB v2 limit gets a clear error, never a dropped connection.

### 2b. Host connection (branch `feat/remote-daemons-host-link`)
New files under `GraphcodeKit/Sources/Remote/`. Does not edit `ProjectRegistry` or `GraphStore`.
- `DelegatedProjects`: the list, in `<support dir>/remote-delegated.json`, of host, Mac
  name and host name. Atomic writes. A damaged file is reported and kept, never overwritten.
- `HostTunnel`: the one ssh process with both forwards. Reconnects with backoff up to 60 s,
  uses `CodespaceDialBreaker` and never starts a stopped codespace, removes only sockets it
  made, and leaves no process behind when the daemon exits or is killed.
- `HostLink`: a v2 client over the tunnel. Hello, announce, open each project, then live
  events. Every reconnect opens the projects again for a full snapshot; replay is not relied
  on. Publishes connected, offline since, or refused with a reason.
- `ProjectNames`: the two-way translation above, as pure functions.

### 2c. Saved messages (branch `feat/remote-daemons-saved-messages`)
New files under `GraphcodeKit/Sources/Relay/`, plus `GraphStore.swift`.
- `RelayOutbox` (sender) and `RelayLedger` (applied ids), both durable as described above.
- An entry point that applies a relayed command once through the ordinary command path, so
  attribution, Mailroom copies and watches behave as for a local sender.
- Queued follow-ups survive a daemon restart, and are typed once.
- Fix the gap already on `main`: a `--follow-up` to a busy loop inside a composite is queued
  in a child store that is thrown away. It must be delivered like any other. Behind the flag.

### 2d. Hub (branch `feat/remote-daemons-hub`, starts after 2a, 2b and 2c are merged)
Owns `ProjectRegistry.swift`.
- For a delegated project the Mac runs no store, poller, sweep or launch. It forwards
  commands to the host and shows the host's graph to its own clients under the Mac's name,
  with its own rising revision, as events that shipped apps already understand.
- The host daemon sends what it does not own through `hub.sock`, and saves what may be saved.
- Once a host's daemon owns `graphcoded.sock`, loops of that host's other projects, which the
  Mac still owns, reach it there too. Everything they can do today must work through
  `hub.sock`, for the Python client and for the real CLI, live answers included.
- Offline: clients keep the last graph. How the app marks it offline is phase 5.
- `graphcoded/Sources/main.swift` still chooses protocol v2, the instance lock, the backlog and
  the replay cleanup by the flag alone. Use `RemoteDaemons.isServing`, or a project handed over
  is cut off when the flag goes off. Read it so that a list that gains its first entry works
  without a restart, or say in the pull request that a restart is needed.
- A command for a project whose owner is not settled gets a retry, never a final refusal.
  The ownership check itself comes in phase 4.
- Build the two-daemon proof below as a script that anyone can run again, in throwaway folders.

## Proof for the phase

Two real daemons on one Mac, joined by the loopback ssh rig (user-mode sshd, throwaway
HOME), scripted sessions: messages both ways, host to host through the Mac, the global
graph, a project's Mailroom; the link cut before, during and after a send, and each daemon
killed and restarted then. Every message arrives exactly once and in order. Then the same
with the flag off, showing nothing changed.
