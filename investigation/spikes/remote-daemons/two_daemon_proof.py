#!/usr/bin/env python3
"""A Mac and two hosts, each with a real graphcoded, joined by real ssh on this Mac, and
driven only through the real `graphcode`.

Usage: two_daemon_proof.py <folder with graphcode and graphcoded> [--before <graphcoded>]
                           [--only <part>] [--rounds <n>]

The parts run side by side, each with three daemons and folders of its own.

A send that `graphcode` reports as done must arrive exactly once and in order. One it reports
as failed may arrive once or not at all. That is the rule every check here uses.

Nothing reaches a real host, account or home. The hosts are codespaces by name. The daemon
runs from a copy whose path to `gh` is replaced by a stand-in, which starts ssh with a
configuration of its own, to an sshd of its own, on this Mac. `--before` compares the replies
of an older daemon while the feature is off.
"""

import argparse
import collections
import contextlib
import json
import os
import re
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import uuid

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "relay-crash"))
import throwaway  # noqa: E402

GH = b"/opt/homebrew/bin/gh"
GLOBAL = "graphcode://global"
# `graphcode` waits 10 seconds for an answer, and asks twice: it opens the project, then sends
# the command. Only a Mac that hangs may take the time of both.
CLIENT_LIMIT = 10
BOTH_ANSWERS = 2 * CLIENT_LIMIT
# Each side looks at its outbox every 10 seconds, so a second copy may come this late.
SECOND_COPY = 15
failures = []


def check(name, condition, detail=""):
    print(("PASS " if condition else "FAIL ") + name + ("" if condition else f": {detail}"), flush=True)
    if not condition:
        failures.append(name)


def until(condition, limit=60):
    deadline = time.monotonic() + limit
    while time.monotonic() < deadline:
        if condition():
            return True
        time.sleep(0.25)
    return bool(condition())


def write(path, text="", mode=0o600):
    with open(path, "w") as file:
        file.write(text)
    os.chmod(path, mode)


class Machine:
    """One graphcoded with its own support folder, home and zmx folder."""

    def __init__(self, rig, name, support):
        self.rig, self.name, self.support = rig, name, support
        self.home = f"{rig.root}/{name}"
        os.makedirs(support, exist_ok=True)
        os.makedirs(f"{rig.root}/z-{name}", exist_ok=True)
        self.env = {
            k: v for k, v in os.environ.items()
            if not k.startswith(("ZMX", "GRAPHCODE", "CLAUDE", "SSH_"))}
        self.env.update(
            GRAPHCODE_SUPPORT_DIR=support, ZMX_DIR=f"{rig.root}/z-{name}", HOME=self.home,
            PATH="/usr/bin:/bin:/usr/sbin:/sbin")
        self.process = None
        self.unread = []

    def start(self):
        throwaway.require(self.env)
        self.process = subprocess.Popen(
            [f"{self.rig.root}/bin/graphcoded"], env=self.env, cwd=self.home,
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if not until(self.answers, 20):
            sys.exit(f"{self.name}: graphcoded did not start")

    def answers(self):
        client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            client.connect(f"{self.support}/graphcoded.sock")
            return True
        except OSError:
            return False
        finally:
            client.close()

    def kill(self):
        if self.process:
            self.process.kill()
            self.process.wait()
            self.process = None

    def signal(self, number):
        self.process.send_signal(number)

    def run(self, *arguments):
        throwaway.require(self.env)
        started = time.monotonic()
        done = subprocess.run(
            [f"{self.rig.root}/bin/graphcode", *arguments], env=self.env, cwd=self.home,
            capture_output=True, text=True, timeout=60)
        done.seconds = time.monotonic() - started
        done.text = (done.stdout + done.stderr).strip()
        return done

    def ask_as_app(self, *commands):
        """What the app does, which `graphcode` cannot: add a project. Returns what it is told."""
        told = b""
        with contextlib.closing(socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)) as client:
            client.connect(f"{self.support}/graphcoded.sock")
            client.settimeout(1)
            for command in commands:
                data = json.dumps(command).encode()
                client.sendall(struct.pack(">I", len(data)) + data)
            with contextlib.suppress(OSError):
                while data := client.recv(1 << 16):
                    told += data
        return told.decode(errors="replace")

    def posts(self, project):
        """`None` when the room could not be read, which says nothing about what is in it."""
        listed = self.run("mail", "list", project, "--json")
        if listed.returncode != 0:
            self.unread.append(f"{listed.seconds:.1f} s, exit {listed.returncode}: {listed.text}")
            return None
        found = json.loads(listed.stdout)
        found = found if isinstance(found, list) else found.get("posts", [])
        return [post["body"] for post in found]


