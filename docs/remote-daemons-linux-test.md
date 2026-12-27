# Try it: a project that runs on your own Linux machine

Today a project on a Linux machine needs your Mac. The Mac starts its loops, passes their mail on
and notices when one is done. From 0.1.92-beta2 on you can hand such a project over to the Linux machine.
0.1.92-beta1 shows the menu entry too, but refuses the handover: update first.
Its loops then go on while the Mac sleeps, and you still see and steer them from the Mac.

**This is in testing: on in every beta, off in a stable version.** You download only the Mac app: it
fetches the Linux files itself when you hand a project over.

Two parts take most of an hour, mostly waiting: the Mac asleep, and a restart of the Linux machine.

**How to read this**

- "Mac" and "Linux" above a block say where to paste it.
- Replace `you@build-box` and `/home/you/graphcode-test` with your own.
- **[screen]** marks words that were read in the app's code and not yet seen in a build. They may
  still change.
- The table at the end says which commands were tried, and where.

## Before you start

- [ ] Use a project you can afford to lose, not real work. Step 2 makes one.
- [ ] Update GraphCode on **every** Mac that has ever opened a project on this Linux machine, or
      remove those projects there. An older GraphCode does not know that a project was handed over
      and can start its loops a second time. We cannot block that from the Linux machine.
- [ ] Only **one workspace** of your Mac may use this Linux machine. If another workspace has a project
      open there, even a different one, remove that project from its sidebar first. The default
      workspace and, say, `~/.graphcode-opencode` count as two. Otherwise the hand over is refused in
      step 4 with "This cannot be done now: the workspace … on this Mac uses the same host", and
      nothing is changed. If that other workspace has handed a project over to this machine, do steps 6
      and 7 there first.
- [ ] A GitHub Codespace cannot be used for this.

## 1. Is the Linux machine ready?

**Mac.** Must print `ok` without asking for a password:

```sh
ssh -o BatchMode=yes you@build-box 'echo ok'
```

If it asks or fails, set up a key first: `ssh-copy-id you@build-box`.

**Linux.** Paste all of it. It changes nothing.

```sh
uname -sm
getconf GNU_LIBC_VERSION
for t in zsh flock sha256sum tar gzip timeout setsid awk readlink python3; do
  command -v "$t" >/dev/null || echo "missing: $t"
done
df -Pm "$HOME" | awk 'NR==2 { print $4 " MB free" }'
systemctl --user show-environment >/dev/null 2>&1 && echo "systemd: yes" || echo "systemd: no"
loginctl show-user "$(id -un)" -p Linger 2>/dev/null
pgrep -u "$(id -u)" -l graphcoded || echo "no graphcoded yet"
```

| Line | What you need |
| --- | --- |
| System | `Linux x86_64`, or `Linux aarch64` |
| glibc | 2.35 or newer, as in Ubuntu 22.04. Alpine does not work |
| `missing:` | No such line. Install what it names |
| Free space | 1000 MB or more |
| `systemd: yes` and `Linger=yes` | Needed for the restart test (5c). See below |
| `no graphcoded yet` | Yes. If a process is shown, tell us before you go on |

`Linger=yes` lets your programs run while you are not logged in. Setup tries to switch it on. If your
system does not allow that, do it yourself: `sudo loginctl enable-linger "$USER"`. Without systemd or
linger everything else works, but nothing starts GraphCode again after a restart of the machine.

**Linux.** GraphCode starts loops through `zsh`, so ask `zsh` what it finds:

```sh
zsh -l -i -c 'for t in zmx claude copilot codex opencode pi agy; do
  p=$(whence -p $t) && echo "$t: $p"; done; echo "--- sessions"; zmx ls'
zsh -l -i -c 'claude --version'
```

- The agent you want to use must be listed and signed in. Start it once by hand to be sure. For
  another agent than Claude Code, put its name into the second line.
- If `zmx` is listed, `zmx ls` must answer without an error. An empty list is fine. If `zmx` is not
  listed at all, setup brings its own.

## 2. A project to test with

**Linux:**

```sh
mkdir -p ~/graphcode-test && cd ~/graphcode-test && git init
```

**Mac.** In the sidebar's ⊕ menu choose **Add Remote Repository…**, enter server, user and
`/home/you/graphcode-test`. Create one loop there and see that it works. This is GraphCode as you
know it; nothing is handed over yet.

