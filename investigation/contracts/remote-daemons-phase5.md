# Remote daemons phase 5: what a person sees, and the trial

With the feature off, the app, the CLI, the wire and the files are what they were. A project
that was handed over keeps its status, offline view and "Take back" with the feature off.

## 1. Trial switch (first pull request)

- Today: every launch of the app mirrors the ramp into `<support directory>/remote-daemons.on`.
  At 0 it deletes the file, also when the download failed. So that name cannot be a switch.
- New: `<support directory>/remote-daemons.trial`. `RemoteDaemons.isRampedOn` becomes "either file
  exists". Nothing in GraphCode creates, changes or removes the new one. Its content is ignored.
- It counts for one workspace on one Mac. A host needs no file: setup marks it.
- The daemon asks again at most a second after the next connection, the app when it draws a
  menu. No restart, so no loop is interrupted.
- Removing it stops new handovers. One under way before `own` undoes itself. What is handed over
  stays and can be taken back.

- The app shows which support folder it uses, because the file counts for that workspace only.

For the person, once a build with phases 3 to 5 is installed (another workspace has its own folder):

    touch ~/.graphcode/remote-daemons.trial      # on
    rm ~/.graphcode/remote-daemons.trial         # off

"Hand Over to Its Host…" then appears in the menu of a project on an ssh host.

## 2. Status of a host

- `HostStatus`: host, state (`connecting`, `connected`, `away(since, reason)`, `refused(reason)`),
  number of messages waiting on the Mac for it, and per project the time it was last seen and
  why the host will not open it, if so. `ProjectHub` makes it. It names only hosts in the list.
- Event `hostsChanged([HostStatus])`, sent only to a connection that announced `hosts.v1`: once
  after the announcement, then on change, at most once a second. The app announces it only while
  the feature is on or something is handed over, and again when that changes.
- App: a mark on the project's sidebar row, and words in its tooltip and on the canvas.
  `graphcode status` prints one more line, for such a project only:
  `build-box: away since 14:02 (cannot be reached) · last seen 14:01 · 2 messages wait`.
  The CLI waits one second for it at most; without it the output is as today.

## 3. Offline view

- The last graph stays, dimmed, under a banner with the status line above. The banner goes by itself.
- Create, rename, edit, stop, delete and opening a terminal are off, each with the reason. One
  check in the reducer decides, so a shortcut cannot pass it. A terminal that is open is left alone.
- Messages and posts still go, and say that they wait.
- A failure to reach the host is never a dialog. It is the banner.

## 4. Hand over and take back

- `HandoverClient`, a dependency with a fake: `preview`, `handOver(confirmed:)`, `takeBack`,
  `cancel`, and a stream of `HandoverProgress` (direction, step, words, may cancel, trouble, outcome).
  It mirrors `HandoverPreview`, `HandoverRecord` and its `explanation`.
- The engine runs in the Mac's daemon, so a handover goes on when the app restarts. Commands and
  progress event are types in `IPC`, sent only between sides that announced `handover.v1`.
- With the feature off the daemon itself refuses preview and hand over. Take back and cancel pass.
- "Hand Over to Its Host…" shows with the feature on, for ssh projects. A codespace has no entry,
  because setup refuses it. "Take Back to This Mac…" shows for what is handed over, feature on or off.
- The confirmation is a sheet: what happens, that loops keep running, that an older GraphCode must
  not use this host, and the host's other projects by name that will get this Mac's settings.
- Progress shows six steps in words, not the engine's thirteen: check, prepare the host, pause, copy
  and compare, switch, start. Closing the sheet does not stop it. Cancel is off once the switch may
  have happened, and says so. After a restart of the app the sheet can be opened again.

## 5. Permission

A loop whose host has not received the settings shows `strictReason` on its card and in its
workspace. The host must send the text; only it can know.

## Order, tests, proof

Pull requests: switch; handover types; status with CLI; offline view; handover; permission. Each is tested with the
feature off and on. A test compares, with it off, menu titles, rendered PNGs, announced capabilities
and CLI output with those of main. An old app gets no new event: v1 byte probe and an app connection
without `hosts.v1`. Status and offline view run against a real host daemon over the loopback ssh rig.

## Agreed with others

- `ProjectRegistry.swift`: about 20 lines in one block, for the `hosts.v1` announcement and changes.
- Handover connects the engine behind the `handover.v1` types, which come right after the switch.
- HostFeatures sends `strictReason` per backend as an optional field of the graph, absent when there
  is nothing to say.
