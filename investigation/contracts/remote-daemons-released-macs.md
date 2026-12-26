# What released GraphCode versions do to a handed-over project

Asked by part 4b of `remote-daemons-phase4.md`. Measured on 2026-12-25.

## Setup

- One Mac acted as both sides: a user-mode sshd on the loopback address, with a throwaway
  home and a private `ZMX_DIR` as the host. The host was macOS, not Linux.
- "Mac A" and "Mac B" ran the signed `graphcoded` from the 0.1.91 release, and "Mac C" the
  one from 0.1.78. Each had its own support directory.
- The host ran `graphcoded` from this branch with the flag on, holding a copy of Mac A's
  graph under the host's own path. The agent was a script that logged each launch and slept.
- The released daemons' dials went through an ssh master opened for them beforehand. Their
  `ssh -R` line does not use that master and could not check the rig's host key, so where
  noted that one line was run by hand with a key file added.
- Not measured: the app's terminal panes, a codespace, and a real Linux host.

## Results

| Action by the released Mac | Result | Version |
| --- | --- | --- |
| Sees a session the host's daemon also holds | Leaves it: same process ID, no second launch | 0.1.91 |
| Loop stopped on the host, then its session ends | **Relaunches it**, 10 s later, while the host shows it stopped | 0.1.91 |
| Second Mac opens the project and creates a loop | **Launches it** in the same folder. The host's graph does not know it | 0.1.91 |
| Old copy deletes a loop | The session was replaced: a new process ID and a second launch | 0.1.91 |
| Host daemon running, Mac wants the socket | Stands by | 0.1.91 |
| Host daemon down, Mac wants the socket | **Removes it** within 15 s. With the forward bound by hand, the host's daemon then refuses to start (`daemon is already running`) and host commands reach the Mac | 0.1.91 |
| Host daemon running, Mac connects | **Removes the live socket.** The daemon keeps running, unreachable (`graphcode` exits 69) | 0.1.78 |
| `bin/graphcode` is a link to a writable real CLI | **Overwrites the real CLI** through the link with the Python client | 0.1.91 |
| `bin/graphcode` is a read-only file | Cannot write it, logs `delivery install failed`, launches anyway | 0.1.91 |

By source, 0.1.79 is the first stable release that probes the socket before removing it;
0.1.52 to 0.1.78 remove it on every connection.

## What the host can do about it

| Danger | Block | Holds? |
| --- | --- | --- |
| Replacing the CLI | A read-only launcher file, never a link | Yes, unless the host's user is root |
| Taking the socket while the daemon is down | Take the path back at start: holding `graphcoded.lock` proves no other daemon runs | Yes. 0.1.91 took it, the daemon started and took it back, and 0.1.91 stood by from then on |
| Removing a live socket (0.1.78 and older) | The daemon notices the path is no longer its own and binds again | Mostly. The host answered 88 of 90 checks, one per second, while 0.1.78 removed the path every 5 s |
| Relaunching a loop the host knows | Hold the session's name in `ZMX_DIR` with a socket that closes every connection | Partly |
| Any launch, from any version | A `zmx` in front of the real one on the login shell's `PATH` | Yes, but it needs a line in the person's own `.zshrc` |

The two socket rows apply to a host that setup has marked. 0.1.78 removed the path every 5 s
only because its own forward could not connect in this rig. Once connected it does so when
its connection drops.

**Holding names.** 0.1.91 logged `skipped-unknown` on each sweep and launched nothing in
100 s. `zmx run` and `zmx attach` against a held name started nothing either. The gaps: the
name is free between a session ending and the host's daemon taking it, while that daemon is
down, and after a reboot until it is up. It cannot stop a second Mac's own new loops, whose
names nobody knows.

**A `zmx` in front.** It refused every launch in the owned folder, for the handed-over loop
and for a second Mac's new one, for 75 s. Every launch goes through
`zsh -l -i -c`, which finds `zmx` on the `PATH`, so this covers all versions. It fails when
the startup files later put another `zmx` first.

## Conclusion

Without changing the person's shell startup file, the host has **no complete block**. So the
handover has to warn that every Mac which has opened this project must be updated first, and
wait for a person to confirm it. The read-only launcher and taking the socket back are worth
having in any case.