## 3. Check that it is on

In a beta there is nothing to switch on. Choose **GraphCode > About GraphCode**. It must show the
version 0.1.92-beta2 or newer, the workspace your test project is in, and `Remote daemons: on`:

```text
Workspace: Default (~/.graphcode)
Remote daemons: on
```

If those lines are missing, quit GraphCode and open it again. If they still are, this build does not
have the feature, or we have switched it off for everyone.

**Only in a stable version** you switch it on yourself. The switch is an empty file. It counts for one
workspace on one Mac, and it must lie in the folder of
**the workspace your test project is in**. This lists the workspaces and their folders, with `*` at the
default one or the one your terminal is set to:

```sh
~/.graphcode/bin/graphcode workspaces
```

**Mac.** Run the one line that fits, with your workspace's name for `NAME`:

```sh
touch ~/.graphcode/remote-daemons.trial        # the project is in the default workspace
touch ~/.graphcode-NAME/remote-daemons.trial   # it is in the workspace NAME
```

Quit GraphCode and open it again. Do it when no loop on this Mac is in the middle of something: a
loop whose terminal is open can be interrupted, and goes on when you open it again. Then look at
**About GraphCode** as above. If the lines are missing, the file is in another workspace's folder.

## 4. Hand the project over

**[screen]** Right-click the project in the sidebar and choose **Hand Over to Its Host…**. GraphCode
first asks the machine whether it can take the project, which can take up to two minutes. Then the
sheet **Hand Over to Its Host** says what will happen. It always shows the warning about another Mac.
The others appear only when they apply:

| What it shows | What to do |
| --- | --- |
| "This Mac's settings will also apply to the projects build-box already runs:" and a list | Go on if that is fine for you |
| "This machine will not start GraphCode by itself after a reboot. Its loops wait until somebody signs in to it or this Mac connects." | Go on, but leave out test 5c. Or see `Linger` in step 1 |
| "If another Mac uses this project with an older GraphCode, update it or remove the project there first. …" | Do that before you go on |
| "This cannot be done now:" and a reason. **Hand Over** is grey | Choose **Cancel**, solve it, and try again. Nothing was changed |

Choose **Hand Over**. The sheet then ticks off six steps: Check both sides, Prepare the host, Pause
changes for a moment, Copy and compare, Switch, Start. You can close it: the work goes on, and the
project's row says **Handing over…**. Click that, or **Show Handover…** in the project's menu, to see
the steps again.

It ends with "build-box runs the project now. Its loops go on while this Mac sleeps or is away."

If GraphCode was closed when it ended, nothing tells you the outcome. If the sheet is open but the Mac's
daemon was away just then, it says "It ended while GraphCode’s daemon on this Mac was not connected."
In both cases look at the project's menu: with
**Take Back to This Mac…** in it, the Linux machine runs the project. Otherwise the Mac does.

You must see:

- [ ] The loop you had keeps running. Its terminal is the same session, not a new one.
- [ ] While the project is paused, a message you send is kept and arrives afterwards.
- [ ] **Pause changes for a moment** is mostly a matter of seconds. While messages are just being typed
      into loops over `ssh` it waits for them, for up to four minutes. That is no fault, and no reason
      to call it off.
- [ ] At the end the project looks as before, and you can open its terminals.

The Mac brings all files itself; the Linux machine needs no internet access for this. It puts these
into your home folder there, never uses `sudo`, and does not touch your shell's startup files:

| Where | What |
| --- | --- |
| `~/.graphcode/versions/` | The programs, one folder per version. The last working one is kept |
| `~/.graphcode/current` | Points to the version in use |
| `~/.graphcode/bin/graphcode` | The command line tool. What was there before is kept and put back on removal |
| `~/.graphcode/bin/zmx` | Only if the machine had no `zmx` |
| `~/.graphcode/host-setup/` | Notes and small scripts of the setup |
| `~/.graphcode/host-daemon.on`, `remote-daemons.on` | Mark this machine as one that runs projects |
| `~/.graphcode/ownership/` | Says for each project who runs it: the Mac or this machine |
| `~/.graphcode/projects/`, `memory/` | The project's loops, mail and notes |
| `~/.config/systemd/user/graphcoded.service` | Starts GraphCode with the machine. Only with systemd and linger |

### Call it off once