class Rig:
    def __init__(self, binaries, flag=True, daemon=None):
        # The stand-in's path has to be as long as the one it replaces: 20 bytes.
        self.root = tempfile.mkdtemp(prefix="g2d", dir="/tmp")
        while len(f"{self.root}/bin/gh") != len(GH):
            os.rmdir(self.root)
            self.root = "/tmp/g2d" + os.urandom(3).hex()[:5]
            os.mkdir(self.root, 0o700)
        self.sshd = None
        self.machines = []
        self.install(binaries, daemon or f"{binaries}/graphcoded")
        self.mac = self.add("m", f"{self.root}/m/s")
        self.a = self.add("a", f"{self.root}/a/.graphcode")
        self.b = self.add("b", f"{self.root}/b/.graphcode")
        if flag:
            write(f"{self.mac.support}/remote-daemons.on")
            for host in (self.a, self.b):
                write(f"{host.support}/host-daemon.on")
        for host in (self.a, self.b):
            for folder in ("app", "own"):
                os.makedirs(f"{host.home}/{folder}")
        os.makedirs(f"{self.root}/m/app")
        self.local = os.path.realpath(f"{self.root}/m/app")

    def add(self, name, support):
        machine = Machine(self, name, support)
        self.machines.append(machine)
        return machine

    def name(self, host, folder="app"):
        """The Mac's name for a folder on a host."""
        return f"codespace://{host.name}{os.path.realpath(host.home)}/{folder}"

    def install(self, binaries, daemon):
        os.makedirs(f"{self.root}/bin")
        shutil.copy2(f"{binaries}/graphcode", f"{self.root}/bin/graphcode")
        with open(daemon, "rb") as file:
            code = file.read()
        code = code.replace(GH, f"{self.root}/bin/gh".encode())
        if GH in code or f"{self.root}/bin/gh".encode() not in code:
            sys.exit(f"refusing to run: the path to gh in {daemon} could not be replaced")
        path = f"{self.root}/bin/graphcoded"
        with open(path, "wb") as file:
            file.write(code)
        os.chmod(path, 0o755)
        subprocess.run(["codesign", "-f", "-s", "-", path], check=True, capture_output=True)
        write(
            f"{self.root}/bin/gh",
            f"""#!/bin/bash
[ "$1 $2 $3" = "codespace ssh -c" ] || {{ [ "$1" = api ] && echo Available; exit 0; }}
name=$4; shift 5
last="${{@: -1}}"; options=("${{@:1:$#-1}}")
exec /usr/bin/ssh -F {self.root}/ssh/config "${{options[@]}}" "$name" -- "$last"
""", 0o755)

    def start_sshd(self):
        ssh = f"{self.root}/ssh"
        os.makedirs(ssh)
        with contextlib.closing(socket.socket()) as probe:
            probe.bind(("127.0.0.1", 0))
            port = probe.getsockname()[1]
        for key in ("host", "a", "b"):
            subprocess.run(
                ["/usr/bin/ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", f"{ssh}/{key}"],
                check=True)
        allowed, config = "", ""
        for host in (self.a, self.b):
            name = host.name
            write(
                f"{ssh}/session-{name}",
                f"""#!/bin/sh
export HOME={host.home} GRAPHCODE_SUPPORT_DIR={host.support} ZMX_DIR={host.env['ZMX_DIR']}
echo $PPID >> {ssh}/sessions-{name}
exec /bin/sh -c "$SSH_ORIGINAL_COMMAND"
""", 0o755)
            with open(f"{ssh}/{name}.pub") as file:
                allowed += f'command="{ssh}/session-{name}" {file.read()}'
            config += f"""Host {name}
  HostName 127.0.0.1
  Port {port}
  IdentityFile {ssh}/{name}
  IdentitiesOnly yes
  IdentityAgent none
  StrictHostKeyChecking no
  UserKnownHostsFile /dev/null
  LogLevel ERROR
"""
        write(f"{ssh}/authorized", allowed)
        write(f"{ssh}/config", config)
        write(
            f"{ssh}/sshd_config",
            f"Port {port}\nListenAddress 127.0.0.1\nHostKey {ssh}/host\n"
            f"AuthorizedKeysFile {ssh}/authorized\nUsePAM no\nStrictModes no\nPidFile none\n")
        self.sshd = subprocess.Popen(
            ["/usr/sbin/sshd", "-D", "-f", f"{ssh}/sshd_config", "-E", f"{ssh}/sshd.log"])

    def connections(self, host):
        """The sshd process behind each connection to `host` that is still up."""
        try:
            with open(f"{self.root}/ssh/sessions-{host.name}") as file:
                found = [int(line) for line in file]
        except OSError:
            return []
        return [pid for pid in found if alive(pid)]

    def cut(self, host):
        for pid in self.connections(host):
            with contextlib.suppress(OSError):
                os.kill(pid, signal.SIGKILL)

    def hand_over(self):
        """The hosts know their projects before the Mac's list says so, as in a handover."""
        for host in (self.a, self.b):
            host.start()
            host.ask_as_app(
                {"restoreOpenProjects": {}}, {"openProject": {"path": f"{host.home}/app"}})
        listed = [
            {"host": f"codespace://{h.name}", "macName": self.name(h)} for h in (self.a, self.b)]
        write(
            f"{self.mac.support}/remote-delegated.json",
            json.dumps({"projects": listed, "version": 1}, separators=(",", ":")))
        self.mac.start()
        self.mac.ask_as_app(
            {"restoreOpenProjects": {}}, {"openProject": {"path": self.local}},
            *({"openProject": {"path": self.name(h, f)}}
              for h in (self.a, self.b) for f in ("app", "own")))

    def is_joined(self):
        return all(
            os.path.exists(f"{h.support}/hub-names.json")
            and os.path.exists(f"{h.support}/hub-recents.json")
            and self.mac.posts(self.name(h)) is not None and h.posts(GLOBAL) is not None
            for h in (self.a, self.b))

    def stop(self):
        for machine in self.machines:
            machine.kill()
        for host in (self.a, self.b):
            self.cut(host)
        if self.sshd:
            self.sshd.kill()
            self.sshd.wait()
        # Every script and ssh the daemons started names this folder.
        for _ in range(40):
            left = subprocess.run(
                ["pgrep", "-f", self.root], capture_output=True, text=True).stdout.split()
            if not left:
                break
            time.sleep(0.25)
        check("nothing is left running", not left, left)
        for pid in left:
            with contextlib.suppress(OSError):
                os.kill(int(pid), signal.SIGKILL)
        if failures:
            print(f"NOTE the daemons' folders and logs are kept in {self.root}")
        else:
            shutil.rmtree(self.root, ignore_errors=True)


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


