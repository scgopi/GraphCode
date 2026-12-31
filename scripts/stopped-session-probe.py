#!/usr/bin/env python3
"""Sends a message into a session that stops answering, with a real graphcoded and a real zmx.

Three loops per world: one session stops after it took the text and goes on 3 s later, one
stops there for longer than the daemon tries, one is stopped from the beginning. A message must
be typed once, when the session answers again if need be, or be kept in the loop's memory. It is
never lost and never typed twice.

usage: stopped-session-probe.py <graphcoded> <graphcode> <zmx> [--ssh]

--ssh runs the loops behind ssh to root@127.0.0.1 as well. It writes to root's home folder, so
it is only for a container that is thrown away.
"""
import concurrent.futures
import glob
import json
import os
import pwd
import re
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time

daemon_binary, cli_binary, zmx_binary = (os.path.abspath(path) for path in sys.argv[1:4])
WARNING = "may already have been typed"
failures = 0

AGENT = """#!/usr/bin/env python3
import os, subprocess, tty
tty.setraw(0)
# As Claude Code's own hook says it. What waited is typed only into a session that is ready.
subprocess.run(["zmx", "set", os.environ["ZMX_SESSION"], "presence=idle"], capture_output=True)
path = os.path.join(%r, "typed-" + os.environ["ZMX_SESSION"])
with open(path, "ab", buffering=0) as typed:
    while data := os.read(0, 65536):
        typed.write(data)
"""


def check(name, passed, detail=""):
    global failures
    failures += 0 if passed else 1
    print(f"stopped: {'ok  ' if passed else 'FAIL'} {name}{' - ' + detail if detail else ''}",
          flush=True)


def until(seconds, condition, pause=0.1):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if found := condition():
            return found
        time.sleep(pause)
    return condition()


class World:
    def __init__(self, label, flag, ssh=False):
        self.label = label
        self.root = tempfile.mkdtemp(prefix="gcst.", dir="/tmp")
        self.support, self.zmx_folder, self.state, project, tools = (
            os.path.join(self.root, name) for name in ("s", "z", "t", "p", "b"))
        for path in (self.support + "/bin", self.zmx_folder, self.state, project, tools):
            os.makedirs(path)
        # On macOS HOME alone does not keep a daemon out of the real ~/.graphcode.
        home = os.path.realpath(pwd.getpwuid(os.getuid()).pw_dir)
        for path in (self.support, self.zmx_folder):
            if os.path.realpath(path).startswith(home + os.sep):
                sys.exit("stopped: refusing to run outside a throwaway directory")
        self.project = f"ssh://root@127.0.0.1{project}" if ssh else project
        os.symlink(zmx_binary, self.support + "/bin/zmx")
        os.symlink(zmx_binary, tools + "/zmx")
        with open(tools + "/claude", "w") as agent:
            agent.write(AGENT % self.state)
        os.chmod(tools + "/claude", 0o755)
        settings = f'export PATH="{tools}:$PATH"\nexport ZMX_DIR="{self.zmx_folder}"\n'
        for folder in [self.root] + ([home] if ssh else []):
            with open(folder + "/.zshrc", "w") as shell:
                shell.write(settings)
        self.environment = {
            "HOME": self.root, "PATH": "/usr/bin:/bin", "SHELL": "/bin/zsh",
            "GRAPHCODE_SUPPORT_DIR": self.support, "ZMX_DIR": self.zmx_folder,
        }
        if flag:
            open(self.support + "/remote-daemons.on", "w").close()
        with open(self.root + "/out", "ab") as output:
            self.daemon = subprocess.Popen(
                [daemon_binary], env=self.environment, stdout=output, stderr=output)
        self.stopped = set()
        self.loops = []

    def run(self, *command):
        return subprocess.run(
            command, env=self.environment, timeout=90, stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True).stdout

    def open(self):
        """Adds the project as the app does; the command line only takes a remote one it knows."""
        with socket.socket(socket.AF_UNIX) as app:
            app.connect(self.support + "/graphcoded.sock")
            for command in ({"restoreOpenProjects": {}}, {"openProject": {"path": self.project}}):
                data = json.dumps(command).encode()
                app.sendall(struct.pack(">I", len(data)) + data)
            return until(30, lambda: self.project in self.run(cli_binary, "projects"))

    def loop(self, title):
        """A loop whose agent listens: its session, and the process that owns the session."""
        made = self.run(cli_binary, "node", "create", self.project, "--title", title, "--type",
                        "goal", "--goal", "listen")
        ids = re.findall(r"[0-9A-F]{8}(?:-[0-9A-F]{4}){3}-[0-9A-F]{12}", made)
        loop = next((each for each in ids if each not in self.loops), None)
        if not loop:
            sys.exit(f"stopped: no loop: {made}")
        self.loops.append(loop)
        session = f"graphcode-{loop}"
        if not until(60, lambda: os.path.exists(f"{self.state}/typed-{session}")):
            sys.exit(f"stopped: {self.label}: the agent never started\n{self.logs()}")
        row = next(line for line in self.run(zmx_binary, "ls").splitlines() if session in line)
        program = re.search(r"\bpid=(\d+)", row).group(1)
        owner = int(self.run("ps", "-o", "ppid=", "-p", program))
        if "zmx" not in self.run("ps", "-o", "command=", "-p", str(owner)):
            sys.exit(f"stopped: {owner} is not the session's daemon")
        return loop, session, owner

    def pause(self, owner, stop=True):
        os.kill(owner, signal.SIGSTOP if stop else signal.SIGCONT)
        (self.stopped.add if stop else self.stopped.discard)(owner)

    def typed(self, session):
        with open(f"{self.state}/typed-{session}", "rb") as file:
            return file.read().decode(errors="replace")

    def log(self, loop):
        with open(self.support + "/graphcoded.log", errors="replace") as file:
            return [line.strip() for line in file if " event=send-" in line and loop in line]

    def memory(self, mark):
        found = []
        for path in glob.glob(self.support + "/**/*", recursive=True):
            if "/memory/" in path and path.endswith("/LOG.txt"):
                with open(path, errors="replace") as file:
                    found += [line for line in file if mark in line]
        return found

    def logs(self):
        text = self.run(zmx_binary, "ls")
        for path in (self.root + "/out", self.support + "/graphcoded.log",
                     self.support + "/dials.log"):
            if os.path.exists(path):
                with open(path, errors="replace") as file:
                    text += f"--- {path}\n" + "".join(file.readlines()[-40:])
        return text

    def close(self):
        for owner in list(self.stopped):
            self.pause(owner, stop=False)
        self.daemon.terminate()
        try:
            self.daemon.wait(20)
        except subprocess.TimeoutExpired:
            self.daemon.kill()
            self.daemon.wait()
        for name in re.findall(r"name=(graphcode-\S+)", self.run(zmx_binary, "ls")):
            self.run(zmx_binary, "kill", "--force", name)
        shutil.rmtree(self.root, ignore_errors=True)