**[screen]** Worth one try, best the first time you hand the project over. While the steps run, choose
**Call Off Handover**. The step under way has to end first, which can take many minutes while files are
brought to the machine. Press it once and wait. You can close the sheet.

- [ ] At once the button is grey, the row says **Calling off…**, and the sheet says "It is called off as
      soon as this step ends:" with the name of the step.
- [ ] Then the row says **Undoing…**, and the sheet ends with "The project still runs from this Mac, as
      before."
- [ ] Your loop is still running, and works as before.
- [ ] If the sheet was closed, the row says **Not handed over** until you click it to read why. Only
      if GraphCode was open when it ended.

After about two minutes without news you can press the button again. That does no harm. If the sheet says
that the Mac's daemon "was connected again and may have forgotten that you called it off", call it off
again.

It can be too late, above all with a small project. That is fine. Nothing is undone then, and you can
take the project back (step 6) and hand it over again. You see one of these:

| When | What it says |
| --- | --- |
| You did not press it, and the switch has happened | "It can’t be called off any more, because the switch has happened." |
| You pressed it, and the steps still run | "It was too late to call it off, because the switch has happened. It goes on to its end." |
| You pressed it, and it has ended | "It was too late to call it off: the switch had already happened. You can take the project back." If the sheet was closed, the row says **Not called off** until you click it |

### Is it running, and with which loops?

**Linux:**

```sh
~/.graphcode/bin/graphcode projects
~/.graphcode/bin/graphcode status /home/you/graphcode-test
cat ~/.graphcode/ownership/*.json
systemctl --user status graphcoded --no-pager
readlink ~/.graphcode/current
```

- `projects` lists this machine's projects. While the Mac is connected it also lists the Mac's.
- `status` lists the loops with their state.
- The file must say `"owner":"host"` for your project.
- `systemctl` must say `active (running)`. Without systemd use this instead, which prints the process:
  `ps -o pid,etime,args -p "$(head -n 1 ~/.graphcode/graphcoded.lock)"`

If the `graphcode` command says `graphcoded isn't running`, the hand over did not end well: go to
"If something fails".

## 5. The tests

Note the time at the start of each test. It makes the logs much easier to read.

### a. The Mac asleep

1. Create a goal loop in the project with this goal:

   > Run `sleep 900`. Then append the output of `date -u` to first.txt. Then run
   > `graphcode node create /home/you/graphcode-test --title Second --type goal --goal "Append the output of date -u to second.txt"`.

2. When it is running, put the Mac to sleep with **Apple menu > Sleep**. Leave it for 25 minutes.
3. Wake the Mac, open GraphCode, and compare the times.

**Linux:**

```sh
cd ~/graphcode-test && cat first.txt second.txt
```

**Mac:**

```sh
pmset -g log | grep -E "Entering Sleep|Wake from|DarkWake from" | tail -20
```

- [ ] Both files are there, and both times are inside the time the Mac slept. The times in the files
      are UTC; `pmset` shows local time with its distance from UTC.
- [ ] The app shows both loops, without a restart of the app.
- [ ] Neither loop ran twice: each file has one line.

The second loop is what counts here: only GraphCode itself can start it, so it shows that the Linux
machine did it alone. If `pmset` shows `DarkWake` around those times, the Mac was briefly awake.
Repeat the test with the Mac's Wi-Fi off, and tell us.

### b. Network off and on

1. Have a loop running in the project. Switch the Mac's Wi-Fi off, for five minutes.
2. Send the loop a message from the app.
3. Switch Wi-Fi on again.

**[screen]** While it is off:

- [ ] The globe on the project's row is orange and crossed out.
- [ ] Over the project's loops is a line like `you@build-box: away since 14:02 (…) · loops as of 14:01`,
      and under it "These are the last known loops." It can take a short while to appear.
- [ ] The loops stay visible. Creating and changing them is switched off, and no error windows open.
- [ ] A loop whose terminal is not open shows "The terminal needs you@build-box" and "It opens here by
      itself once the machine is back."
- [ ] The message is accepted. The row shows an envelope with the number of messages that wait. On the
      command line it reads `saved — waiting for …, it goes out when that machine can be reached`.

When it is on again:

- [ ] The project is live again by itself, the envelope is gone, and the message arrived **once**.

### c. Restart the Linux machine