class Burst:
    """Posts one after another from one machine to one project."""

    def __init__(self, title, sender, project, owner, owners_name, count):
        self.title, self.sender, self.project = title, sender, project
        self.owner, self.owners_name, self.count = owner, owners_name, count
        self.sent, self.failed, self.slowest = [], {}, 0
        self.words = collections.Counter()
        self.thread = threading.Thread(target=self.send)

    def send(self):
        for number in range(self.count):
            text = f"{self.title} {number:03}"
            done = self.sender.run("mail", "post", self.project, text)
            self.slowest = max(self.slowest, done.seconds)
            self.words[re.sub(r"#\d+", "#n", done.text)[:80]] += 1
            if done.returncode == 0:
                self.sent.append(text)
            else:
                self.failed[text] = f"exit {done.returncode}: {done.text}"
                time.sleep(0.2)

    def arrived(self):
        found = self.owner.posts(self.owners_name)
        return None if found is None else [t for t in found if t.startswith(self.title + " ")]

    judged = []

    @classmethod
    def judge_again(cls):
        """The whole rule once more. Only a message reported as failed may still have come."""
        time.sleep(SECOND_COPY)
        faults = []
        for burst in cls.judged:
            before = burst.got
            after = burst.read()
            if after != before:
                print(f"NOTE {burst.title} changed: before {before} after {after} failed {burst.failed}")
            missing = [t for t in before or [] if t not in (after or [])]
            if after is None or missing or burst.faults(after):
                faults.append(f"{burst.title}: gone {missing}, {burst.faults(after or [])}")
        check(
            f"{SECOND_COPY} s later the rule still holds, in {len(cls.judged)} bursts", not faults,
            faults)
        cls.judged.clear()

    def read(self):
        """What arrived. A room that cannot be read is read again; each failure is printed."""
        self.owner.unread.clear()
        deadline = time.monotonic() + 30
        while (found := self.arrived()) is None and time.monotonic() < deadline:
            time.sleep(0.25)
        for reason in self.owner.unread:
            print(f"NOTE {self.title}: the room could not be read: {reason}")
        return found

    def faults(self, got):
        lost = [t for t in self.sent if t not in got]
        twice = [t for t, n in collections.Counter(got).items() if n > 1]
        order = got if got != sorted(got) else []
        return {k: v for k, v in (("lost", lost), ("twice", twice), ("order", order)) if v}

    def judge(self, limit=90, within=CLIENT_LIMIT):
        wanted = set(self.sent)
        until(lambda: wanted <= set(self.arrived() or []), limit)
        self.got = self.read()
        self.judged.append(self)
        got = self.got or []
        check(
            f"{self.title}: {len(self.sent)} reported sent, {len(self.failed)} reported failed, "
            f"{len(got)} arrived, once and in order",
            self.sent and self.got is not None and not self.faults(got),
            f"{self.faults(got)} failed {self.failed} said {dict(self.words)}")
        check(
            f"{self.title}: every command done within {within} s", self.slowest < within,
            f"{self.slowest:.1f} s")
        return self