def judge(world, name, loop, session, mark, outcome, times, submitted, kept):
    line = until(75, lambda: world.log(loop))
    time.sleep(2)
    typed, memory = world.typed(session), world.memory(mark)
    text_then_enter = re.search(re.escape(mark) + r"[^\r]*\r", typed) is not None
    check(f"{world.label}: {name}",
          bool(line) and outcome in line[-1] and typed.count(mark) == times
          and text_then_enter == submitted and kept(memory),
          f"{line[-1].split(' event=')[-1] if line else 'no outcome in the log'}; "
          f"typed {typed.count(mark)} times, Enter {'seen' if text_then_enter else 'not seen'}, "
          f"{len(memory)} in memory")


def goes_on(world, loops):
    loop, session, owner = loops
    world.run(cli_binary, "node", "send", world.project, loop, "mark-short-end")
    until(30, lambda: "mark-short-end" in world.typed(session), 0.005)
    world.pause(owner)
    time.sleep(3)
    world.pause(owner, stop=False)
    judge(world, "a session that stops after the text and goes on gets the Enter", loop, session,
          "mark-short-end", "send-typed", 1, True, lambda memory: not memory)


def stays_stopped(world, loops):
    loop, session, owner = loops
    world.run(cli_binary, "node", "send", world.project, loop, "mark-long-end")
    until(30, lambda: "mark-long-end" in world.typed(session), 0.005)
    world.pause(owner)
    until(75, lambda: world.log(loop))
    world.pause(owner, stop=False)
    judge(world, "a session that stays stopped after the text is not typed into again", loop,
          session, "mark-long-end", "reason=maybe-typed", 1, False,
          lambda memory: len(memory) == 1 and WARNING in memory[0])


def never_answers(world, loops):
    loop, session, owner = loops
    world.pause(owner)
    world.run(cli_binary, "node", "send", world.project, loop, "mark-never-end")
    held = until(75, lambda: world.log(loop))
    check(f"{world.label}: a message for a session that does not answer waits",
          bool(held) and "event=send-held" in held[-1] and not world.typed(session),
          held[-1].split(" event=")[-1] if held else "no outcome in the log")
    world.pause(owner, stop=False)
    until(75, lambda: "event=send-typed" in world.log(loop)[-1])
    judge(world, "it is typed once when the session answers again", loop, session,
          "mark-never-end", "send-typed", 1, True, lambda memory: not memory)


def probe(world):
    before = failures
    try:
        if not until(20, lambda: os.path.exists(world.support + "/graphcoded.sock")):
            check(f"{world.label}: the daemon starts", False, world.logs())
            return
        if not world.open():
            check(f"{world.label}: the project opens", False, world.logs())
            return
        parts = [goes_on, stays_stopped, never_answers]
        loops = [world.loop(part.__name__) for part in parts]
        with concurrent.futures.ThreadPoolExecutor(len(parts)) as pool:
            for part in [pool.submit(part, world, own) for part, own in zip(parts, loops)]:
                part.result()
        if failures > before:
            print(world.logs(), flush=True)
    finally:
        world.close()


worlds = [("flag off", False, False), ("flag on", True, False)]
if "--ssh" in sys.argv:
    if os.getuid() != 0 or not os.path.exists("/.dockerenv"):
        sys.exit("stopped: --ssh is only for a container")
    worlds.append(("over ssh", False, True))
with concurrent.futures.ThreadPoolExecutor(len(worlds)) as every:
    for done in [every.submit(lambda each: probe(World(*each)), each) for each in worlds]:
        done.result()
print(f"stopped: {'PASS' if not failures else 'FAILED'}", flush=True)
sys.exit(1 if failures else 0)