Needs systemd and `Linger=yes`. Have one loop running, and one that waits for you.

**Linux:** `sudo reboot`. Do **not** log in there afterwards. Wait five minutes, then on the **Mac**:

```sh
ssh you@build-box '~/.graphcode/bin/graphcode status /home/you/graphcode-test; uptime'
```

- [ ] It answers, and `uptime` is only a few minutes.
- [ ] Loops that were running go on with their old conversation. They did not start over.
- [ ] Loops that were finished stay finished.

### d. Mail, both ways

**Mac.** Write to the project on the Linux machine. `projects` prints its exact name:

```sh
~/.graphcode/bin/graphcode projects
~/.graphcode/bin/graphcode mail post ssh://you@build-box/home/you/graphcode-test "from the Mac"
```

**Linux:**

```sh
~/.graphcode/bin/graphcode mail post /home/you/graphcode-test "from Linux"
~/.graphcode/bin/graphcode mail list /home/you/graphcode-test
```

- [ ] The list on Linux has both, once each. `mail list` with the `ssh://…` name on the Mac shows
      the same.

Now from Linux to something that lives **on the Mac**: the pinned **Graph** row.

```sh
~/.graphcode/bin/graphcode mail post graphcode://global "from Linux to the Mac"
```

- [ ] It appears in the Mailroom of the Graph row on the Mac.
- [ ] With the Mac's Wi-Fi off, the same command answers `saved — waiting for …`, and the post
      appears once when the Mac is back.

Then to a project in a folder **on the Mac**. Take its path from `projects` on Linux:

```sh
~/.graphcode/bin/graphcode mail post /Users/you/some-project "from Linux to a project on the Mac"
```

- [ ] It appears in that project's Mailroom on the Mac, once.
- [ ] `status` with the same path shows that project's loops.

If you use another workspace than the default one, put `GRAPHCODE_SUPPORT_DIR=~/.graphcode-NAME ` in
front of each `graphcode` command on the Mac.

### e. A new version of GraphCode

Do this when a newer beta comes out while your project runs on the Linux machine. From 0.1.92-beta3 on,
the Mac brings the machine to its own version by itself. Until that is done, the machine goes on
working with its older version.

**Linux,** before:

```sh
readlink ~/.graphcode/current
zsh -l -i -c 'zmx ls'
```

**By itself:**

1. Update GraphCode on the Mac and open it. Do nothing else.
2. **[screen]** About half a minute after the machine is connected, the row says **Updating…**. That can
   take many minutes. You can go on working. Handing over and taking back wait until it is done.
3. The row says nothing any more when the machine runs the new version.

A machine that is away is updated when it is connected again. When the connection is lost in the middle,
the Mac tries again by itself, at first after a minute, later once an hour. Several machines are updated
one after the other.

If the row says **Not updated**, click it to read why, and send us that text. The Mac does not try that
version again on this machine by itself. If the new version did not start there, your other machines wait
too, until you have updated one of them by hand.

To turn it off: **Settings**, **Keep Linux hosts up to date**. The switch is there only while the
feature is on.

**By hand,** when it is turned off, or after **Not updated**:

1. Update GraphCode on the Mac and open it.
2. **[screen]** In the project's menu choose **Update GraphCode on This Host…**. It is there only when
   the machine is connected and its version is known and older than the Mac's.
3. The sheet names both versions: "build-box runs GraphCode … This Mac has …". Choose **Update**.
4. The row says **Updating…**. It can take many minutes, at most 48. It cannot be called off.

It ends with "build-box runs GraphCode … now."

After either way run the two commands on **Linux** again:

- [ ] `current` points to the new version.
- [ ] `zmx ls` lists the same sessions, and your loops went on working.
- [ ] The entry is gone from the project's menu.

If the new version does not start there, the machine goes back to the one it had. If the row says
**Not updated**, click it to read why, and send us that text.

## 6. Take the project back

**[screen]** In the project's menu choose **Take Back to This Mac…**, then **Take Back**. The same six
steps follow, with "Prepare this Mac" as the second. The row says **Taking back…**, and the sheet ends
with "This Mac runs the project again."

If the Linux machine cannot be reached, the app waits for it and tries again by itself. The project
goes on running there meanwhile. **Call Off** ends the waiting.

