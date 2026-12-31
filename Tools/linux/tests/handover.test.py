#!/usr/bin/env python3
"""Hands projects to a host and takes them back, between real graphcoded processes over real ssh.

The Mac's side is graphcoded as the calling user with a support folder of its own. Each host is
an account of its own on the same machine, set up by the real HostSetupScript. Only the agent is
a stand-in. It cannot show a real Mac, one that sleeps, or a reboot.

Needs a disposable Linux machine with sudo, systemd and sshd: it creates accounts. Never run it
on a machine somebody uses.

usage: handover.test.py --artifacts FOLDER [--part K/N] [--only SCENARIO]...
"""

import argparse
import collections
import contextlib
import copy
import datetime
import glob
import json
import os
import re
import resource
import shlex
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import traceback

CAPABILITIES = ["handover.v1", "hosts.v1"]
TO_HOST = [
    "check", "hostFiles", "freeze", "fence", "copy", "compare", "install", "service", "settings",
    "own", "take", "start", "deliver", "finish", "close"]
TO_MAC = [
    "check", "hold", "freeze", "copy", "compare", "install", "own", "take", "start", "deliver",
    "letGo", "finish", "close"]
# The engine waits 30 s before `own`, and 20 s after a call that got no answer.
HANDOVER_LIMIT = 240
# Shortens a real limit of 5 or 15 minutes, for all but `--slow`.
TEST_LIMIT = "GRAPHCODE_TEST_HANDOVER_LIMIT"

AGENT = r"""#!/usr/bin/env python3
import os, re, select, subprocess, sys, tty
if any(a in ("--version", "-v", "-p", "--print", "--help") for a in sys.argv[1:]):
    print("1.0.0 (stand-in)")
    sys.exit(0)
home, session = os.path.expanduser("~"), os.environ.get("ZMX_SESSION", "none")
with open(home + "/launches", "a") as file:
    file.write(f"{session} {os.getpid()}\n")
def presence(word):
    subprocess.run(["zmx", "set", session, "presence=" + word], stdout=subprocess.DEVNULL)
busy = "STAYS-BUSY" in " ".join(sys.argv)
presence("busy" if busy else "idle")
tty.setraw(0)
print("\x1b[?2004hstand-in ready\r")
text = b""
while True:
    if busy and os.path.exists(home + "/rest"):
        busy = False
        presence("idle")
    if not select.select([0], [], [], 0.5)[0]:
        continue
    data = os.read(0, 65536)
    if not data:
        sys.exit(0)
    *lines, text = (text + data).split(b"\r")
    with open(home + "/typed", "ab") as file:
        for line in lines:
            file.write(session.encode() + b"\t" + re.sub(rb"\x1b\[20[01]~", b"", line) + b"\n")
"""


class Failed(Exception):
    pass


def run(*argv, limit=60, **options):
    try:
        done = subprocess.run(
            argv, capture_output=True, text=True, timeout=limit, stdin=options.pop("stdin", subprocess.DEVNULL),
            errors="replace", **options)
    except subprocess.TimeoutExpired:
        done = subprocess.CompletedProcess(argv, 124, "", f"no end within {limit} s")
    done.text = (done.stdout + done.stderr).strip()
    return done


def must(*argv, **options):
    done = run(*argv, **options)
    if done.returncode != 0:
        raise Failed(f"{shlex.join(argv)[:300]}: exit {done.returncode}: {done.text}")
    return done.stdout


def until(condition, limit=60, step=0.25):
    deadline = time.monotonic() + limit
    while time.monotonic() < deadline:
        if found := condition():
            return found
        time.sleep(step)
    return condition()