def ways(rig):
    """Every direction a message can take: name, sender, project, owner, the owner's name."""
    app = lambda host: f"{host.home}/app"  # noqa: E731
    # As the Mac's own list spells it, which is what a loop is told.
    local = rig.local[len("/private"):] if rig.local.startswith("/private/tmp/") else rig.local
    return [
        ("mac to host", rig.mac, rig.name(rig.a), rig.a, app(rig.a)),
        ("host to mac", rig.a, rig.name(rig.a, "own"), rig.mac, rig.name(rig.a, "own")),
        ("host to host", rig.a, rig.name(rig.b), rig.b, app(rig.b)),
        ("host to global", rig.b, GLOBAL, rig.mac, GLOBAL),
        ("host to a folder of the mac", rig.a, local, rig.mac, local),
    ]


def disturb(rig, title, count, act, only=None):
    """Bursts in every direction at once, with `act` in the middle of them."""
    bursts = [
        Burst(f"{title}, {name}", *way, count) for name, *way in ways(rig)
        if only is None or name in only]
    for burst in bursts:
        burst.thread.start()
    act(bursts)
    for burst in bursts:
        burst.thread.join()
    for burst in bursts:
        burst.judge()


def halfway(bursts):
    until(lambda: all(len(b.sent) + len(b.failed) >= b.count // 3 for b in bursts), 60)


def quiet(rig):
    print("-- everything up")
    for name, sender, project, owner, owners_name in ways(rig):
        burst = Burst(f"quiet, {name}", sender, project, owner, owners_name, 5)
        burst.send()
        burst.judge(20)
        check(
            f"quiet, {name}: none says that it waits",
            not any("waiting" in words for words in burst.words), dict(burst.words))
    made = rig.mac.run(
        "node", "create", rig.name(rig.a), "--title", "Target", "--type", "turn", "--check", "x",
        "--prompt", "y")
    loop = re.search(r"[0-9A-F-]{36}", made.text)
    check("the Mac makes a loop on a host", made.returncode == 0 and loop, made.text)
    shown = rig.a.run("status", f"{rig.a.home}/app")
    check("the host has that loop", loop and loop[0] in shown.text, shown.text)
    for name, sender in (("the Mac", rig.mac), ("another host", rig.b), ("the host itself", rig.a)):
        done = sender.run("node", "send", rig.name(rig.a), loop[0], f"letter from {name}")
        check(f"{name} writes to that loop", done.returncode == 0, done.text)
        check(
            f"the letter from {name} arrives once",
            until(lambda: len([
                t for t in rig.a.posts(f"{rig.a.home}/app") or []
                if f"letter from {name}" in t]) == 1, 20), rig.a.posts(f"{rig.a.home}/app"))
    gone = rig.b.run("node", "send", rig.name(rig.a), "00000000-0000-4000-8000-000000000000", "x")
    check("a loop that does not exist is refused", gone.returncode != 0, gone.text)


def host_status(rig):
    print("-- what graphcode status says of a host")
    name = rig.name(rig.a)
    CLOCK = r"\d\d:\d\d"

    def line():
        shown = rig.mac.run("status", name)
        found = [text.strip() for text in shown.stdout.splitlines() if text.strip().startswith("a: ")]
        return (found[0] if len(found) == 1 else f"{len(found)} lines: {shown.text}"), shown.seconds

    text, seconds = line()
    check("a host that is up is connected", text == "a: connected", text)
    check("it is told at once", seconds < 1, seconds)
    for title, machine, project in (
            ("a project on this Mac", rig.mac, rig.local),
            ("the host itself", rig.a, f"{rig.a.home}/app")):
        shown = machine.run("status", project)
        check(f"{title}: no such line", shown.returncode == 0 and " a: " not in shown.text, shown.text)
    rig.a.kill()
    away = rf"a: away since {CLOCK} \(.+\) · loops as of {CLOCK}"
    check("without its daemon it is away", until(lambda: re.fullmatch(away, line()[0]), 30), line()[0])
    for text in ("one", "two"):
        rig.mac.run("mail", "post", name, text)
    waits = until(lambda: re.fullmatch(away + " · 2 messages wait", line()[0]), 10)
    check("what waits is counted", waits, line()[0])
    rig.mac.kill()
    rig.mac.start()
    waits = until(lambda: re.fullmatch(away + " · 2 messages wait", line()[0]), 30)
    check("also after the Mac's daemon restarts", waits, line()[0])
    rig.a.start()
    check("then it is connected and nothing waits", until(lambda: line()[0] == "a: connected", 60), line()[0])
    check(
        "both posts have arrived", until(lambda: rig.a.posts(f"{rig.a.home}/app") == ["one", "two"], 20),
        rig.a.posts(f"{rig.a.home}/app"))


def unknown_folder(rig):
    print("-- a folder nobody knows")
    os.makedirs(f"{rig.a.home}/stray", exist_ok=True)
    before = {m.name: m.run("projects").text for m in rig.machines}
    for arguments in (["status"], ["mail", "list"], ["mail", "post"]):
        extra = ["hello"] if arguments[-1] == "post" else []
        done = rig.a.run(*arguments, f"{rig.a.home}/stray", *extra)
        check(
            f"{' '.join(arguments)} is refused in words",
            done.returncode != 0 and "knows no project" in done.text, done.text)
    after = {m.name: m.run("projects").text for m in rig.machines}
    check("no project appears on any machine", before == after, (before, after))


def link_cut(rig):
    print("-- the link cut before, during and after a send")

    def away(host, act):
        # Without sshd the Mac cannot come back until the send is over.
        rig.sshd.send_signal(signal.SIGSTOP)
        rig.cut(host)
        act()
        rig.sshd.send_signal(signal.SIGCONT)

    burst = Burst("cut before, mac to host", *ways(rig)[0][1:], 5)
    away(rig.a, burst.send)
    check(
        "cut before: the sender is told that it waits",
        any("waiting for codespace://a" in w for w in burst.words), dict(burst.words))
    burst.judge()
    burst = Burst("cut before, host to mac", *ways(rig)[1][1:], 5)
    away(rig.a, burst.send)
    check(
        "cut before: a host's sender is told that it waits",
        any("waiting for the Mac" in w for w in burst.words), dict(burst.words))
    burst.judge()

    def during(bursts):
        halfway(bursts)
        rig.cut(rig.a)
        rig.cut(rig.b)

    disturb(rig, "cut during", 15, during)
    for name, *way in ways(rig):
        burst = Burst(f"cut after, {name}", *way, 1)
        burst.send()
        rig.cut(rig.a)
        rig.cut(rig.b)
        burst.judge()


def kills(rig, first, rounds):
    """Every machine in turn, so that what one burst left is still judged after later kills."""
    print("-- kill -9 of each daemon during a send")
    order = [(rig.mac, "the Mac"), (rig.a, "host a"), (rig.b, "host b")]
    for turn in range(rounds):
        for machine, title in order[first:] + order[:first]:

            def act(bursts, machine=machine):
                halfway(bursts)
                machine.kill()
                time.sleep(1)
                machine.start()

            disturb(rig, f"kill {title} {turn + 1}", 12, act)


def slow_mac(rig):
    print("-- the Mac's daemon answers slowly")
    over = threading.Event()

    def act(bursts):
        def limp():
            while not over.is_set():
                rig.mac.signal(signal.SIGSTOP)
                time.sleep(1.5)
                rig.mac.signal(signal.SIGCONT)
                time.sleep(0.3)

        limping = threading.Thread(target=limp)
        limping.start()
        for burst in bursts:
            burst.thread.join()
        over.set()
        limping.join()

    disturb(rig, "slow", 8, act, only=("host to mac", "host to host", "host to global"))
    rig.mac.signal(signal.SIGSTOP)
    burst = Burst("hung, host to mac", *ways(rig)[1][1:], 2)
    burst.send()
    own = rig.a.run("mail", "post", f"{rig.a.home}/app", "own work")
    listed = rig.a.run("mail", "list", rig.name(rig.a, "own"))
    rig.mac.signal(signal.SIGCONT)
    check(
        "hung: the sender is told that it waits",
        all("waiting for the Mac" in w for w in burst.words), dict(burst.words))
    check(
        "hung: what cannot wait fails with a reason",
        listed.returncode != 0 and "the Mac" in listed.text and listed.seconds < BOTH_ANSWERS,
        f"{listed.seconds:.1f} s {listed.text}")
    check(
        "hung: the host's own project does not notice", own.returncode == 0 and own.seconds < 2,
        f"{own.seconds:.1f} s {own.text}")
    burst.judge(within=BOTH_ANSWERS)


def supplies(rig):
    """A host's daemon looks at these files for each launch, so the files are what counts."""
    print("-- settings and followed templates")
    chosen, sent = f"{rig.mac.support}/settings.json", f"{rig.a.support}/settings-from-mac.json"
    secret = "PROOF_TOKEN=do-not-send"

    def text(path):
        with contextlib.suppress(OSError):
            with open(path) as file:
                return file.read()
        return ""

    def choose(mode):
        write(chosen, json.dumps(
            {"claudePermissionMode": mode, "nod": {"shellAllowlist": [secret]}}))

    def has(mode):
        return f'"{mode}"' in text(sent)

    def problems():
        return text(f"{rig.mac.support}/host-supplies.json")

    check("the settings came with the connection", has("auto"), text(sent))
    choose("manual")
    check("a change reaches the host", until(lambda: has("manual"), 40), text(sent))
    rig.sshd.send_signal(signal.SIGSTOP)
    rig.cut(rig.a)
    choose("acceptEdits")
    time.sleep(12)
    check("nothing arrives while the link is cut", has("manual"), text(sent))
    check("the Mac says that the host is away", '"isAway":true' in problems(), problems())
    rig.sshd.send_signal(signal.SIGCONT)
    check("the change arrives after the cut", until(lambda: has("acceptEdits"), 90), text(sent))
    rig.a.kill()
    choose("dontAsk")
    time.sleep(1)
    rig.a.start()
    check("and after the host's daemon was killed", until(lambda: has("dontAsk"), 90), text(sent))
    write(chosen, "{")
    check(
        "a damaged settings.json is reported",
        until(lambda: "settings.json cannot be read" in problems(), 40), problems())
    check("and does not become the defaults", has("dontAsk"), text(sent))
    choose("dontAsk")
    check("the host's own settings.json was not made", not os.path.exists(f"{rig.a.support}/settings.json"))

    followed, private = "11111111-1111-4111-8111-111111111111", "22222222-2222-4222-8222-222222222222"
    folder = f"{rig.mac.support}/templates"
    os.makedirs(folder, exist_ok=True)

    def template(name, identity, body):
        write(f"{folder}/{name}.md", f"---\nid: {identity}\nname: {name}\nshape: composite\n---\n\n{body}\n")

    def kept():
        base = f"{rig.a.support}/templates-from-mac"
        return {
            name: text(os.path.join(where, name))
            for where, _, names in os.walk(base) for name in names}

    template("Nightly", followed, "first text")
    template("Mine", private, secret)
    project = rig.name(rig.a)
    draft = {
        "title": "Follows", "loopType": "proactive",
        "templateFollow": {"id": followed, "name": "Nightly", "missing": False}}
    rig.mac.ask_as_app(
        {"openProject": {"path": project}},
        {"graphCommand": {"projectPath": project, "command": {"createNode": {"_0": draft}}}})
    file = f"{followed}.md"
    check(
        "a followed template arrives, and only that one",
        until(lambda: "first text" in kept().get(file, "") and len(kept()) == 1, 40), kept())
    found = subprocess.run(["grep", "-rls", secret, rig.a.home], capture_output=True, text=True).stdout
    check("nothing private is on the host", not found, found)
    template("Nightly", followed, "second text")
    check("an edit follows", until(lambda: "second text" in kept().get(file, ""), 40), kept())
    write(f"{folder}/Nightly.md", "")
    check(
        "a template that cannot be read is reported",
        until(lambda: "Nightly.md cannot be read" in problems(), 40), problems())
    time.sleep(12)
    check("and the host keeps its copy", "second text" in kept().get(file, ""), kept())
    os.remove(f"{folder}/Nightly.md")
    check("one that is deleted goes", until(lambda: not kept(), 40), kept())
    check("nothing is left to report", until(lambda: "cannot" not in problems(), 20), problems())


def deletion(rig):
    print("-- Delete Loops on a host's project")
    project, owned = rig.name(rig.a), f"{rig.mac.support}/remote-delegated.json"

    def loops(machine, name):
        return machine.run("status", name).stdout

    def ask(command):
        return rig.mac.ask_as_app({"openProject": {"path": project}}, command)

    def make(title):
        draft = {"title": title, "loopType": "turnBased", "firstInstruction": "Look"}
        ask({"graphCommand": {"projectPath": project, "command": {"createNode": {"_0": draft}}}})

    with open(owned) as file:
        before = file.read()
    make("Oldloop")
    check("a loop made on the Mac is on the host",
          until(lambda: "Oldloop" in loops(rig.a, f"{rig.a.home}/app"), 40))
    rig.sshd.send_signal(signal.SIGSTOP)
    rig.cut(rig.a)
    said = ask({"deleteProjectGraph": {"path": project}})
    check("while the host is away the Mac refuses",
          "not done, " in said and "recentProjectsListed" not in said, said[-400:])
    rig.sshd.send_signal(signal.SIGCONT)
    check("the loop is still there after the cut",
          until(lambda: rig.is_joined() and "Oldloop" in loops(rig.mac, project), 90))
    said = ask({"deleteProjectGraph": {"path": project}})
    check("the answer is a list without the project",
          project not in said.partition("recentProjectsListed")[2] and "recentProjectsListed" in said, said[-400:])
    check("the host has deleted it",
          until(lambda: "Oldloop" not in loops(rig.a, f"{rig.a.home}/app"), 40))
    check("the Mac shows none", "Oldloop" not in loops(rig.mac, project))
    with open(owned) as file:
        check("the host still owns the project", file.read() == before)
    make("Newloop")
    check("a new loop goes to the host",
          until(lambda: "Newloop" in loops(rig.a, f"{rig.a.home}/app"), 40))


def stand_in(machine):
    """A zmx that only notes what it is asked. A daemon looks in its own folder first."""
    write(
        f"{machine.support}/bin/zmx",
        f"""#!/bin/sh
cd {machine.support} && touch sessions && echo "$*" >> zmx-calls
case "$1" in
  run) echo "$2" >> sessions ;;
  get) grep -qx "$2" sessions ;;
  kill) grep -vx "$2" sessions > left; mv left sessions ;;
  ls) while read -r name; do printf 'name=%s\\tpid=999999\\tclients=0\\n' "$name"; done < sessions ;;
esac
""", 0o755)


def opening(rig):
    print("-- graphcode node open")
    for machine in (rig.mac, rig.a):
        for folder in (f"{machine.support}/bin", f"{machine.home}/agents"):
            os.makedirs(folder, exist_ok=True)
        stand_in(machine)
        # The daemon stops a loop whose agent it cannot find. This one is found and never run.
        write(f"{machine.home}/agents/claude", "#!/bin/sh\nexit 1\n", 0o755)
        write(f"{machine.home}/.zshrc", f"export PATH={machine.home}/agents:$PATH\n")

    def launches(machine, loop):
        with contextlib.suppress(OSError):
            with open(f"{machine.support}/zmx-calls") as file:
                return sum(line.startswith(f"run graphcode-{loop} ") for line in file)
        return 0

    def make(project, kind):
        loop = str(uuid.uuid4()).upper()
        draft = {"id": loop, "title": "Look", "loopType": kind, "firstInstruction": "Look"}
        rig.mac.ask_as_app(
            {"openProject": {"path": project}},
            {"graphCommand": {"projectPath": project, "command": {"createNode": {"_0": draft}}}})
        return loop

    theirs, here = rig.name(rig.a), f"{rig.a.home}/app"
    for kind in ("turnBased", "sketch"):
        loop = make(theirs, kind)
        check(f"a {kind} loop is on the host", until(lambda: loop in rig.a.run("status", here).stdout, 40))
        time.sleep(2)
        check("making it starts nothing", launches(rig.a, loop) == 0)
        said = rig.a.run("node", "open", here, loop)
        check("opening it is answered", said.returncode == 0, said.text)
        check("and starts it once", until(lambda: launches(rig.a, loop) == 1, 20), launches(rig.a, loop))
        said = rig.a.run("node", "open", theirs, loop)
        time.sleep(2)
        check("the Mac's name works too, and a running loop is left alone",
              said.returncode == 0 and launches(rig.a, loop) == 1, said.text)
        rig.a.run("node", "stop", here, loop)
        said = rig.a.run("node", "open", here, loop)
        check("a stopped one is refused", said.returncode == 3 and "stopped" in said.text, said.text)
    loop = make(theirs, "turnBased")
    until(lambda: loop in rig.a.run("status", here).stdout, 40)
    said = rig.a.run("node", "open", here, loop, "--check")
    time.sleep(2)
    check("asking whether a loop is over starts nothing",
          said.returncode == 0 and launches(rig.a, loop) == 0, said.text)
    # What the app sends when the loop's pane ends.
    rig.mac.ask_as_app(
        {"openProject": {"path": theirs}},
        {"graphCommand": {"projectPath": theirs, "command": {"nodeCheckApproved": {"_0": loop}}}})
    until(lambda: rig.a.run("node", "open", here, loop, "--check").returncode == 3, 20)
    for option in ("--check", "--unless-finished"):
        said = rig.a.run("node", "open", here, loop, option)
        check(f"a finished one is not opened with {option}",
              said.returncode == 3 and "finished" in said.text, said.text)
    check("so nothing was started for it", launches(rig.a, loop) == 0)
    said = rig.a.run("node", "open", here, str(uuid.uuid4()))
    check("so is one that is not there", said.returncode == 3 and "no loop" in said.text, said.text)
    mine = make(rig.local, "turnBased")
    said = rig.mac.run("node", "open", rig.local, mine)
    time.sleep(2)
    check("a daemon that is no host leaves it to the pane",
          said.returncode == 0 and launches(rig.mac, mine) == 0, said.text)
    rig.a.kill()
    said = rig.a.run("node", "open", here, mine)
    check("without a daemon it can be asked again", said.returncode in (69, 75), said.text)
    rig.a.start()


def plain(text, rig):
    """`text` without what differs from run to run. Project files are named by a hash of a
    path in the throwaway folder."""
    text = text.replace(os.path.realpath(rig.root), "ROOT").replace(rig.root, "ROOT")
    text = re.sub(r"[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}", "ID", text)
    text = re.sub(r"v1-[0-9a-f]{64}", "HASH", text)
    return re.sub(r": \d{9}(\.\d+)?", ": DATE", text)


def raw_replies(binary, binaries):
    """Every frame one plain client reads, and the files the daemon leaves."""
    rig = Rig(binaries, flag=False, daemon=binary)
    try:
        mac = rig.mac
        mac.start()
        project = rig.local
        room = {"projectPath": project, "query": {"selection": {"board": {}}}}
        draft = {"title": "one", "loopType": "turnBased", "firstInstruction": "x"}
        replies = b""
        with contextlib.closing(socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)) as client:
            client.connect(f"{mac.support}/graphcoded.sock")
            client.settimeout(0.6)
            for command in (
                {"listRecentProjects": {}}, {"openProject": {"path": project}},
                {"graphCommand": {"projectPath": project, "command": {"createNode": {"_0": draft}}}},
                {"graphCommand": {"projectPath": project, "command": {
                    "mailroomPost": {"text": "hello"}}}},
                {"mailbox": room}, {"openGlobalGraph": {}},
                {"openProject": {"path": "codespace://a/srv/app"}},
                {"nameProjects": {"_0": []}}, {"hostSettings": {"_0": {}}}, {"listRecentProjects": {}},
            ):
                data = json.dumps(command).encode()
                client.sendall(struct.pack(">I", len(data)) + data)
                with contextlib.suppress(socket.timeout):
                    while part := client.recv(1 << 20):
                        replies += part
        frames = []
        while len(replies) >= 4:
            size = struct.unpack(">I", replies[:4])[0]
            frames.append(plain(json.dumps(json.loads(replies[4:4 + size]), sort_keys=True), rig))
            replies = replies[4 + size:]
        files = sorted(
            plain(os.path.relpath(os.path.join(folder, name), mac.support), rig)
            for folder, _, names in os.walk(mac.support) for name in names)
        return frames, files
    finally:
        rig.stop()


def flag_off(binaries, before):
    print("-- the flag off and nothing handed over")
    rig = Rig(binaries, flag=False)
    try:
        rig.mac.start()
        rig.mac.ask_as_app({"restoreOpenProjects": {}}, {"openProject": {"path": rig.local}})
        burst = Burst("off, on the Mac", rig.mac, rig.local, rig.mac, rig.local, 5)
        burst.send()
        burst.judge(5)
        Burst.judge_again()
        new = [
            name for name in os.listdir(rig.mac.support)
            if name.startswith(("hub", "host-")) or name in ("relay", "hosted", "t", "remote-delegated.json")]
        check("no file of this feature appears, also after a sweep", not new, new)
        ssh = subprocess.run(
            ["pgrep", "-f", f"ssh -F {rig.root}"], capture_output=True, text=True).stdout
        check("no ssh runs", not ssh, ssh)
    finally:
        rig.stop()
    if before:
        old, new = raw_replies(before, binaries), raw_replies(f"{binaries}/graphcoded", binaries)
        check(
            f"the {len(new[0])} replies are those of the older daemon", old[0] and old[0] == new[0],
            [pair for pair in zip(old[0], new[0]) if pair[0] != pair[1]] or (len(old[0]), len(new[0])))
        check("so are the files", old[1] == new[1], (old[1], new[1]))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawTextHelpFormatter)
    parser.add_argument("binaries")
    parser.add_argument("--before")
    parser.add_argument("--only", default="")
    parser.add_argument("--rounds", type=int, default=1)
    options = parser.parse_args()
    rounds = options.rounds
    parts = {
        "quiet": quiet, "status": host_status, "unknown": unknown_folder, "cut": link_cut, "slow": slow_mac,
        "supplies": supplies, "deletion": deletion, "opening": opening,
        "kill-1": lambda rig: kills(rig, 0, rounds), "kill-2": lambda rig: kills(rig, 1, rounds),
        "kill-3": lambda rig: kills(rig, 2, rounds)}
    if not options.only:
        return side_by_side([*parts, "off"])
    if options.only == "off":
        flag_off(options.binaries, options.before)
    elif options.only in parts:
        joined(options.binaries, parts[options.only])
    else:
        parser.error(f"--only takes one of {', '.join([*parts, 'off'])}")
    return 1 if failures else 0


def joined(binaries, part):
    rig = Rig(binaries)
    try:
        rig.start_sshd()
        rig.hand_over()
        is_joined = until(rig.is_joined, 60)
        check("three daemons are joined", is_joined)
        if is_joined:
            part(rig)
            if Burst.judged:
                Burst.judge_again()
    finally:
        for machine in rig.machines:
            if machine.process:
                machine.signal(signal.SIGCONT)
        rig.stop()


def side_by_side(names):
    """A part that ends in any other way than by its own verdict counts as failed."""
    started = time.monotonic()
    runs = [
        (name, subprocess.Popen(
            [sys.executable, os.path.abspath(__file__), *sys.argv[1:], "--only", name],
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True))
        for name in names]
    failed = []
    for name, run in runs:
        print(run.communicate()[0], end="", flush=True)
        if run.returncode != 0:
            failed.append(name)
    print(f"\n{time.monotonic() - started:.0f} s, " + (f"failed: {', '.join(failed)}" if failed else "all passed"))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