If you closed the project or removed it from the sidebar, look under **Running on Other Machines** at
the end of the sidebar. **Show** brings it back, and its menu has the same entries.

- [ ] Loops keep running, and what they did on the Linux machine is all there: loops, mail, notes.
- [ ] On Linux, `cat ~/.graphcode/ownership/*.json` now says `"owner":"mac"`. This file stays, so
      that no old copy can take the project again.

## 7. Remove it, and switch it off

Order matters: **first take every project back**, then remove, then switch off.

**Removing it from the Linux machine.** **[screen]** In the project's menu choose **Remove GraphCode's
Daemon from This Host…**, then **Remove**. The entry is there only after the last project was taken
back. The machine is also listed under **Running on Other Machines** as `no project`, with the same
entry in its menu. In that list the entry is there earlier too, but grey, with the reason.

It can take a few minutes and ends with "GraphCode's daemon is gone from build-box." It never happens
by itself. If the machine is not connected, it is refused and says so; nothing is changed then. Please
do not delete the files by hand instead. Then check on **Linux**:

```sh
ls -d ~/.graphcode/versions ~/.graphcode/host-setup ~/.graphcode/current \
  ~/.graphcode/host-daemon.on ~/.config/systemd/user/graphcoded.service
pgrep -u "$(id -u)" -l graphcoded || echo "not running"
```

- [ ] `No such file or directory` five times, and `not running`.
- [ ] Your loops' sessions are still there: `zsh -l -i -c 'zmx ls'`. Setup and removal never end them.

These stay on purpose: the projects and notes in `~/.graphcode`, the records in `ownership/`, and the
logs. If setup switched linger or its own `zmx` on and sessions still need them, those stay too.

**Switching it off.** In a beta it stays on. Your projects run where they did until you hand one over. If
you made the file of step 3 in a stable version, remove it on the **Mac**, then quit and open
GraphCode. For another workspace than the default one the file is in `~/.graphcode-NAME`:

```sh
rm ~/.graphcode/remote-daemons.trial
```

If it is switched off while a project still runs on the Linux machine, nothing breaks. It keeps
running there, About says `off, but a project still runs on its host`, and you can still take it back.
If only GraphCode's daemon was left there, About says `off, but GraphCode’s daemon is still on a host`.

## Known limits

- For a few seconds during a handover, while GraphCode starts on the Linux machine, a loop there
  that sends a message or a Mailroom post can be told
  `not done: the Mac, which runs this, is not connected to this machine`. That message was not
  sent and does not arrive later. The loop is told so and can send it again.
- What one loop sends to another arrives in the order it was sent, also during a handover, with two
  exceptions. When the two machines cannot reach each other for more than a minute just then, newer
  messages can arrive before older ones that still wait. And the message that a connection between two
  loops sends by itself can come up to a minute before earlier ones. None comes twice.
- When a loop's terminal does not answer for a second, for example on a very busy machine, a message
  typed into it can be lost although the sender was told it was accepted. This is older than the
  handover, and local loops have it too. A fix is on its way.
- `accepted` on the command line can also appear for a command that was refused at the same moment as
  another change to the project. Look at `status` or `mail list` when it matters.
- With several projects on one Linux machine, a project's Mailroom can show older posts for a while
  after the connection comes back. Nothing is lost.
- If GraphCode's daemon or the whole machine dies in the moment after it accepted a post, that post can
  be missing. This is older than the handover and does not come from it.
- After a handover that was called off or undone, a new message from the Linux machine can arrive
  before older ones that the Mac is still fetching from there.
- When GraphCode is taken off the Linux machine, messages that still waited there for the Mac are
  fetched by the Mac itself, also after a restart, for up to 30 days. If the machine cannot be reached
  in all that time, the app names it once: "… could not be reached for 30 days. Messages that were
  saved there may be lost."
- A Mailroom keeps the last 200 posts, and separately the last 200 messages between loops. Older ones
  go, on every machine. For the tests this only matters in a busy project.
- If you end the agent of a turn-based loop by hand on the Linux machine, its terminal shows an empty
  shell prompt and does not close. Close the terminal and open the loop again, and the agent is back.

## If something fails

Stop there and do not delete anything. A project that stands still during a hand over is safe: the
app says what it waits for. If the machine cannot be reached for 5 minutes before the switch, the hand
over is undone by itself. Taking a project back waits without a limit, until you choose **Call Off**.