def around(log, began, ended):
    """The lines of a daemon's log from one call, by its two readings of `time.monotonic`, and what
    it says about typing (`send-typed`, `send-staged`, `send-dropped`) in the minute after it."""
    stamp = lambda at: datetime.datetime.fromtimestamp(  # noqa: E731
        at + time.time() - time.monotonic(), datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")
    first, last, typed = stamp(began - 0.5), stamp(ended + 5), stamp(ended + 60)
    lines = [
        line[:300] for line in log.splitlines()
        if first <= line[:26] <= last or " event=send-" in line and first <= line[:26] <= typed]
    return f"{stamp(began)} to {stamp(ended)}\n    " + "\n    ".join(lines[:200])


def runs(texts):
    """The numbers at the end of these texts, with neighbours as a range."""
    found = []
    for number in (int(text[-4:]) for text in texts):
        if found and number == found[-1][1] + 1:
            found[-1][1] = number
        else:
            found.append([number, number])
    return [f"{a}-{b}" for a, b in found]


# Run as root with a daemon's pid: whom its threads wait for, and who else holds its pipes and
# sockets. Such a holder keeps a call open after its own child has ended.
INSIDE = r"""
import glob, os, platform, subprocess, sys
pid = sys.argv[1]
wait4, waitid = ("260", "95") if platform.machine() == "aarch64" else ("61", "247")
def text(path):
    try:
        with open(path, errors="replace") as file: return file.read()
    except OSError: return ""
def links(p):
    found = {}
    for path in glob.glob(f"/proc/{p}/fd/*"):
        try: found[os.path.basename(path)] = os.readlink(path)
        except OSError: pass
    return found
for path in glob.glob(f"/proc/{pid}/task/*/syscall"):
    call = text(path).split()
    if call and call[0] in (wait4, waitid):
        print(f"thread {path.split('/')[4]} waits for child {int(call[1 if call[0] == wait4 else 2], 16)}")
lines = [l.split() for l in subprocess.run(["ss", "-xanH"], capture_output=True, text=True).stdout.splitlines()]
other_end = {f"socket:[{l[5]}]": f"socket:[{l[7]}]" for l in lines if len(l) >= 8 and l[7] != "0"}
holders = {}
for path in glob.glob("/proc/[0-9]*"):
    p = os.path.basename(path)
    for fd, to in links(p).items():
        if p != pid: holders.setdefault(to, []).append((p, fd))
for fd, to in sorted(links(pid).items(), key=lambda link: int(link[0])):
    if not to.startswith(("pipe:", "socket:")): continue
    for p, theirs in holders.get(other_end.get(to, to), []):
        print(f"fd {fd} {to} is shared with {p} fd {theirs}: {text(f'/proc/{p}/cmdline')[-120:].split(chr(0))}")
"""


class Files:
    """The packaged files as several versions, which only differ in a text."""

    def __init__(self, artifacts, root):
        archives = glob.glob(f"{artifacts}/graphcode-linux-*.tar.gz")
        if len(archives) != 1:
            sys.exit(f"handover: expected one archive in {artifacts}, found {archives}")
        self.root, self.archive = root, archives[0]
        self.name = os.path.basename(self.archive)
        self.inner = self.name[: -len(".tar.gz")]
        self.bin = f"{self.version('1.0.0')}/u/{self.inner}"
        for version in ("1.0.1", "1.0.2"):
            self.version(version)

    def version(self, version):
        at = f"{self.root}/files-{version}"
        if not os.path.exists(at):
            os.makedirs(f"{at}/u")
            must("tar", "-xzf", self.archive, "-C", f"{at}/u")
            with open(f"{at}/u/{self.inner}/COMPATIBILITY.txt", "a") as file:
                file.write(f"test version {version}\n")
            with tarfile.open(f"{at}/{self.name}", "w:gz", compresslevel=1) as archive:
                archive.add(f"{at}/u/{self.inner}", self.inner)
            with open(f"{at}/SHA256SUMS", "w") as file:
                file.write(must("sha256sum", self.name, cwd=at))
        return at


class Window:
    """The app's connection: shows projects, asks for handovers, connects again when it is cut."""

    def __init__(self, path, projects):
        self.path, self.projects = path, projects
        self.told, self.changed = [], threading.Condition()
        self.updates = []
        self.socket, self.ready, self.closed = None, False, False
        threading.Thread(target=self.stay, daemon=True).start()

    def stay(self):
        while not self.closed:
            with contextlib.suppress(OSError, ValueError), socket.socket(socket.AF_UNIX) as client:
                client.connect(self.path)
                self.socket = client
                self.say({"announce": {"capabilities": CAPABILITIES}})
                self.say({"restoreOpenProjects": {}})
                for project in self.projects:
                    self.say({"openProject": {"path": project}})
                reader = client.makefile("rb")
                while size := reader.read(4):
                    event = json.loads(reader.read(struct.unpack(">I", size)[0]))
                    self.hear(event)
            with self.changed:
                self.ready = False
            time.sleep(0.2)

    def say(self, command):
        data = json.dumps(command).encode()
        self.socket.sendall(struct.pack(">I", len(data)) + data)

    def hear(self, event):
        with self.changed:
            if "handover" in event:
                (kind, value), = event["handover"]["_0"].items()
                value = value.get("_0", value)
                if kind == "underWay":
                    self.ready = True
                self.told.append((kind, value))
            elif "hostsChanged" in event:
                self.updates += [host.get("update") for host in event["hostsChanged"]["_0"]]
            elif "errorOccurred" in event:
                self.told.append(("error", event["errorOccurred"]["_0"]))
            self.changed.notify_all()

    def mark(self):
        with self.changed:
            return len(self.told)

    def wait(self, kinds, since, limit):
        """The first event of these kinds after `since`, or None."""
        found = lambda: next((e for e in self.told[since:] if e[0] in kinds), None)  # noqa: E731
        with self.changed:
            self.changed.wait_for(found, limit)
            return found()

    def ask(self, name, limit=60, **values):
        """Asks for a handover's step on a connection that the daemon has answered."""
        with self.changed:
            if not self.changed.wait_for(lambda: self.ready, 60):
                raise Failed("the daemon never said that it can hand a project over")
        since = self.mark()
        self.say({"handover": {"_0": {name: values}}})
        return since


class Host:
    """An account of its own with zsh, an agent and nothing of GraphCode."""

    def __init__(self, rig, user, service):
        self.rig, self.user, self.home, self.service = rig, user, f"/home/{user}", service
        self.project, self.kills = f"{self.home}/proj", []
        must("sudo", "useradd", "-m", "-k", rig.skeleton, "-s", shutil.which("zsh"), user, limit=300)
        self.uid = int(must("id", "-u", user))
        must(
            "sudo", "install", "-D", "-o", user, "-g", user, "-m", "600", f"{rig.root}/key.pub",
            f"{self.home}/.ssh/authorized_keys")
        must("sudo", "chown", f"{user}:{user}", f"{self.home}/.ssh")
        rig.add_ssh_host(user)
        if service == "systemd":
            must("sudo", "loginctl", "enable-linger", user)
        else:
            must("sudo", "systemctl", "mask", "--quiet", f"user@{self.uid}.service")
        self.sudo("mkdir", "-p", f"{self.home}/tools", self.project)
        self.write("tools/claude", AGENT, 0o755)
        # The runner image has a writable completion folder, about which zsh asks a question.
        self.write(".zshenv", "skip_global_compinit=1\n")
        self.write(".zshrc", "export PATH=$HOME/tools:$PATH; echo a talkative startup file\n")

    def sudo(self, *argv, **options):
        return run("sudo", "-n", "-u", self.user, *argv, **options)

    def write(self, name, text, mode=0o644):
        with tempfile.NamedTemporaryFile("w", dir=self.rig.root) as file:
            file.write(text)
            file.flush()
            os.chmod(file.name, 0o644)
            must(
                "sudo", "install", "-o", self.user, "-g", self.user, "-m", oct(mode)[2:],
                file.name, f"{self.home}/{name}")

    def shorten(self, seconds):
        """Before its service exists: how long its daemon waits for the Mac."""
        folder = ".config/systemd/user/graphcoded.service.d"
        self.sudo("mkdir", "-p", f"{self.home}/{folder}")
        self.write(f"{folder}/limit.conf", f"[Service]\nEnvironment={TEST_LIMIT}={seconds}\n")

    def read(self, name):
        done = run("sudo", "cat", f"{self.home}/{name}")
        return done.stdout if done.returncode == 0 else ""

    def files(self, pattern="*"):
        """What GraphCode keeps here, by name."""
        found = run("sudo", "find", f"{self.home}/.graphcode", "-printf", "%P\n").stdout.split("\n")
        return sorted(name for name in found if re.fullmatch(pattern, name))

    def login(self, command):
        shell = f"exec zsh -l -i -c {shlex.quote(command)}"
        return run("ssh", "-o", "BatchMode=yes", f"{self.user}.test", shell).stdout

    def sessions(self):
        """Each session that runs, with its process."""
        found = {}
        for line in self.login("zmx ls | cat").splitlines():
            fields = dict(part.split("=", 1) for part in re.findall(r"\w+=\S*", line))
            if "name" in fields and "pid" in fields and "ended" not in fields:
                found[fields["name"]] = fields["pid"]
        return found

    def graphcode(self, *arguments, session=None):
        """What a loop here runs: whichever `graphcode` is installed at the moment."""
        environment = [f"HOME={self.home}", "PATH=/usr/local/bin:/usr/bin:/bin"]
        if session:
            environment.append(f"ZMX_SESSION={session}")
        return self.sudo(
            "env", "-i", "-C", self.project, *environment,
            f"{self.home}/.graphcode/bin/graphcode", *arguments, limit=90)

    def owner(self):
        """Who the record names, and its number."""
        records = [
            json.loads(self.read(f".graphcode/{name}"))
            for name in self.files(r"ownership/[0-9a-f]+\.json")]
        return next(
            ((r["owner"], r["number"]) for r in records if r["path"] == self.project), None)

    title = "the host's daemon"

    def whole_log(self):
        return "".join(self.read(f".graphcode/graphcoded.log{end}") for end in (".1", ""))

    def daemon(self):
        found = run("sudo", "pgrep", "-u", self.user, "-x", "graphcoded").stdout.split()
        return int(found[0]) if found else None

    def kill(self):
        """Kills the daemon, and keeps what it left on the disk before the service starts another.
        False when none ran. The one that the setup starts for a moment, to try new files, does not
        count: they are refused, rightly, when it dies."""
        serving = self.read(".graphcode/graphcoded.lock").split("\n")[0]
        if not serving or serving not in run("sudo", "pgrep", "-u", self.user, "-x", "graphcoded").stdout.split():
            return False
        kept = f"/tmp/{self.user}-kill-{len(self.kills) + 1}"
        folders = " ".join(f"{self.home}/.graphcode/{name}" for name in ("projects", "ownership", "handover", "relay"))
        done = run(
            "sudo", "sh", "-c", f"mkdir -p {kept}; kill -KILL {serving}; echo $?; date +%s.%N; "
            f"cp -a {folders} {kept}/ 2>/dev/null; chmod -R a+rX {kept}")
        missed, when = done.stdout.split()[:2]
        if missed != "0":
            return False
        self.kills.append((float(when), kept))
        return True

    def cut(self):
        """Breaks every ssh connection to the host. False when there was none."""
        return run("sudo", "pkill", "-KILL", "-u", self.user, "-x", "sshd").returncode == 0

    def launches(self):
        return collections.Counter(line.split()[0] for line in self.read("launches").splitlines())

    def hanging(self):
        """Each process with what it waits for, its signals and its pipes; the daemon by thread."""
        look = r"""
for p in $(pgrep -u "$1"); do
  [ -r /proc/$p/status ] || continue
  echo "== $p of $(awk '/^PPid/{print $2}' /proc/$p/status), $(ps -o etimes= -p $p | tr -d ' ') s: $(tr '\0' ' ' </proc/$p/cmdline | cut -c1-200)"
  awk '/^(State|SigPnd|ShdPnd|SigBlk|SigIgn|SigCgt)/{printf "%s ", $0} END{print ""}' /proc/$p/status
  for t in /proc/$p/task/*; do echo "$(cat $t/comm):$(cat $t/wchan 2>/dev/null)"; done | sort | uniq -c | tr -s ' ' | tr '\n' ';'; echo
  ls -l /proc/$p/fd 2>/dev/null | awk '/pipe:|socket:|pts|ptmx/{printf "%s%s ", $(NF-2), $NF} END{print ""}' | cut -c1-600
done"""
        return run("sudo", "sh", "-c", look, "look", self.user).text[:30000] + "\n" + self.trouble()

    def trouble(self):
        """What its daemon says about typing that was late, went elsewhere or never ended."""
        lines = [
            line for name in (".graphcode/graphcoded.log.1", ".graphcode/graphcoded.log") for line in self.read(name).splitlines()
            if re.search(r"event=(send-(?!typed)|arrival-waits|.*stall|.*deadline)|typed_ms=\d{4,}|handle_ms=\d{4,}|event=startup", line)]
        return "the host's daemon on what was late:\n    " + "\n    ".join(line[:300] for line in lines[-60:])

    def typed(self, session):
        lines = (line.split("\t", 1) for line in self.read("typed").splitlines())
        return [line[1] for line in lines if len(line) == 2 and line[0] == session]

    def version(self):
        return dict(
            line.split("=", 1) for line in self.read(".graphcode/host-setup/state").splitlines()
            if "=" in line).get("healthy", "")


class Mac:
    """graphcoded as the calling user, with a support folder of its own."""

    def __init__(self, rig, name):
        self.rig, self.name = rig, name
        self.root = f"{rig.root}/{name}"
        self.support = f"{self.root}/s"
        self.local = f"{self.root}/local"
        for folder in (self.support, self.local, f"{self.root}/h", f"{self.root}/z"):
            os.makedirs(folder)
        self.flag(True)
        self.version, self.process, self.died = "1.0.0", None, []
        self.limits = {}
        self.lock, self.kills = threading.Lock(), []

    def flag(self, isOn):
        path = f"{self.support}/remote-daemons.on"
        if isOn:
            open(path, "w").close()
        elif os.path.exists(path):
            os.remove(path)

    def keep_hosts_up_to_date(self, is_on):
        with open(f"{self.support}/settings.json", "w") as file:
            json.dump({"keepsLinuxHostsUpToDate": is_on}, file)

    @property
    def environment(self):
        return {
            "HOME": f"{self.root}/h", "PATH": "/usr/local/bin:/usr/bin:/bin", "ZMX_DIR": f"{self.root}/z",
            "GRAPHCODE_SUPPORT_DIR": self.support, "USER": os.environ.get("USER", "runner"),
            "SHELL": shutil.which("zsh"),
            "GRAPHCODE_HOST_FILES": f"{self.version}={self.rig.files.version(self.version)}",
            **self.limits}

    def start(self, waits=True):
        with self.lock:
            with open(f"{self.root}/out", "a") as out:
                self.process = subprocess.Popen(
                    [f"{self.rig.files.bin}/graphcoded"], env=self.environment, cwd=self.root,
                    stdin=subprocess.DEVNULL, stdout=out, stderr=out,
                    preexec_fn=lambda: resource.setrlimit(resource.RLIMIT_CORE, (resource.RLIM_INFINITY,) * 2))
        if waits and not until(self.answers, 30):
            raise Failed(f"the Mac's daemon did not start: {self.log()}")

    def answers(self):
        with contextlib.suppress(OSError), socket.socket(socket.AF_UNIX) as client:
            client.connect(f"{self.support}/graphcoded.sock")
            return True
        return False

    def has_died(self):
        with self.lock:
            self.look_if_died()
        return bool(self.died)

    def look_if_died(self):
        """Says once how a daemon ended that nobody here stopped."""
        code = self.process.poll() if self.process else None
        if code is None or self.process in self.died:
            return
        self.died.append(self.process)
        how = signal.Signals(-code).name if code < 0 else f"exit {code}"
        print(f"--- the Mac's daemon {self.process.pid} of {self.root} ended by itself, {how}, in {self.step()}", flush=True)
        core = f"/tmp/core.{self.process.pid}"
        run("sudo", "chmod", "a+r", core)
        if os.path.exists(core):
            print(run("gdb", "-batch", "-ex", "bt 40", "-ex", "info threads", "-ex", "thread apply all bt 12",
                      f"{self.rig.files.bin}/graphcoded", core).stdout[:16000], flush=True)
        print(self.log(8), flush=True)

    def stop(self, number=signal.SIGTERM):
        with self.lock:
            self.look_if_died()
            if self.process:
                if number == signal.SIGKILL:
                    self.kills.append(time.monotonic())
                    self.killed_at = time.time()
                self.process.send_signal(number)
                try:
                    self.process.wait(20)
                except subprocess.TimeoutExpired:
                    self.process.kill()
                    self.process.wait()
                self.process = None
                if number == signal.SIGKILL:
                    self.keep_files()

    def keep_files(self):
        """What a killed daemon left on the disk, before the next one goes on with it."""
        kept, step, now = f"{self.root}/kills/{len(self.kills)}", self.step(), self.killed_at
        os.makedirs(kept)
        for name in ("projects", "handover", "relay"):
            with contextlib.suppress(OSError, shutil.Error):
                shutil.copytree(f"{self.support}/{name}", f"{kept}/{name}")
        with open(f"{kept}.txt", "w") as file:
            file.write(f"killed in {step}\n")
            for folder, _, names in os.walk(kept):
                for name in names:
                    path = f"{folder}/{name}"
                    file.write(f"{os.path.relpath(path, kept)}, written {(now - os.stat(path).st_mtime) * 1000:.0f} ms before\n")
            recent = [line for line in self.log(400).splitlines() if re.search(r"mailroomPost|persist|save|startup", line)]
            file.write("\n".join(recent[-25:]) + "\n")

    def at_kill(self, number):
        with contextlib.suppress(OSError), open(f"{self.root}/kills/{number}.txt") as file:
            return file.read()
        return "nothing was kept"

    def graphcode(self, *arguments):
        return run(
            f"{self.rig.files.bin}/graphcode", *arguments, env=self.environment, cwd=self.root,
            limit=90)

    def record(self):
        """The handover's own record, or None. The file is replaced whole each time."""
        for path in glob.glob(f"{self.support}/handover/*.json"):
            with contextlib.suppress(OSError, ValueError), open(path) as file:
                return json.load(file)
        return None

    @staticmethod
    def step_of(record):
        undo = record.get("undo")
        return f"undo:{undo['step']}" if undo else record["step"]

    def step(self):
        record = self.record()
        return self.step_of(record) if record else None

    def place(self):
        """The step, and whether its request to the host may be out: that is a place of its own."""
        record = self.record()
        if not record:
            return None
        asked = (record["step"] == "fence" and record.get("fence")) or (
            record["step"] == "own" and record.get("own"))
        return self.step_of(record) + (" asked" if asked and not record.get("undo") else "")

    def delegated(self):
        try:
            with open(f"{self.support}/remote-delegated.json") as file:
                return json.load(file)
        except OSError:
            return {"projects": []}

    title = "the Mac's daemon"

    def whole_log(self):
        text = ""
        for path in (f"{self.support}/graphcoded.log.1", f"{self.support}/graphcoded.log"):
            with contextlib.suppress(OSError), open(path, errors="replace") as file:
                text += file.read()
        return text

    def log(self, most=60):
        text = ""
        for path in (f"{self.root}/out", f"{self.support}/graphcoded.log"):
            with contextlib.suppress(OSError), open(path, errors="replace") as file:
                text += "".join(file.readlines()[-most:])
        return text


class Rig:
    def __init__(self, artifacts, real_limits):
        self.real_limits = real_limits
        self.root = tempfile.mkdtemp(prefix="gch", dir="/tmp")
        os.chmod(self.root, 0o711)
        self.files = Files(artifacts, self.root)
        self.lock = threading.Lock()
        must("ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", f"{self.root}/key")
        must("sudo", "install", "-m", "755", f"{self.files.bin}/zmx", "/usr/local/bin/zmx")
        # The runner image gives every account the runner's own directories.
        must("sudo", "sed", "-i", "/^XDG_/d", "/etc/environment")
        with open(f"{self.root}/sshd.conf", "w") as file:
            file.write("MaxStartups 500\n")
        must(
            "sudo", "install", "-m", "644", f"{self.root}/sshd.conf",
            "/etc/ssh/sshd_config.d/00-handover.conf")
        must("sudo", "systemctl", "restart", "ssh")
        if not shutil.which("gdb"):
            run("sudo", "apt-get", "update", "-q", limit=180)
            must("sudo", "apt-get", "install", "-y", "-q", "gdb", limit=180)
        # The runner image's /etc/skel holds whole toolchains, which take most of a minute to copy.
        self.skeleton = f"{self.root}/skeleton"
        os.makedirs(self.skeleton)
        must("sudo", "sysctl", "-q", "-w", "kernel.core_pattern=/tmp/core.%p")

    def add_ssh_host(self, user):
        folder = os.path.expanduser("~/.ssh")
        with self.lock:
            os.makedirs(folder, 0o700, exist_ok=True)
            descriptor = os.open(f"{folder}/config", os.O_CREAT | os.O_WRONLY | os.O_APPEND, 0o600)
            with os.fdopen(descriptor, "a") as file:
                file.write(
                    f"Host {user}.test {user}-b.test\n  HostName 127.0.0.1\n  User {user}\n"
                    f"  IdentityFile {self.root}/key\n  IdentitiesOnly yes\n"
                    "  StrictHostKeyChecking no\n"
                    f"  UserKnownHostsFile {self.root}/known-{user}\n  LogLevel ERROR\n")


def is_unfinished(path):
    """Foundation and `DurableFile` write beside the file and rename, so such a file was not in use."""
    name = os.path.basename(path)
    return name.startswith(".dat.nosync") or name.endswith(".partial")


def fate(text, kept):
    """Where `text` was in the files of killed daemons, given as (which kill, folder)."""
    whole, begun = [], []
    for kill, folder in kept:
        for path in run("grep", "-ralF", "-e", text, folder).stdout.splitlines():
            (begun if is_unfinished(path) else whole).append(f"{os.path.relpath(path, folder)} at {kill}")
    if whole:
        return f"it was saved and lost later: in {', '.join(whole)}"
    if begun:
        return f"it was answered before it was saved: only in the unfinished {', '.join(begun)}"
    return f"it is in no file of the {len(kept)} kills"


# The daemon has the message, but its disk took longer than the sender waits. Only the end of that
# daemon may lose it.
NOT_SAVED_YET = "but not saved to disk"


class Sender:
    """Sends numbered messages one after another until it is stopped.

    One that is reported as sent must arrive exactly once and in order, and so must one that was
    not saved yet, while the daemons of that moment live. Any other that is reported as failed may
    arrive once or not at all.
    """

    # A room keeps 200 notices, and two senders share one: it still has the first at the end.
    MOST = 90

    def __init__(self, world, title, send, arrived, pause=1.2):
        self.world, self.title, self.send, self.arrived = world, title, send, arrived
        self.pause, self.sent, self.failed, self.steps = pause, [], {}, collections.Counter()
        self.first, self.calls, self.unsaved = {}, [], {}
        self.held_come_late = False
        self.ends = threading.Event()
        self.thread = threading.Thread(target=self.go, daemon=True)
        self.thread.start()

    def go(self):
        number = 0
        while number < self.MOST and not self.ends.wait(self.pause if number < 60 else 6):
            number += 1
            text = f"{self.title} {number:04}"
            step = self.world.mac.step()
            daemons = self.world.daemons()
            began = time.monotonic()
            done = self.send(text)
            self.calls.append((text, began, time.monotonic(), done.returncode, step, done.text[:80]))
            if done.returncode == 0:
                self.sent.append(text)
                self.steps[step] += 1
                self.first.setdefault(step, text[-4:])
            else:
                self.failed[text] = f"in {step}, exit {done.returncode}: {done.text[-200:]}"
                # Another daemon by now means that the one that answered may have ended.
                if NOT_SAVED_YET in done.text and daemons["Mac"] and daemons == self.world.daemons():
                    self.unsaved[text] = daemons

    def stop(self):
        self.ends.set()
        self.thread.join(120)

    def got(self):
        pattern = re.compile(re.escape(self.title) + r" \d{4}")
        return [text for line in self.arrived() for text in pattern.findall(line)]

    def beside(self, text):
        """What arrived right after the message before `text`, as it came."""
        lines, before = self.arrived(), f"{self.title} {int(text[-4:]) - 1:04}"
        place = next((n for n, line in enumerate(lines) if before in line), 0)
        return "\n        ".join(repr(line[-300:]) for line in lines[place:place + 6])

    def held_by_mac(self):
        """The ones in the Mac's own file of what it holds for the project."""
        found = ""
        for path in glob.glob(f"{self.world.mac.support}/handover/held/outbox-*.log"):
            with contextlib.suppress(OSError), open(path, errors="replace") as file:
                found += file.read()
        return [text for text in self.sent if text in found]

    @staticmethod
    def is_two_ways(got):
        """Whether the early ones are in order and the late ones too, and only the two are mixed."""
        return any(
            [t for t in got if t <= last] + [t for t in got if t > last] == sorted(got)
            for last in got)

    def evidence(self, got):
        """The posts that came before an earlier one, with when each was sent and answered."""
        place = {text: index for index, text in enumerate(got)}
        late = {t for t in got if any(place[u] < place[t] and u > t for u in got)}
        early = {t for t in got if any(place[u] > place[t] and u < t for u in got)}
        lines = [f"arrived as {runs(got)}"]
        for text, began, ended, code, step, words in self.calls:
            if text in late | early:
                lines.append(
                    f"{text[-4:]} sent at {began - self.world.started:.2f}, returned at "
                    f"{ended - self.world.started:.2f} with {code} in {step}, place {place[text]}: {words}")
        return "\n      ".join(lines[:60])

    def owed(self):
        """What has to arrive."""
        now = self.world.daemons() if self.unsaved else {}
        kept = [
            text for text, then in self.unsaved.items()
            if all(pid is None or now[side] == pid for side, pid in then.items())]
        return sorted(self.sent + kept)

    def judge(self):
        owed = self.owed()
        until(lambda: set(owed) <= set(self.got()), 90, 1)
        got = self.got()
        lost = [t for t in owed if t not in got]
        faults = {
            "lost": runs(lost),
            "twice": runs(t for t, n in collections.Counter(got).items() if n > 1),
            "out of order": [] if got == sorted(got) else self.evidence(got)}
        faults = {name: found for name, found in faults.items() if found}
        order = "in order"
        if self.held_come_late and "out of order" in faults and self.is_two_ways(got):
            del faults["out of order"]
            order = "in order, the ones that the Mac took away with it after the others"
        self.world.expect(
            f"{self.title}: {len(self.sent)} reported sent, {len(self.failed)} reported failed, "
            f"{len(got)} arrived, once and {order}",
            self.sent and not faults, f"{faults}\nfailed: {self.failed}\nin: {dict(self.steps)}, first in each: {self.first}")
        for text, began, ended, _, step, words in self.calls:
            if text in lost:
                for number, kill in enumerate(self.world.mac.kills, 1):
                    # The client may return long after the daemon that answered it was killed.
                    if kill < began:
                        continue
                    self.world.say(
                        f"     {self.world.name}: kill {number} came {(kill - began) * 1000:.0f} ms after {text} was sent, "
                        f"its sender returned after {(ended - began) * 1000:.0f} ms")
                    print(f"    the Mac at that kill: {self.world.mac.at_kill(number)}", flush=True)
                    if kill >= ended:
                        break
                self.world.say(f"     {self.world.name}: {text}: {fate(text, self.world.kept())}")
                self.world.say(f"     {self.world.name}: {text} is gone, its sender was told in {step}: {words}\n        {self.beside(text)}")
                print(self.world.on_disk(text), flush=True)
                for side in (self.world.mac, self.world.host):
                    print(f"--- {self.world.name}: {side.title} around that call, {around(side.whole_log(), began, ended)}", flush=True)
                self.world.missing.append((self, text))
        for text, reason in self.failed.items():
            self.world.say(f"     {self.world.name}: {text} was refused {reason}")


class World:
    """One Mac, one host and one project. Scenarios share nothing, so they run side by side."""

    def __init__(self, rig, name, service="systemd"):
        self.rig, self.name, self.failures, self.lines = rig, name, 0, []
        self.started = time.monotonic()
        self.host = Host(rig, f"gh{name}", service)
        self.mac = Mac(rig, name)
        self.path = f"ssh://{self.host.user}.test{self.host.project}"
        self.window, self.confirmed = None, []
        self.moving, self.hits = None, collections.Counter()
        self.stuck, self.shown, self.missing = (None, 0), set(), []
        # Set where a scenario itself makes the host or the link stand still.
        self.slow, self.may_hang, self.longest_freeze = False, False, 0

    def say(self, text):
        line = f"handover: {text}"
        self.lines.append(line)
        print(f"{line}  [{self.name}, {time.monotonic() - self.started:.0f} s]", flush=True)

    def expect(self, name, condition, detail=""):
        if condition:
            self.say(f"ok   {self.name}: {name}")
        else:
            self.failures += 1
            self.say(f"FAIL {self.name}: {name}")
            print("    " + str(detail)[:4000].replace("\n", "\n    "), flush=True)
        return condition

    def same(self, name, found, wanted):
        return self.expect(name, found == wanted, f"wanted: {wanted}\ngot:    {found}")

    # What a person does first

    def weigh(self, when):
        """Threads and open descriptors of both daemons. More at each look means that some are never closed."""
        found = [
            f"{side} {w[0]} threads {w[1]} descriptors {w[2]} MB" if w else f"{side} no daemon"
            for side, w in self.weights().items()]
        self.say(f"     {self.name}: weight {when}: {', '.join(found)}")

    def weights(self):
        """By side: threads, descriptors and the memory in use in MB, or None without a daemon."""
        def of(pid):
            count = [len(run("sudo", "ls", f"/proc/{pid}/{kind}").stdout.split()) for kind in ("task", "fd")]
            memory = re.search(r"VmRSS:\s+(\d+)", run("sudo", "cat", f"/proc/{pid}/status").stdout)
            return (*count, int(memory[1]) // 1024) if memory else None

        return {side: pid and of(pid) for side, pid in self.daemons().items()}

    def daemons(self):
        """By side: the process id, or None without a daemon."""
        return {"Mac": self.mac.process and self.mac.process.pid, "host": self.host.daemon()}

    def make_project(self):
        """Two loops with sessions, one busy and one in a composite, started by the Mac."""
        self.mac.start()
        self.window = Window(f"{self.mac.support}/graphcoded.sock", [self.mac.local, self.path])
        if not until(lambda: self.mac.graphcode("status", self.path).returncode == 0, 60):
            raise Failed(f"the project did not open: {self.mac.graphcode('status', self.path).text}")
        self.busy = self.create("--title", "Busy", "--type", "goal", "--goal", "STAYS-BUSY")
        composite = self.create("--title", "Group", "--type", "composite")
        self.inner = self.create(
            "--into", composite, "--title", "Inner", "--type", "goal", "--goal", "waits for mail")
        pilot = self.mac.graphcode("node", "pilot", self.path, composite)
        self.loops = [f"graphcode-{self.busy}", f"graphcode-{self.inner}"]
        if not until(lambda: set(self.loops) <= set(self.host.launches()), 45, 1):
            raise Failed(
                f"the loops did not start: {self.host.launches()} {self.host.sessions()}\n"
                f"pilot: {pilot.text}\n{self.mac.graphcode('status', self.path).text}")
        self.made = self.nodes()
        self.before = self.host.sessions()
        self.same("both loops run on the host, started by the Mac", set(self.before), set(self.loops))
        self.weigh("at the start")

    def create(self, *options):
        known = self.nodes()
        done = self.mac.graphcode("node", "create", self.path, *options, "--backend", "claudeCode")
        made = until(lambda: self.nodes() - known, 20)
        if done.returncode != 0 or not made:
            raise Failed(f"node create {options}: exit {done.returncode}: {done.text}")
        return made.pop()

    def graph(self, side=None):
        """The project's saved graph, on the Mac unless `side` is the host."""
        if side is self.host:
            texts = [
                self.host.read(f".graphcode/{name}")
                for name in self.host.files(r"projects/[^/]+\.json")]
        else:
            texts = []
            for path in glob.glob(f"{self.mac.support}/projects/*.json"):
                with contextlib.suppress(OSError), open(path) as file:
                    texts.append(file.read())
        wanted = self.host.project if side is self.host else self.path
        for text in texts:
            with contextlib.suppress(ValueError, TypeError, KeyError):
                graph = json.loads(text)
                if graph["project"]["path"] == wanted:
                    return graph
        return {"nodes": []}

    def nodes(self, side=None):
        found = set()

        def look(graph):
            for node in graph.get("nodes", []):
                found.add(node["id"])
                look(node.get("subGraph") or {})

        look(self.graph(side))
        return found

    # Messages

    def room(self, machine, project):
        listed = machine.graphcode("mail", "list", project, "--json")
        with contextlib.suppress(ValueError):
            found = json.loads(listed.stdout)
            return [post["body"] for post in found.get("posts", [])]
        return []

    def kept(self):
        return [(f"kill {n} of the Mac", f"{self.mac.root}/kills/{n}") for n in range(1, len(self.mac.kills) + 1)] + [
            (f"kill {n} of the host", folder) for n, (_, folder) in enumerate(self.host.kills, 1)]

    def send_all_ways(self, title, ways=4):
        """The first `ways` of: Mac to project, loop to its project, loop to the Mac, Mac to a loop."""
        mac, host, busy = self.mac, self.host, self.loops[0]
        project = lambda: self.room(mac, self.path)  # noqa: E731
        senders = [
            lambda: Sender(
                self, f"{title}, Mac to project",
                lambda text: mac.graphcode("mail", "post", self.path, text), project),
            lambda: Sender(
                self, f"{title}, loop to its project",
                lambda text: host.graphcode("mail", "post", self.path, text, session=busy), project),
            lambda: Sender(
                self, f"{title}, loop to a project of the Mac",
                lambda text: host.graphcode("mail", "post", mac.local, text, session=busy),
                lambda: self.room(mac, mac.local)),
            lambda: Sender(
                self, f"{title}, Mac to a loop",
                lambda text: mac.graphcode("node", "send", self.path, self.busy, text),
                lambda: host.typed(self.loops[0]), 2),
        ]
        return [start() for start in senders[:ways]]

    def reaches(self, node, session, text):
        sent = self.mac.graphcode("node", "send", self.path, node, text)
        typed = lambda: [t for t in self.host.typed(session) if text in t]  # noqa: E731
        until(typed, 60, 1)
        time.sleep(3)
        self.same(f"{text} is typed once", (sent.returncode, len(typed())), (0, 1))

    def send_between_loops(self, title):
        return Sender(
            self, f"{title}, loop to another loop",
            lambda text: self.host.graphcode(
                "node", "send", self.path, self.busy, text, session=self.loops[1]),
            lambda: self.host.typed(self.loops[0]))

    # Handing over

    def preview(self):
        since = self.window.ask("preview", projectPath=self.path)
        kind, offer = self.window.wait(("offer", "refused"), since, 130) or ("nothing", {})
        self.expect("the preview has no obstacle", kind == "offer" and not offer.get("obstacle"), (kind, offer))
        self.same("and names no other project", offer.get("otherProjects"), [])
        starts = not any("reboot" in text for text in offer.get("warnings", []))
        self.same("and says whether it starts after a reboot", starts, self.host.service == "systemd")

    def begin(self, name):
        """Asks for it and returns once it is written down."""
        self.moving = name
        values = {"confirmedProjects": self.confirmed} if name == "handOver" else {}
        since = self.window.ask(name, projectPath=self.path, **values)
        until(lambda: self.mac.record() or self.window.wait(("refused",), since, 0), 130, 0.005)
        if refused := self.window.wait(("refused", "error"), since, 0):
            raise Failed(f"{name} was refused: {refused}")
        return since

    def hit(self, kind, place):
        """Counts for the table at the end of the job: `kind` really met this step."""
        if place:
            self.hits[self.moving, place.split()[0], kind] += 1

    def finish(self, since, limit=HANDOVER_LIMIT):
        """How it ended: `finished`, `undone`, or what it hangs on."""
        def outcome():
            for kind, value in self.window.told[since:]:
                if kind == "changed" and value.get("outcome"):
                    return next(iter(value["outcome"]))
            return None

        until(lambda: self.mac.record() is None and self.mac.answers() or self.mac.has_died() or self.look_if_stuck(), limit)
        if self.mac.has_died():
            raise Failed("the Mac's daemon ended by itself")
        if record := self.mac.record():
            return f"still in {self.mac.step()}: {record.get('trouble')}"
        # A daemon that dies between its last step and the event tells nobody.
        return until(outcome, 5) or "over"

    def unsent(self):
        """By outbox on the host: how many messages it has saved, and which nobody has settled."""
        found = {}
        for name in self.host.files(r"relay/outbox-.*"):
            lines = self.host.read(f".graphcode/{name}").splitlines()
            settled = {i for line in lines if '"settled"' in line for i in re.findall(r"[0-9A-F-]{36}", line)}
            saved = [line for line in lines if '"saved"' in line]
            left = [line for line in saved if not settled & set(re.findall(r"[0-9A-F-]{36}", line))]
            texts = [m[0] for line in left if (m := re.search(r"[a-zA-Z, ]+ \d{4}", line))]
            found[name[:20]] = (f"{len(saved)} saved, {len(left)} not settled", runs(texts))
        return found

    def waiting(self, title):
        """The messages with this title that the host has saved and nobody has settled."""
        found = []
        for name in self.host.files(r"relay/outbox-.*"):
            lines = self.host.read(f".graphcode/{name}").splitlines()
            settled = {i for line in lines if '"settled"' in line for i in re.findall(r"[0-9A-F-]{36}", line)}
            for line in lines:
                text = re.search(re.escape(title) + r" \d{4}", line)
                if text and '"saved"' in line and not settled & set(re.findall(r"[0-9A-F-]{36}", line)):
                    found.append(text[0])
        return found

    def on_disk(self, text):
        """Every line on either side that has the message or its id."""
        folders = (self.mac.root, f"/home/{self.host.user}")
        look = lambda what: run("sudo", "grep", "-raFn", "-e", what, *folders).stdout.splitlines()  # noqa: E731
        lines = look(text)
        ids = {i for line in lines if "/outbox-" in line or "/held/" in line for i in re.findall(r"[0-9A-F]{8}(?:-[0-9A-F]{4}){3}-[0-9A-F]{12}", line)}
        ids -= {self.busy, *(session.removeprefix("graphcode-") for session in self.loops)}
        for found in sorted(ids)[:6]:
            lines += [f"by id {found}:", *look(found)[:20]]
        print(f"--- {self.name}: {self.host.trouble()}", flush=True)
        return f"--- {self.name}: {text!r} on both disks\n    " + "\n    ".join(line[:700] for line in lines[:80])

    def look_if_stuck(self):
        """Shows both sides once for each step that takes over a minute. False, so it can be waited in."""
        place, now = self.mac.place(), time.monotonic()
        record = self.mac.record() or {}
        trouble = record.get("trouble")
        if trouble and (place, trouble) not in self.shown:
            self.shown.add((place, trouble))
            self.say(f"     {self.name}: waits in {place}: {trouble}")
        if place == self.stuck[0] == "freeze" and record.get("direction") == "toHost":
            self.longest_freeze = max(self.longest_freeze, now - self.stuck[1])
        if place != self.stuck[0]:
            self.stuck = (place, now)
        elif place == "freeze" and now - self.stuck[1] > 8 and "a long freeze" not in self.shown:
            self.shown.add("a long freeze")
            print(f"--- {self.name}, {now - self.stuck[1]:.0f} s in freeze\n{self.host.hanging()}", flush=True)
            # On the way to the host the Mac waits here for typing over ssh, which load makes slow.
            # After a call that got no answer the engine rests for 20 s.
            self.slow = self.slow or record.get("direction") == "toMac" and not trouble
        elif place and now - self.stuck[1] > 60 and place not in self.shown:
            self.shown.add(place)
            user, daemon = self.host.user, str(getattr(self.mac.process, "pid", 0))
            looks = {
                "the record": lambda: json.dumps(self.mac.record()),
                "sockets on the host": lambda: run(
                    "sudo", "sh", "-c", f"ss -xlp | grep /home/{user}/; ls -la /home/{user}/.graphcode; "
                    f"cat /home/{user}/.graphcode/hub.owner /home/{user}/.graphcode/hub-names.json").text,
                "setup on the host": lambda: self.host.read(".graphcode/host-setup/state")
                + self.host.read(".graphcode/host-setup/start.log")[-1500:],
                "processes on the host": lambda: run("ps", "-u", user, "-o", "pid,ppid,etime,args", "-ww").text,
                "connections of the Mac": lambda: run(
                    "sh", "-c", f"ps -axww -o pid,ppid,etime,command | grep '{user}[.-]' | grep -v 'grep\\|ps -ax'; "
                    f"ss -xlp | grep {self.mac.support}").text,
                # Not by user name: an ended child nobody has heard has lost its arguments.
                "children of the Mac's daemon": lambda: run(
                    "ps", "--ppid", daemon, "-o", "pid,stat,etime,args", "-ww").text,
                "what the Mac's daemon waits for": lambda: run("sudo", "python3", "-c", INSIDE, daemon).text,
                "threads of the Mac's daemon": lambda: run(
                    "sudo", "gdb", "-p", daemon, "-batch", "-ex", "thread apply all bt 12", limit=120).stdout,
                "the Mac's folder": lambda: run(
                    "find", self.mac.support, "-maxdepth", "3", "-not", "-path", "*/memory/*", "-printf", "%P %s\n").text,
                "the host's log": lambda: "\n".join(
                    line for line in self.host.read(".graphcode/graphcoded.log").splitlines()
                    if not re.search(r"kind=|connect conn", line))[-3000:],
                "the Mac's log": lambda: "\n".join(
                    line for line in self.mac.log(4000).splitlines()
                    if not re.search(r"kind=|connect conn|persist", line))[-3000:]}
            texts = [
                f"--- {self.name}, over a minute in {place}: {name}\n{look()[:20000 if 'threads' in name else 6000]}"
                for name, look in looks.items()]
            print("\n".join(texts), flush=True)
        return False

    def move(self, name):
        began = time.monotonic()
        outcome = self.finish(self.begin(name))
        if outcome != "finished":
            raise Failed(f"{name} ends as {outcome}: {self.window.told[-1:]}")
        self.say(f"ok   {self.name}: {name} finishes")
        self.say(f"     {self.name}: {name} took {time.monotonic() - began:.0f} s")

    # What must hold after every run

    def check(self, owner, title):
        """Exactly one side may act, nothing was lost and nothing is left over."""
        self.weigh(title)
        # Without a record the project is the Mac's.
        self.same(f"{title}: the record names the {owner}", (self.host.owner() or ("mac",))[0], owner)
        listed = self.path in [p["macName"] for p in self.mac.delegated()["projects"]]
        self.same(f"{title}: the Mac's list says so too", listed, owner == "host")
        self.same(f"{title}: both loops keep their process ids", self.host.sessions(), self.before)
        self.same(
            f"{title}: each loop was launched once", dict(self.host.launches()),
            {loop: 1 for loop in self.loops})
        self.same(
            f"{title}: the owner has every loop",
            self.nodes(self.host if owner == "host" else None) & self.made, self.made)
        self.leftovers(title)

    def traces(self):
        """What a call of a handover could change: the Mac's step, the owner, marks and freezes."""
        names = self.host.files(r"handover/.*")
        return self.mac.place(), self.host.owner(), {
            name: self.host.read(f".graphcode/{name}") for name in names if name.endswith((".mark", ".freeze"))
        }, names

    def leftovers(self, title):
        self.same(f"{title}: no handover is under way", self.mac.record(), None)
        here = [
            os.path.relpath(p, self.mac.support)
            for p in glob.glob(f"{self.mac.support}/handover/**", recursive=True)]
        there = self.host.files(r"handover/.*")
        left = [n for n in here + there if re.search(r"/staged|\.freeze$", n)]
        self.same(f"{title}: no copy and no freeze is left", left, [])
        marks = [n for n in there if n.endswith(".mark")]
        still = [n for n in marks if not json.loads(self.host.read(f".graphcode/{n}"))["isClosed"]]
        self.same(f"{title}: every mark on the host is closed", still, [])

    def update(self, version):
        """By hand. The one by itself could come first."""
        self.mac.keep_hosts_up_to_date(False)
        self.mac.stop()
        self.mac.version = version
        self.mac.start()
        until(lambda: not self.window.ready, 5)
        since = self.window.ask("updateHost", projectPath=self.path)
        kind, answer = self.window.wait(("hostUpdate", "refused"), since, 300) or ("nothing", {})
        self.expect(
            f"the host is updated to {version}", kind == "hostUpdate" and not answer.get("refusal"),
            (kind, answer))
        self.expect("and runs it", self.host.version().startswith(f"{version}-"), self.host.version())
        self.same("the update keeps both loops' process ids", self.host.sessions(), self.before)

    def remove(self):
        since = self.window.ask("removeFromHost", projectPath=self.path)
        kind, answer = self.window.wait(("removal", "refused"), since, 370) or ("nothing", {})
        self.expect(
            "GraphCode is removed from the host", kind == "removal" and not answer.get("refusal"),
            (kind, answer))
        self.same("no daemon runs there", self.host.daemon(), None)
        ours = r"(host-setup|versions|current|host-daemon\.on|remote-daemons\.on)(/.*)?"
        self.same("nothing of its setup is left", self.host.files(ours), [])
        unit = run("sudo", "ls", f"{self.host.home}/.config/systemd/user/graphcoded.service")
        self.expect("and no service", unit.returncode != 0, unit.text)
        self.same("both loops still run", self.host.sessions(), self.before)
        self.say(f"     {self.name}: the host still has {self.host.files(r'[^/]+(/[^/]+)?')}")

    def close(self):
        self.weigh("at the end")
        logs = [self.host.read(f".graphcode/graphcoded.log{end}") for end in (".1", "")] + [self.mac.log(20000)]
        gave_up = [line[:240] for log in logs for line in log.splitlines() if re.search(r"reason=deadline|presence-stall|drain-stall|event=arrival-waits", line)]
        if self.may_hang:
            self.say(f"     {self.name}: {len(gave_up)} times a daemon gave up waiting, in a scenario that makes things stand still")
        else:
            self.same("no daemon gave up waiting for a session or an older message", gave_up, [])
            self.expect("no freeze on the host took over 8 s, unless its call was cut", not self.slow)
        for sender, text in self.missing:
            came = "came after all, late" if text in sender.got() else "never came"
            self.say(f"     {self.name}: {text} {came}")
        if self.window:
            self.window.closed = True
        self.mac.stop()
        self.expect("the Mac's daemon never ended by itself", not self.mac.died)
        if self.failures:
            print(f"--- {self.name}: the Mac's daemon\n{self.mac.log()}", flush=True)
            print(f"--- {self.name}: what the app was told", flush=True)
            for event in self.window.told[-40:] if self.window else []:
                print(f"    {json.dumps(event)[:400]}", flush=True)
            names = "graphcoded.log host-setup/state host-setup/start.log"
            for name in names.split():
                tail = "\n".join(self.host.read(f".graphcode/{name}").splitlines()[-60:])
                print(f"--- {self.name}: {name} on the host\n{tail}", flush=True)
            print(f"--- {self.name}: the project\n{json.dumps(self.graph())}", flush=True)
            print(f"--- {self.name}: processes on the host", flush=True)
            print(run("ps", "-u", self.host.user, "-o", "pid,ppid,etime,args", "-ww").stdout[:6000])
            for session in list(self.host.sessions())[:3]:
                shown = self.host.login(f"zmx history {session} | tail -c 2500")
                print(f"--- {self.name}: {session}\n{shown}", flush=True)


def made_on_host(world):
    """A loop that the host's own daemon starts is like one that the Mac started there."""
    world.make_project()
    host = world.host
    masks = lambda: {  # noqa: E731
        pid: run("sudo", "grep", "SigBlk", f"/proc/{pid}/status").stdout.split()[-1:]
        for pid in run("sudo", "pgrep", "-u", host.user, "-f", "tools/claude").stdout.split()}
    from_mac = masks()
    world.move("handOver")
    known = world.nodes(host)
    done = host.graphcode(
        "node", "create", world.path, "--title", "Here", "--type", "goal", "--goal", "x",
        "--backend", "claudeCode", session=world.loops[0])
    made = until(lambda: world.nodes(host) - known, 30, 1) or set()
    world.expect("a loop of the host can make another", done.returncode == 0 and len(made) == 1, done.text)
    session = f"graphcode-{next(iter(made))}"
    world.same("which starts", bool(until(lambda: host.launches()[session], 45, 1)), True)
    new = {pid: mask for pid, mask in until(lambda: len(masks()) > len(from_mac) and masks(), 20, 1).items() if pid not in from_mac}
    world.same("no signal is blocked in it", list(new.values()), list(from_mac.values())[:1])
    world.loops.append(session)
    world.made |= made
    world.before = host.sessions()
    world.reaches(next(iter(made)), session, "to the loop made here")
    world.move("takeBack")
    world.check("mac", "with a loop made on the host")
    world.reaches(next(iter(made)), session, "to it from the Mac")


def there_and_back(world):
    """Nothing fails: over, work on the host, an update, back, and off the host again."""
    world.make_project()
    letter = "a letter that waits for the busy loop"
    sent = world.mac.graphcode("node", "send", world.path, world.busy, "--follow-up", letter)
    is_late = NOT_SAVED_YET in sent.text
    world.expect("a message waits on the Mac for the busy loop", sent.returncode == 0 or is_late, sent.text)
    if is_late:
        world.say(f"     {world.name}: its save took too long for the sender, so it is only looked for later")

    world.preview()
    senders = world.send_all_ways("over")
    between = world.send_between_loops("over")
    time.sleep(3)
    world.move("handOver")
    time.sleep(10)
    for sender in [*senders, between]:
        sender.stop()
    for sender in senders:
        sender.judge()
    between.judge()
    held = sum(n for step, n in senders[0].steps.items() if step in TO_HOST[2:13])
    world.expect("messages were sent during the freeze", held > 0, senders[0].steps)
    world.check("host", "after the handover")

    # Only here: while the Mac owns a remote project, a message into a composite is not typed.
    # The composite's own graph has no ssh path. That is so without handovers too.
    world.reaches(world.inner, world.loops[1], "a word into the composite")

    world.host.write("rest", "")
    until(lambda: any(letter in t for t in world.host.typed(world.loops[0])), 90, 1)
    time.sleep(5)
    typed = [t for t in world.host.typed(world.loops[0]) if letter in t]
    world.same("the letter from before the handover is typed once", len(typed), 1)
    world.update("1.0.1")

    senders = world.send_all_ways("back")
    between = world.send_between_loops("back")
    time.sleep(3)
    world.move("takeBack")
    time.sleep(10)
    for sender in [*senders, between]:
        sender.stop()
    for sender in senders:
        sender.judge()
    between.judge()
    world.check("mac", "after the return")

    world.update("1.0.2")
    world.remove()
    world.reaches(world.busy, world.loops[0], "a last word")


def updated_by_itself(world):
    """A newer Mac updates the host without a request, also when it dies in the middle, and not
    while the setting is off."""
    world.make_project()
    world.move("handOver")
    host, mac = world.host, world.mac
    runs_it = lambda version: host.version().startswith(f"{version}-")  # noqa: E731

    def restart(version, number=signal.SIGTERM):
        mac.stop(number)
        mac.version = version
        mac.start()

    restart("1.0.1")
    world.same("the host gets the Mac's version", bool(until(lambda: runs_it("1.0.1"), 300, 1)), True)
    shown = until(lambda: world.window.updates[-1:] == [None] and [u for u in world.window.updates if u], 60, 1) or []
    world.same("the app was told that it is under way, and that it is over", shown[:1], [{"version": "1.0.1"}])
    world.same("nobody had asked", [e for e in world.window.told if e[0] == "hostUpdate"], [])
    world.same("it keeps both loops' process ids", host.sessions(), world.before)

    mac.keep_hosts_up_to_date(False)
    restart("1.0.2")
    time.sleep(75)
    world.same("nothing happens with the setting off", runs_it("1.0.1"), True)
    mac.keep_hosts_up_to_date(True)
    state = lambda: host.read(".graphcode/host-setup/state")  # noqa: E731
    starting = until(lambda: "phase=starting" in state() or runs_it("1.0.2"), 300, 0.05)
    world.expect("the host starts the new version", starting and "phase=starting" in state(), state())
    restart("1.0.2", signal.SIGKILL)
    world.same("it is there though the Mac died meanwhile", bool(until(lambda: runs_it("1.0.2"), 300, 1)), True)
    time.sleep(60)
    world.same("no failure was shown", [u for u in world.window.updates if u and "failure" in u], [])
    world.check("host", "after both updates")
    world.reaches(world.busy, world.loops[0], "a word after the updates")


def in_every_step(world, name, kind, act):
    """Hands over or back once, with one `act` in every step of it. It goes on by itself. Only what
    `act` says it hit counts: a daemon that is still down cannot be killed. False when it never hit
    one of the steps that matter most."""
    since = world.begin(name)
    places, tried, deadline = [], [], time.monotonic() + 2 * HANDOVER_LIMIT
    while time.monotonic() < deadline:
        place = world.mac.place()
        if place is None:
            break
        if place in tried:
            world.look_if_stuck()
            time.sleep(0.003)
            continue
        tried.append(place)
        if met := act():
            places.append(place)
            world.hit(kind, met if isinstance(met, str) else place)
    world.same(f"{name} finishes all the same", world.finish(since) in ("finished", "over"), True)
    order = TO_HOST if name == "handOver" else TO_MAC
    seen = {place.split()[0] for place in places}
    # The steps of a return take milliseconds, so there one of the last is enough.
    late = {"own asked"} if name == "handOver" else set(order[order.index("own"):]) | {"own asked"}
    world.say(f"     {world.name}: {name} was disturbed in {len(places)} places: {', '.join(places)}")
    if missed := [step for step in order if step not in seen]:
        world.say(f"     {world.name}: not hit: {', '.join(missed)}")
    return bool(late & set(places))


def disturbed(world, kind, act):
    world.make_project()
    for name, owner in (("handOver", "host"), ("takeBack", "mac")):
        senders = world.send_all_ways(name, 2)
        time.sleep(2)
        for number in range(1, 5):
            if was_late := in_every_step(world, name, kind, act):
                break
            if number < 4:
                world.move("takeBack" if name == "handOver" else "handOver")
        world.expect(f"{name}: hit around the change of the owner, in try {number}", was_late)
        time.sleep(5)
        for sender in senders:
            sender.stop()
        world.say(f"     {world.name}: unsent on the host right after {name}: {world.unsent()}")
        for sender in senders:
            sender.judge()
        world.say(f"     {world.name}: unsent on the host at the end: {world.unsent()}")
        world.check(owner, f"after {name}")


def mac_killed_delivering(world):
    """The Mac's daemon dies in the last steps of a return, with messages waiting that it held."""
    world.make_project()
    waited = 0
    for number in range(1, 7):
        world.move("handOver")
        since = world.begin("takeBack")
        # From here on the Mac keeps what is sent, until `deliver`.
        until(lambda: world.mac.place() not in ("check", None), HANDOVER_LIMIT, 0.001)
        held = [
            subprocess.Popen(
                [f"{world.rig.files.bin}/graphcode", "mail", "post", world.path, f"held {number}-{n}"],
                env=world.mac.environment, cwd=world.mac.root, stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT, text=True) for n in range(8)]
        wanted = ("deliver",) if number % 2 else ("take", "start", "deliver")
        until(lambda: world.mac.place() in (*wanted, "letGo", "finish", "close", None), HANDOVER_LIMIT, 0.001)
        place = world.mac.place()
        world.mac.stop(signal.SIGKILL)
        world.hit("kill Mac", world.mac.place())
        waiting = 0
        for path in glob.glob(f"{world.mac.support}/handover/held/outbox-*.log"):
            with open(path, errors="replace") as file:
                lines = file.read().splitlines()
            waiting += sum('"saved"' in line for line in lines) - sum('"settled"' in line for line in lines)
        world.say(f"     {world.name}: killed in {place} with {waiting} messages waiting")
        waited += place == "deliver" and waiting > 0
        told = [(post.communicate()[0].strip(), post.returncode) for post in held]
        world.mac.start()
        outcome = world.finish(since)
        world.expect(f"killed in {place}, the return ends", outcome in ("finished", "over"), outcome)
        time.sleep(2)
        room = world.room(world.mac, world.path)
        # All of them met the kill.
        sent = {f"held {number}-{n}": words for n, (words, code) in enumerate(told) if code == 0}
        saved = [text for text, words in sent.items() if words.startswith("saved")]
        world.expect(f"all {len(saved)} posts told as saved are there", set(saved) <= set(room), (told, room))
        gone = {text: fate(text, world.kept()) for text in sent if text not in room}
        world.expect(f"all {len(sent) - len(saved)} posts told as posted are there", not gone, gone)
        world.expect(f"of {len(sent)} posts told as sent none is there twice", all(room.count(t) <= 1 for t in sent), room)
        world.check("mac", f"return {number}")
    world.expect(f"{waited} times it died in deliver with messages waiting", waited)


def mac_killed(world):
    """The Mac's daemon dies in each step and is started again."""
    def act():
        world.mac.stop(signal.SIGKILL)
        place = world.mac.place()
        # It goes on by itself at once, faster than anybody could wait for its answer.
        world.mac.start(waits=False)
        return place

    disturbed(world, "kill Mac", act)


def host_killed(world):
    """The host's daemon dies in each step. Its service brings it back."""
    disturbed(world, "kill host", world.host.kill)


def link_cut(world):
    """Every ssh connection to the host breaks in each step."""
    disturbed(world, "cut", world.host.cut)


def many_cuts(world):
    """An hour in which every connection to the host breaks as soon as the Mac trusts it again, so
    that it dials at once each time. Neither daemon may keep anything of a lost one."""
    world.make_project()
    world.move("handOver")
    host, cuts, looks = world.host, 0, []
    link = r'S="\$D/hub\.sock"'
    started = up_since = time.monotonic()
    before = world.weights(), host.daemon(), world.mac.process.pid
    while (now := time.monotonic()) - started < 3600:
        if world.mac.has_died():
            raise Failed("the Mac's daemon ended by itself")
        if not run("sudo", "pgrep", "-u", host.user, "-f", link).stdout:
            up_since = now
        elif now - up_since > 32:
            host.cut()
            cuts, up_since = cuts + 1, now
        if now - started > 60 * len(looks):
            looks.append(world.weights())
            world.weigh(f"after {len(looks) - 1} min and {cuts} cuts")
            host.graphcode("mail", "post", world.mac.local, f"minute {len(looks):04}", session=world.loops[0])
        time.sleep(1)
    world.expect(f"the link was cut {cuts} times", cuts > 60, cuts)
    world.same("both daemons are the ones from the start", (host.daemon(), world.mac.process.pid), before[1:])
    for side in ("Mac", "host"):
        for place, kind, most in ((0, "threads", 6), (1, "descriptors", 6), (2, "MB", 30)):
            first, last = (sorted(look[side][place] for look in part)[5] for part in (looks[5:16], looks[-11:]))
            world.expect(f"{side}: {first} {kind} in the first minutes, {last} in the last", last - first <= most)
    until(lambda: any(f"minute {len(looks):04}" in t for t in world.room(world.mac, world.mac.local)), 120, 1)
    posts = [int(m[1]) for t in world.room(world.mac, world.mac.local) if (m := re.search(r"minute (\d{4})", t))]
    world.same("every minute's post arrived once and in order", posts, list(range(1, len(looks) + 1)))
    world.check("host", "after an hour of cuts")


def given_up(world, name, act, after=lambda: None, kind=None):
    """One attempt for each step up to `own`, given up there. Once `own` has won it goes on."""
    order = TO_HOST if name == "handOver" else TO_MAC
    old, new = ("mac", "host") if name == "handOver" else ("host", "mac")
    places = order[: order.index("own") + 1] + ["own asked"]
    if name == "handOver":
        places.insert(places.index("fence") + 1, "fence asked")
    after_these = order[order.index("own") + 1:]
    for wanted in places:
        # A step can be over before a busy machine looks. Then it is given up in the next one.
        ahead = (*places[places.index(wanted):], *after_these, None)
        for tries_left in (2, 1, 0):
            since = world.begin(name)
            place = until(lambda: (p := world.mac.place()) in ahead and (p or "the end"), HANDOVER_LIMIT, 0.003)
            act()
            if place != wanted:
                world.say(f"     {world.name}: {name}: {wanted} was over too soon, so it is {place}")
            outcome = world.finish(since)
            if kind and outcome == "undone":
                world.hit(kind, place)
            after()
            has_won = outcome == "finished" and (place or "").startswith(("own", *after_these, "the end"))
            if outcome != "finished" or has_won or not tries_left:
                break
            # `own` can also win between the look and the act. Giving up that does nothing never passes.
            world.say(f"     {world.name}: {name}: {place} was over before it was given up, so once more")
            world.move("takeBack" if name == "handOver" else "handOver")
        world.expect(f"{name} given up in {place} ends as {outcome}", outcome == "undone" or has_won, outcome)
        world.check(new if has_won else old, f"{name} given up in {place}")
        if has_won:
            break


def called_off(world):
    """A person calls the handover off in each step."""
    world.make_project()
    given_up(world, "handOver", lambda: world.window.ask("cancel", projectPath=world.path), kind="call off")


def return_called_off(world):
    """A person calls the return off in each step."""
    world.make_project()
    world.move("handOver")
    given_up(world, "takeBack", lambda: world.window.ask("cancel", projectPath=world.path), kind="call off")


def left_behind(world):
    """The link breaks while the host's daemon runs and does not own the project yet. Its loops'
    messages stay there, the handover is called off, and the Mac fetches them once the daemon is gone."""
    world.make_project()
    host, mac, ends = world.host, world.mac, threading.Event()

    def cut():
        # Only the link: the calls of the setup have connections of their own.
        while not ends.wait(0.2):
            run("sudo", "pkill", "-KILL", "-u", host.user, "-f", r'S="\$D/hub\.sock"')

    def held():
        # Those to the project only. The ones to a project of the Mac pass between two cuts.
        return world.waiting("left, loop to its project")

    senders = world.send_all_ways("left", 3)
    cutter = threading.Thread(target=cut, daemon=True)
    cutter.start()
    try:
        since = world.begin("handOver")
        until(lambda: (world.mac.step() or "own") == "own", HANDOVER_LIMIT, 0.01)
        seen, began = [], time.monotonic()

        def enough():
            seen[:] = [len(held()), mac.step()]
            return seen[0] >= 5 or seen[1] != "own"

        until(enough, 60, 1)
        world.say(f"     {world.name}: the wait ended after {time.monotonic() - began:.0f} s with {seen[0]} messages in {seen[1]}")
        # Known limit: a post sent after the undo can pass these until the Mac has fetched them.
        for sender in senders:
            sender.stop()
        left, step = held(), mac.step()
        world.expect(
            f"{len(left)} messages wait on the host, and the handover in {step}", len(left) >= 5 and step == "own", left)
        world.window.ask("cancel", projectPath=world.path)
        world.same("it is undone without the link", world.finish(since), "undone")
        world.hit("call off", step)
    finally:
        ends.set()
        cutter.join()
    notes = lambda: glob.glob(f"{mac.support}/handover/leftovers/*.json")  # noqa: E731
    world.expect("the Mac has fetched what was left", until(lambda: not notes(), 120, 1), notes())
    files = [os.path.basename(name) for name in host.files(r"relay/outbox-.*")]
    world.expect(
        "the host's file is put aside", len(files) == 1 and re.search(r"\.log\.taken-[0-9a-f]{64}$", files[0]), files)
    told = [line for line in mac.log(20000).splitlines() if "event=host-leftovers" in line]
    world.expect("none of them was refused", told and "refused=0 unreadable=0" in told[-1], told)
    world.say(f"     {world.name}: {told[-1][25:] if told else 'nothing in the log'}")
    for sender in senders:
        sender.judge()
    world.check("mac", "called off with messages left behind")


def flag_turned_off(world):
    """The feature is turned off in each step. A project can still be taken back."""
    world.make_project()
    given_up(world, "handOver", lambda: world.mac.flag(False), lambda: world.mac.flag(True))
    if (world.host.owner() or ("mac",))[0] == "mac":
        world.move("handOver")
    world.mac.flag(False)
    world.move("takeBack")
    world.check("mac", "taken back without the feature")


def second_mac(world):
    """Another Mac has the project open too. After the handover it starts nothing there."""
    world.make_project()
    other = Mac(world.rig, f"{world.name}b")
    # Another name for the host: one Mac tells its own connections from others by their host.
    path = f"ssh://{world.host.user}-b.test{world.host.project}"
    try:
        other.start()
        window = Window(f"{other.support}/graphcoded.sock", [path])

        def create(title):
            known = set(world.host.launches())
            done = until(
                lambda: (lambda d: d if d.returncode == 0 else None)(other.graphcode(
                    "node", "create", path, "--title", title, "--type", "goal", "--goal", "x",
                    "--backend", "claudeCode")), 30, 2)
            until(lambda: set(world.host.launches()) - known, 25, 1)
            return done, set(world.host.launches()) - known

        done, started = create("Before")
        world.expect("before the handover the other Mac may start a loop", len(started) == 1, done)
        world.loops += started
        world.before = world.host.sessions()
        world.move("handOver")
        done, started = create("After")
        world.expect("after it the other Mac starts nothing", not started, (started, done))
        world.check("host", "with another Mac")
        window.closed = True
    finally:
        other.stop()


def silence(world, signal_name):
    """`STOP` lets every open connection to the host fall silent, and new ones are not touched."""
    return run("sudo", "pkill", f"-{signal_name}", "-u", world.host.user, "-x", "sshd").returncode == 0


def fall_silent(world, name, places, lasting=False, after_miss=lambda: None):
    """Begins `name` until the Mac has waited for a silent call. Mostly a call is under way, but
    the steps are short, and new connections are not silent: then the handover just goes on.
    `lasting` silences each new connection too, until the step is over or the Mac waits."""
    for number in range(1, 7):
        since = world.begin(name)
        until(lambda: world.mac.place() in (*places, None), HANDOVER_LIMIT, 0.001)
        waits = lambda: (world.mac.record() or {"trouble": "over"}).get("trouble")  # noqa: E731
        first, began, hits = world.mac.place(), time.monotonic(), int(silence(world, "STOP"))
        while lasting and world.mac.place() in places and not waits() and time.monotonic() - began < 400:
            hits += silence(world, "STOP")
            time.sleep(0.02)
        trouble = until(waits, 400)
        took = time.monotonic() - began
        world.say(
            f"     {world.name}: {name}, try {number}: silent in {first}, {hits} times a connection was there, "
            f"after {took:.0f} s: {trouble} in {world.mac.place()}")
        # A silent connection is given up after 20 s. Trouble at once is something else.
        if first in places and hits and trouble and trouble != "over" and took >= 5:
            world.hit("silence", first)
            return since, first
        silence(world, "CONT")
        world.same(f"{name} ends without a silent call", world.finish(since) in ("finished", "over"), True)
        world.move("takeBack" if name == "handOver" else "handOver")
        after_miss()
    raise Failed(f"no call of {name} was silent in {places[0]}: 6 tries went on without waiting")


def goes_on_without(world, name, since):
    """The Mac goes on while the old call is still silent. That one wakes up when all is done."""
    outcome = world.finish(since)
    goes_on = outcome in ("finished", "over")
    world.expect(f"{name} goes on over a new connection", goes_on, outcome)
    settled = world.traces()
    silence(world, "CONT")
    time.sleep(10)
    if goes_on:
        world.same(f"{name}: the call that wakes up late changes nothing", world.traces(), settled)
    else:
        world.same(f"{name} finishes once it wakes up", world.finish(since) in ("finished", "over"), True)


def silent_setup(world):
    """The connection falls silent in the long steps that set the host up, each time on a host
    that has nothing of GraphCode yet."""
    world.may_hang = True
    world.make_project()
    for place in ("hostFiles", "service", "settings"):
        try:
            since, _ = fall_silent(world, "handOver", [place], lasting=True, after_miss=world.remove)
            goes_on_without(world, "handOver", since)
        finally:
            silence(world, "CONT")
        world.check("host", f"handOver, silent in {place}")
        world.move("takeBack")
        world.remove()
    world.check("mac", "after three silent setups")


def silent_after_own(world):
    """The connection falls silent once the host owns the project, before the Mac has let go."""
    world.may_hang = True
    world.make_project()
    after_own = TO_HOST[TO_HOST.index("own") + 1:]
    try:
        since, place = fall_silent(world, "handOver", after_own, lasting=True)
        world.same("the host owns it already", (world.host.owner() or ("mac",))[0], "host")
        goes_on_without(world, "handOver", since)
    finally:
        silence(world, "CONT")
    world.check("host", f"handOver, silent in {place}")
    world.reaches(world.busy, world.loops[0], "a word after the silence")


def fence_answer_lost(world):
    """The host raises the owner's number, and the Mac never hears of it. The host's script waits
    for its lock before that, so the connection can fall silent in between."""
    world.make_project()
    host = world.host
    for number in range(1, 7):
        before = (host.owner() or ("mac", 0))[1]
        since = world.begin("handOver")
        until(lambda: world.mac.place() in ("freeze", "fence", "fence asked", None), HANDOVER_LIMIT, 0.001)
        lock = subprocess.Popen(
            ["sudo", "-n", "-u", host.user, "flock", "-o", f"{host.home}/.graphcode/host-setup/lock", "cat"],
            stdin=subprocess.PIPE)
        try:
            asks = until(
                lambda: run("sudo", "pgrep", "-u", host.user, "-f", "^flock -w 10 9").stdout
                or world.mac.place() not in ("freeze", "fence", "fence asked"), 60, 0.01)
            asked = asks and world.mac.place() == "fence asked"
            silent = asked and silence(world, "STOP")
        finally:
            lock.stdin.close()
            lock.wait()
        raised = silent and until(lambda: (host.owner() or ("mac", 0))[1] == before + 1, 8, 0.05)
        unheard = raised and world.mac.place() == "fence asked"
        host.cut()
        if unheard:
            world.hit("silence", "fence")
        world.say(
            f"     {world.name}: try {number}: asked {bool(asked)}, silent {bool(silent)}, "
            f"number raised {bool(raised)}, unheard {bool(unheard)}")
        outcome = world.finish(since)
        world.expect("the handover goes on", outcome in ("finished", "over"), outcome)
        if unheard:
            break
        world.move("takeBack")
    else:
        raise Failed("no answer of the fence was lost: 6 tries went on without that")
    world.same("the number went up once for the fence and once for the owner", host.owner(), ("host", before + 2))
    world.check("host", "after a lost answer of the fence")


def host_killed_early(world):
    """The host's daemon already runs another project of this Mac when a handover begins, and dies
    in each step before `service`. The other project keeps working."""
    world.make_project()
    host, mac = world.host, world.mac
    second, folder = copy.copy(world), f"{host.home}/second"
    second.host = copy.copy(host)
    second.host.project, second.path = folder, f"ssh://{host.user}.test{folder}"
    host.sudo("mkdir", "-p", folder)
    world.window.projects.append(second.path)
    world.window.say({"openProject": {"path": second.path}})
    if not until(lambda: mac.graphcode("status", second.path).returncode == 0, 60):
        raise Failed("the second project did not open")
    node = second.create("--title", "Second", "--type", "goal", "--goal", "waits for mail")
    session = f"graphcode-{node}"
    if not until(lambda: host.launches()[session], 45, 1):
        raise Failed(f"the second project's loop did not start: {host.launches()}")
    world.loops.append(session)
    world.before = host.sessions()
    world.same("three loops run on the host", set(world.before), set(world.loops))
    second.move("handOver")
    owner = second.host.owner()
    world.same("the host owns the second project", owner and owner[0], "host")
    world.confirmed = [folder]

    posts = Sender(
        world, "second project, loop to it",
        lambda text: host.graphcode("mail", "post", second.path, text, session=session),
        lambda: world.room(host, folder), 3)
    early = TO_HOST[: TO_HOST.index("service")]
    hits = collections.Counter()
    for number in range(1, 19):
        left = [step for step in early if not hits[step]]
        if not left:
            break
        if not until(host.daemon, 60):
            raise Failed("the host's daemon did not come back")
        since = world.begin("handOver")
        later = (*TO_HOST[TO_HOST.index(left[0]):], None)
        until(lambda: world.mac.step() in later, HANDOVER_LIMIT, 0.001)
        step = world.mac.step()
        died = step in early and host.kill()
        hits[step] += died
        if died:
            world.hit("kill host", step)
        world.say(f"     {world.name}: try {number}: wanted {left[0]}, killed in {step}: {died}, then in {world.mac.step()}")
        outcome = world.finish(since)
        world.expect(f"killed in {step}: it ends as {outcome}", outcome in ("finished", "over", "undone"), outcome)
        world.same("the host still owns the second project, with the same number", second.host.owner(), owner)
        if (host.owner() or ("mac",))[0] == "host":
            world.move("takeBack")
    posts.stop()
    world.same("the daemon was killed in each step before service", [step for step in early if not hits[step]], [])
    posts.judge()
    text = "a word to the second project"
    sent = mac.graphcode("node", "send", second.path, node, text)
    until(lambda: any(text in t for t in host.typed(session)), 60, 1)
    time.sleep(3)
    world.same(
        "the Mac still reaches its loop, once",
        (sent.returncode, sum(text in t for t in host.typed(session))), (0, 1))
    world.expect("the host still has its loop", node in second.nodes(second.host), second.graph(second.host))
    world.check("mac", "after the kills, with a second project")


def link_silent(world):
    """The connection of a call says nothing any more. The call ends by itself, and what it still
    does once the connection wakes up changes nothing."""
    world.may_hang = True
    world.make_project()

    for name, owner, places in (
        ("handOver", "host", ["copy"]), ("takeBack", "mac", ["freeze"]),
        ("handOver", "host", ["own asked"]), ("takeBack", "mac", TO_MAC[7:])):
        try:
            since, place = fall_silent(world, name, places)
            goes_on_without(world, name, since)
        finally:
            silence(world, "CONT")
        world.check(owner, f"{name}, silent in {place}")


def mac_gone(world):
    """The Mac goes away as soon as the host owns the project, and stays away for minutes. What the
    host's loops sent before lies in the host's own outbox."""
    world.make_project()
    posts = world.send_all_ways("over", 2)
    between = world.send_between_loops("over")
    time.sleep(5)
    since = world.begin("handOver")
    after_own = TO_HOST[TO_HOST.index("own") + 1:]
    until(lambda: world.mac.place() in (*after_own, None), HANDOVER_LIMIT, 0.003)
    world.mac.stop(signal.SIGKILL)
    gone, step = time.monotonic(), world.mac.step()
    world.hit("kill Mac", step)
    world.expect(f"the Mac goes away in {step}, after own", step in after_own, step)
    posts[0].stop()
    time.sleep(20)
    posts[1].stop()
    between.stop()

    there = {
        posts[1]: lambda: world.room(world.host, world.host.project),
        between: lambda: world.host.typed(world.loops[0])}
    waiting = {}
    # New messages wait 60 s for older ones that the Mac may hold. Then the host types what has
    # gathered, about two a second.
    for limit in (30, 100, 240):
        time.sleep(max(0, gone + limit - time.monotonic()))
        for sender, arrived in there.items():
            got = [t for t in sender.sent if any(t in line for line in arrived())]
            missing = [t for t in sender.sent if t not in got]
            world.say(
                f"     {world.name}: {time.monotonic() - gone:.0f} s without the Mac, {sender.title}: "
                f"{len(got)} of {len(sender.sent)} are there, missing {runs(missing)}")
            late = [t for t in missing if t not in sender.held_by_mac()]
            if limit == 100 and late:
                waiting[sender.title] = runs(late)
    world.expect("100 s after own every message is there that the Mac did not hold", not waiting, waiting)
    # The host opens what it owns by itself on its 10 second pass, so its loops need no Mac.
    for name, title in ((world.host.project, "its folder"), (world.path, "the Mac's name")):
        text = f"alone, by {title}"
        done = world.host.graphcode("mail", "post", name, text, session=world.loops[0])
        until(lambda: text in there[posts[1]](), 10, 1)
        world.expect(f"without the Mac a loop can post to its project, by {title}", text in there[posts[1]](), done.text)
        text = f"typed alone, by {title}"
        done = world.host.graphcode("node", "send", name, world.busy, text, session=world.loops[1])
        until(lambda: any(text in line for line in there[between]()), 15, 1)
        world.expect(
            f"without the Mac a loop can reach another, by {title}",
            any(text in line for line in there[between]()), done.text)
    status = world.host.graphcode("status", world.host.project)
    world.say(f"     {world.name}: status on the host says {status.returncode}: {status.text[:300]}")
    opened = [world.host.read(f".graphcode/{n}")[:300] for n in world.host.files(r"(open|recent)[^/]*\.json")]
    world.say(f"     {world.name}: open and recent on the host: {opened}")
    names = [world.host.read(f".graphcode/{n}") for n in world.host.files(r"([^/]+/)?hub-names[^/]*")]
    world.say(f"     {world.name}: names on the host: {names}")
    print("    " + "\n    ".join(world.host.read(".graphcode/graphcoded.log").splitlines()[-50:]), flush=True)
    world.same("the host owns the project all the time", (world.host.owner() or ("mac",))[0], "host")
    world.same("and keeps both sessions", world.host.sessions(), world.before)

    world.mac.start()
    world.same("the handover ends once the Mac is back", world.finish(since) in ("finished", "over"), True)
    for sender in (*posts, between):
        sender.held_come_late = sender is not posts[0]
        sender.judge()
    world.check("host", "after the Mac came back")


def call_stuck(world):
    """A call and the host's daemon stand still while ssh is well, so only the Mac's own limit of
    300 s can end the wait. What wakes up afterwards changes nothing."""
    world.may_hang = True
    limit = 300 if world.rig.real_limits else 60
    world.mac.limits = {TEST_LIMIT: f"{limit}"}
    world.make_project()
    world.move("handOver")
    user = world.host.user
    calls = lambda: run("sudo", "pgrep", "-u", user, "-f", "graphcode handover-call").stdout.split()  # noqa: E731
    must("sudo", "pkill", "-STOP", "-u", user, "-x", "graphcoded")
    since = world.begin("takeBack")
    try:
        until(lambda: world.mac.place() in ("freeze", None), HANDOVER_LIMIT, 0.003)
        began = time.monotonic()
        stopped = until(calls, 60, 0.1) or []
        if stopped:
            run("sudo", "kill", "-STOP", *stopped)
        place = world.mac.place()
        world.expect(f"a call stands still in {place}", place == "freeze" and stopped, (place, stopped))
        until(lambda: (world.mac.record() or {"trouble": "over"}).get("trouble"), 400)
        took = time.monotonic() - began
        world.expect(f"the Mac gives the call up by itself after {took:.0f} s", limit - 10 <= took <= limit + 30, world.mac.record())
        world.expect("while the call still stands there", set(stopped) <= set(calls()), calls())
        world.same("the host still owns the project", (world.host.owner() or ("mac",))[0], "host")
    finally:
        run("sudo", "pkill", "-CONT", "-u", user, "-x", "graphcoded")
        run("sudo", "pkill", "-CONT", "-u", user, "-f", "graphcode handover-call")
    world.same("the return goes on once they wake up", world.finish(since, 400) in ("finished", "over"), True)
    time.sleep(10)
    world.check("mac", "after a call that stood still")


def host_clock(world):
    """The Mac is gone for good after the freeze. The host works again when its clock ends, and
    what is done there meanwhile gets to the Mac with a later copy."""
    limit = 900 if world.rig.real_limits else 45
    world.host.shorten(limit)
    world.make_project()
    world.move("handOver")
    host, number = world.host, world.host.owner()[1]
    since = world.begin("takeBack")
    until(lambda: world.mac.place() in ("copy", None), HANDOVER_LIMIT, 0.003)
    world.mac.stop(signal.SIGKILL)
    began, place = time.monotonic(), world.mac.place()
    world.hit("kill Mac", place)
    frozen = lambda: host.files(r"handover/.*\.freeze")  # noqa: E731
    world.expect(f"the Mac is gone in {place}, and the project is frozen", place == "copy" and frozen(), frozen())

    def create(title):
        return host.graphcode(
            "node", "create", host.project, "--title", title, "--type", "goal", "--goal", "x",
            "--backend", "claudeCode", session=world.loops[0])

    early = create("Early")
    world.expect("a frozen project takes no new loop", early.returncode != 0, early.text)
    until(lambda: not frozen(), limit + 200, 2)
    took = time.monotonic() - began
    world.expect(f"the host waits {limit} s for the Mac, here {took:.0f} s", limit - 10 <= took <= limit + 60, took)
    owner = host.owner()
    world.expect("then it raises the number and stays the owner", owner[0] == "host" and owner[1] > number, (number, owner))

    known = world.nodes(host)
    done = until(lambda: (lambda d: d if d.returncode == 0 else None)(create("Meanwhile")), 60, 2)
    made = until(lambda: world.nodes(host) - known, 30, 1) or set()
    world.expect("and a loop can be made there again", done and len(made) == 1, (done and done.text, made))
    session = f"graphcode-{next(iter(made))}"
    world.same("which starts", bool(until(lambda: host.launches()[session], 45, 1)), True)
    world.loops.append(session)
    world.made |= made
    world.before = host.sessions()
    posted = host.graphcode("mail", "post", host.project, "written meanwhile", session=world.loops[0])
    world.same("and its loops can post", posted.returncode, 0)

    world.mac.start()
    world.same("the return goes on once the Mac is back", world.finish(since) in ("finished", "over"), True)
    world.check("mac", "after the late return")
    world.same("the post is on the Mac once", world.room(world.mac, world.path).count("written meanwhile"), 1)


def host_away(world):
    """The host cannot be reached once it has given the project up, and comes back later."""
    world.make_project()
    keys = f"{world.host.home}/.ssh/authorized_keys"
    cut = f"mv {keys} {keys}.aside; pkill -KILL -u {world.host.user} -x sshd"
    waits = lambda: (world.mac.record() or {}).get("trouble")  # noqa: E731
    # The steps after `own` take milliseconds: it can be over before the host is gone.
    for number in range(1, 7):
        world.move("handOver")
        since = world.begin("takeBack")
        until(lambda: world.mac.place() in (*TO_MAC[7:], None), HANDOVER_LIMIT, 0.001)
        was_cut = run("sudo", "sh", "-c", cut).returncode == 0
        first = world.mac.step()
        if was_cut:
            world.hit("cut", first)
        # The Mac still goes on with an answer it got just before the cut.
        time.sleep(3)
        until(lambda: waits() or not world.mac.record(), 60)
        step, trouble = world.mac.step(), waits()
        world.say(f"     {world.name}: try {number}: in {first} right after the cut, then in {step}, waits: {trouble}")
        if step and trouble:
            break
        must("sudo", "mv", f"{keys}.aside", keys)
        world.finish(since)
    else:
        raise Failed("the host was never gone in time: all 6 returns were over, or did not wait for it")
    time.sleep(40)
    step = world.mac.step()
    world.expect("the last steps wait for the host", step in TO_MAC[7:] and waits(), world.mac.record())
    shown = world.mac.graphcode("status", world.path)
    world.expect("the Mac works on the project meanwhile", shown.returncode == 0, shown.text)
    must("sudo", "mv", f"{keys}.aside", keys)
    world.same("they are done once it is back", world.finish(since) in ("finished", "over"), True)
    world.check("mac", "after the host came back")


SCENARIOS = {
    "there_and_back": (there_and_back, "systemd"),
    "without_systemd": (there_and_back, "detached"),
    "made_on_host": (made_on_host, "systemd"),
    "updated_by_itself": (updated_by_itself, "systemd"),
    "mac_killed": (mac_killed, "systemd"),
    "mac_killed_delivering": (mac_killed_delivering, "systemd"),
    "host_killed": (host_killed, "systemd"),
    "link_cut": (link_cut, "systemd"),
    "link_cut_detached": (link_cut, "detached"),
    "many_cuts": (many_cuts, "systemd"),
    "many_cuts_detached": (many_cuts, "detached"),
    "called_off": (called_off, "systemd"),
    "return_called_off": (return_called_off, "systemd"),
    "left_behind": (left_behind, "systemd"),
    "left_behind_detached": (left_behind, "detached"),
    "flag_turned_off": (flag_turned_off, "detached"),
    "second_mac": (second_mac, "systemd"),
    "link_silent": (link_silent, "systemd"),
    "host_away": (host_away, "systemd"),
    "mac_gone": (mac_gone, "systemd"),
    "silent_setup": (silent_setup, "systemd"),
    "silent_after_own": (silent_after_own, "systemd"),
    "fence_answer_lost": (fence_answer_lost, "systemd"),
    "host_killed_early": (host_killed_early, "systemd"),
    "call_stuck": (call_stuck, "systemd"),
    "host_clock": (host_clock, "systemd"),
}
# Those with a limit of 5 or 15 minutes, which `--slow` waits for in full.
SLOW = ("call_stuck", "host_clock")
# Too long for every pull request, or for the job: only by name.
BY_HAND = (
    "many_cuts", "many_cuts_detached", "silent_setup", "silent_after_own", "fence_answer_lost",
    "host_killed_early")


def table(hits):
    """How often each step was really hit. Only to read: a step without a hit is no failure."""
    kinds = ("kill Mac", "kill host", "cut", "silence", "call off")
    lines = ["handover: how often each step was really hit"]
    for name, steps in (("handOver", TO_HOST), ("takeBack", TO_MAC)):
        lines.append(f"  {name:<10}" + "".join(f"{kind:>11}" for kind in kinds))
        lines += [
            f"  {step:<10}" + "".join(f"{hits[name, step, kind] or '-':>11}" for kind in kinds) for step in steps]
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--artifacts")
    parser.add_argument("--list", action="store_true", help="only print the names of the chosen scenarios")
    parser.add_argument("--slow", action="store_true", help="only the scenarios with a long limit, and wait for the real one")
    parser.add_argument("--part", default="1/1", help="K/N: only every N-th scenario, from the K-th on")
    parser.add_argument("--only", action="append", choices=SCENARIOS)
    options = parser.parse_args()
    part = re.fullmatch(r"([1-9]\d*)/([1-9]\d*)", options.part)
    if not part or int(part[1]) > int(part[2]):
        parser.error("--part takes K/N, with K from 1 to N")
    chosen = options.only or [
        name for name in SCENARIOS if name not in BY_HAND and (name in SLOW or not options.slow)]
    chosen = chosen[int(part[1]) - 1 :: int(part[2])]
    if options.list:
        return print("\n".join(chosen))
    if not options.artifacts:
        parser.error("--artifacts is missing")
    if sys.platform != "linux" or os.environ.get("CI") != "true":
        sys.exit("handover: runs only on a disposable Linux CI machine")
    rig = Rig(os.path.abspath(options.artifacts), options.slow)
    results = {}

    # The same one can be asked for several times, to catch what happens rarely.
    labels = {n: name if chosen.count(name) == 1 else f"{name} {n}" for n, name in enumerate(chosen, 1)}

    def go(number, name):
        scenario, service = SCENARIOS[name]
        world = None
        try:
            world = World(rig, f"{number}", service)
            world.say(f"     {number} is {name}")
            scenario(world)
        except Exception as error:  # noqa: BLE001
            text = str(error) if isinstance(error, Failed) else traceback.format_exc()
            if world:
                world.expect("the scenario runs to its end", False, text)
            else:
                print(f"handover: FAIL {name}: {text}", flush=True)
        finally:
            if world:
                world.close()
                results[labels[number]] = world

    threads = [
        threading.Thread(target=go, args=(number, name))
        for number, name in enumerate(chosen, 1)]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()
    failed = [n for n in labels.values() if n not in results or results[n].failures]
    passed = sum(line.startswith("handover: ok") for w in results.values() for line in w.lines)
    print(table(sum((world.hits for world in results.values()), collections.Counter())), flush=True)
    slowest = max(results, key=lambda name: results[name].longest_freeze, default=None)
    if slowest:
        print(f"handover: the Mac's longest freeze took {results[slowest].longest_freeze:.1f} s, in {slowest}")
    if failed:
        print(f"handover: FAILED in {', '.join(failed)}; {passed} checks passed")
        for name, world in results.items():
            for line in world.lines:
                if "FAIL" in line:
                    print(f"  {name}: {line}")
        sys.exit(1)
    print(f"handover: PASS, {passed} checks")


main()
