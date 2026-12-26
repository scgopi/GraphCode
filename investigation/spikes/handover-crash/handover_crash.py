#!/usr/bin/env python3
"""Kills the process that freezes and thaws a project at each point, starts a real graphcoded on
what is left, and checks that the project stays still while it is held and that every message is
typed once, in order, after it is released.

The project is a local folder on a machine set up as a host, so nothing dials. Everything lives
in a throwaway directory with a private zmx; the installed daemon is not touched.

Usage: handover_crash.py <dir with graphcoded, graphcode and handover-crash> [zmx binary] [runs]
"""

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
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "relay-crash"))
import throwaway  # noqa: E402

bin_dir = os.path.abspath(sys.argv[1])
zmx_source = sys.argv[2] if len(sys.argv) > 2 else os.path.expanduser("~/.graphcode/bin/zmx")
runs = int(sys.argv[3]) if len(sys.argv) > 3 else 1
POINTS = ["saved", "frozen", "held", "opened", "started", "released"]
ONLY = sys.argv[4:]
failures = 0


def wait(condition, seconds):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if condition():
            return True
        time.sleep(0.1)
    return False


class Run:
    def __init__(self, point):
        self.point = point
        # Short: a socket's path is at most 104 bytes.
        self.root = os.path.realpath(tempfile.mkdtemp(prefix="gh", dir="/tmp"))
        self.support, self.project = f"{self.root}/s", f"{self.root}/proj"
        for directory in (f"{self.support}/bin", self.project, f"{self.root}/home", f"{self.root}/zmx"):
            os.makedirs(directory)
        # Without the feature a daemon keeps queued follow-ups in memory only.
        open(f"{self.support}/remote-daemons.on", "w").close()
        self.zmx = f"{self.support}/bin/zmx"
        shutil.copy(zmx_source, self.zmx)
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(("ZMX", "GRAPHCODE"))}
        self.env.update(GRAPHCODE_SUPPORT_DIR=self.support, ZMX_DIR=f"{self.root}/zmx",
                        HOME=f"{self.root}/home", KILL_AT=point)
        self.daemon = self.session = self.window = None
        self.failed = []

    def check(self, name, condition, detail=""):
        if not condition:
            self.failed.append(name)
            print(f"FAIL {self.point}: {name}: {detail}", flush=True)

    def run(self, *command):
        throwaway.require(self.env)
        result = subprocess.run(command, env=self.env, capture_output=True, text=True, timeout=60)
        return result.returncode, result.stdout + result.stderr

    def cli(self, *args):
        return self.run(f"{bin_dir}/graphcode", *args)

    def start(self):
        throwaway.require(self.env)
        self.daemon = subprocess.Popen(
            [f"{bin_dir}/graphcoded"], env=self.env, cwd=self.root,
            stdout=open(f"{self.root}/daemon.log", "a"), stderr=subprocess.STDOUT)
        path = f"{self.support}/graphcoded.sock"

        def answers():
            try:
                self.window = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                self.window.connect(path)
                return True
            except OSError:
                return False
        self.check("the daemon listens", wait(answers, 20))
        frame = json.dumps({"openProject": {"path": self.project}}).encode()
        self.window.sendall(struct.pack(">I", len(frame)) + frame)
        time.sleep(1)

    def kill(self):
        if self.window:
            self.window.close()
        if self.daemon:
            self.daemon.send_signal(signal.SIGKILL)
            self.daemon.wait()
        self.window = self.daemon = None

    def typed(self):
        try:
            with open(f"{self.root}/typed") as file:
                return re.findall(r"message-\d+", file.read())
        except FileNotFoundError:
            return []

    def saved_mail(self):
        folder = f"{self.support}/projects"
        for name in os.listdir(folder):
            if name.endswith(".json") and not name.endswith(".mailroom.json"):
                with open(f"{folder}/{name}") as file:
                    return json.dumps(json.load(file).get("savedMail"))

    def freezes(self):
        folder = f"{self.support}/handover"
        return [f"{folder}/{n}" for n in os.listdir(folder) if n.endswith(".freeze")]

    def play(self):
        crash = [f"{bin_dir}/handover-crash"]
        self.start()
        code, output = self.cli("node", "create", self.project, "--title", "Busy", "--type", "main")
        node = re.search(r"[0-9A-F]{8}(?:-[0-9A-F]{4}){3}-[0-9A-F]{12}", output)
        self.check("loop created", code == 0 and node, output)
        node = node.group(0)
        self.session = f"graphcode-{node}"
        script = f'while IFS= read -r line; do printf "%s\\n" "$line" >> {self.root}/typed; done'
        code, output = self.run(self.zmx, "run", self.session, "-d", "/bin/sh", "-c", script)
        self.check("session started", code == 0, output)
        self.run(self.zmx, "set", self.session, "presence=busy")
        code, output = self.cli("node", "send", self.project, node, "--follow-up", "message-1")
        self.check("message-1 accepted", code == 0, output)
        self.check("message-1 is on the disk", "message-1" in self.saved_mail(), self.saved_mail())
        self.kill()

        code, output = self.run(*crash, "prepare", self.support, self.project, node)
        self.check("prepared", code == 0, output)
        code, output = self.run(*crash, "freeze", self.support, self.project, node)
        self.check("killed where it should be", code == -signal.SIGKILL, (code, output))
        reached = re.findall(r"^(\w+)$", output, re.M)
        self.check("not later", reached == POINTS[1:POINTS.index(self.point) + 1], output)
        expected = ["message-1"] + re.findall(r"accepted (message-\d+)", output)
        self.check("what was sent was accepted", "refused" not in output, output)

        frozen = self.freezes()
        self.check("held on the disk until it was opened",
                   bool(frozen) == (self.point in ("saved", "frozen", "held")), frozen)
        self.start()
        if frozen:
            self.run(self.zmx, "set", self.session, "presence=idle")
            code, output = self.cli("node", "create", self.project, "--title", "Late", "--type", "main")
            self.check("an edit is refused while held", code != 0 and "taken back" in output, output)
            code, output = self.cli("node", "send", self.project, node, "--follow-up", "message-4")
            self.check("a message is taken while held", code == 0, output)
            expected.append("message-4")
            time.sleep(12)  # Longer than the daemon's 10 second pass.
            self.check("nothing typed while held", self.typed() == [], self.typed())
            self.kill()
            for file in frozen:
                os.remove(file)
            self.start()
        self.run(self.zmx, "set", self.session, "presence=idle")
        wait(lambda: len(self.typed()) >= len(expected), 60)
        time.sleep(3)
        self.check("typed once each, in order", self.typed() == expected, (self.typed(), expected))
        code, output = self.cli("node", "create", self.project, "--title", "After", "--type", "main")
        self.check("edits work again", code == 0, output)

    def clean(self):
        self.kill()
        if self.session:
            self.run(self.zmx, "kill", self.session)
        if self.failed:
            print(f"kept {self.root}")
        else:
            shutil.rmtree(self.root)


for point in ONLY or POINTS:
    for number in range(runs):
        run = Run(point)
        try:
            run.play()
        except Exception as error:  # noqa: BLE001
            run.check("ran to its end", False, repr(error))
        finally:
            run.clean()
        failures += bool(run.failed)
        print(("FAIL " if run.failed else "PASS ") + f"killed at {point}, run {number + 1}", flush=True)
sys.exit(1 if failures else 0)