Send us:

1. Which step, what you saw, and at what time.
2. The GraphCode version from **About GraphCode**, and what step 1 printed.
3. The logs, collected like this.

**Linux:**

```sh
mkdir -p ~/graphcode-logs && cd ~/.graphcode && {
  for f in graphcoded.log graphcoded.log.1 dials.log host-setup/state host-setup/start.log; do
    [ ! -f "$f" ] || { echo "=== $f"; tail -n 3000 "$f"; }
  done
  echo "=== version"; readlink current
  echo "=== owner"; cat ownership/*.json
  echo "=== service"; systemctl --user status graphcoded --no-pager
  journalctl --user -u graphcoded -n 200 --no-pager
} 2>&1 | sed -e "s#$HOME#HOME#g" -e "s#$(id -un)#USER#g" -e "s#$(uname -n)#HOST#g" \
  > ~/graphcode-logs/linux.txt
```

**Mac.** Put your Linux machine's name in the first line. For another workspace than the default one, put
`~/.graphcode-NAME` for `~/.graphcode` in the second:

```sh
box=build-box
mkdir -p ~/graphcode-logs && cd ~/.graphcode && {
  for f in graphcoded.log graphcoded.log.1 dials.log; do
    [ ! -f "$f" ] || { echo "=== $f"; tail -n 3000 "$f"; }
  done
} 2>&1 | sed -e "s#$HOME#HOME#g" -e "s#$(id -un)#USER#g" -e "s#$(uname -n)#MAC#g" -e "s#$box#HOST#g" \
  > ~/graphcode-logs/mac.txt
```

The commands take your home folder, user name and machine name out. The logs hold times, project
paths, loop ids and the kinds of commands, and not what you or your loops wrote. A failed connection
can leave up to 200 characters of what the machine printed. **Read both files before you send them**,
and take out project names you want to keep to yourself.

Do **not** send `~/.graphcode/projects`, `memory`, `sessions` or `host-setup/env`. They hold your loops'
texts, their conversations' ids or your shell's settings.

## What was tried when this was written

| Commands | Tried |
| --- | --- |
| Is the Linux machine ready (step 1) | The first block was run on a Mac only, where it named what a Mac lacks. Setup asks the same questions with the same commands, and those run on Linux in our automatic tests. The `ssh` and `zsh` lines were not run |
| `touch`, `rm`, About (steps 3, 7) | Not by hand. Taken from the code and its tests |
| `graphcode workspaces` | On a Mac |
| `graphcode projects`, `status`, `mail post`, `mail list` | Against a test copy of GraphCode on a Mac, once marked as a machine that runs projects |
| `graphcode node create` with a goal, on Linux | In our automatic tests on Linux, x86_64 and arm64 |
| Installing, starting, restarting, removing; sessions keep running | In our automatic tests on Linux, over real `ssh`, with and without systemd |
| Mail that waits for the other machine | In our automatic tests, with `ssh://` projects and in those of the handover below. Not between two real machines |
| From Linux to a project in a folder on the Mac (5d) | Works since the handover was built. Tested between two GraphCode daemons on **one** Mac, also with a cut link and killed daemons, not between two machines |
| `systemctl`, `journalctl`, `loginctl`, `sudo reboot` | Not run as written here. **No test has restarted a real machine** |
| `pmset` | On a Mac that had not slept, so it printed nothing |
| Collecting the logs | With test logs on a Mac, where the service lines are missing. Names were taken out, and no message text was in the log |
| The menus, sheets and rows of steps 4 to 7 | Not run. The words are from the app's code, compared with pictures of some of the sheets |
| Updating the Linux machine (5e) | By itself and by request in our automatic tests on Linux, with two real daemons. Not from the app's menu, and not with a real release |
| A whole handover, there and back (steps 4 and 6) | In our automatic tests on Linux: two real GraphCode daemons, the "Mac's" and the machine's, over real `ssh`, with a stand-in for the agent. Also with the link cut (24 of 24 went well), with either daemon killed in most of the steps, and with the link cut 104 times in an hour. Sessions kept running. In one earlier run a post was lost when a daemon was killed; it did not happen again in 13 repeats, and the cause is not proven |
| The same with your Mac, your Linux machine and a real agent | **Not run.** Nor the Mac's sleep, nor a restart of the Linux machine. That is what this test is for |
