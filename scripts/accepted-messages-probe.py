#!/usr/bin/env python3
"""Sends many messages at once with the real command line, to a real graphcoded.

A message whose sender was told that it went through must be in the project's files. The
command line hangs up at the first change it hears of, also one that somebody else made,
so with many senders some have gone before the daemon reads their message.

usage: accepted-messages-probe.py <graphcoded> <graphcode>
"""
import concurrent.futures
import os
import pwd
import re
import shutil
import subprocess
import sys
import tempfile
import time

daemon_binary, cli_binary = (os.path.abspath(path) for path in sys.argv[1:3])
AT_ONCE = 60
# A room keeps 200 notices and 200 letters, so every round has a project of its own.
ROUNDS = 10
failures = 0


def check(name, passed, detail=""):
    global failures
    failures += 0 if passed else 1
    print(f"accepted: {'ok  ' if passed else 'FAIL'} {name}{' - ' + detail if detail else ''}",
          flush=True)


class World:
    def __init__(self, flag):
        self.root = tempfile.mkdtemp(prefix="gcam.", dir="/tmp")
        self.support = os.path.join(self.root, "s")
        zmx = os.path.join(self.root, "z")
        os.makedirs(self.support)
        os.makedirs(zmx)
        # On macOS HOME alone does not keep a daemon out of the real ~/.graphcode.
        home = os.path.realpath(pwd.getpwuid(os.getuid()).pw_dir)
        for path in (self.support, zmx):
            if os.path.realpath(path).startswith(home + os.sep):
                sys.exit("accepted: refusing to run outside a throwaway directory")
        self.environment = {
            "HOME": self.root,
            "PATH": "/usr/bin:/bin",
            "GRAPHCODE_SUPPORT_DIR": self.support,
            "ZMX_DIR": zmx,
        }
        if flag:
            open(os.path.join(self.support, "remote-daemons.on"), "w").close()
        with open(os.path.join(self.root, "out"), "ab") as output:
            self.daemon = subprocess.Popen(
                [daemon_binary], env=self.environment, stdout=output, stderr=output)

    def cli(self, *arguments):
        try:
            return subprocess.run(
                [cli_binary, *arguments], env=self.environment, timeout=60,
                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                text=True)
        except subprocess.TimeoutExpired:
            return subprocess.CompletedProcess(arguments, 124, "no answer in 60 s")

    def is_up(self):
        for _ in range(100):
            if os.path.exists(os.path.join(self.support, "graphcoded.sock")):
                return True
            time.sleep(0.1)
        return False

    def files(self):
        text = []
        for folder, _, names in os.walk(self.support):
            for name in names:
                if name.endswith(".log") or name.endswith(".sock"):
                    continue
                try:
                    with open(os.path.join(folder, name), errors="replace") as file:
                        text.append(file.read())
                except OSError:
                    pass
        return "\n".join(text)

    def close(self):
        self.daemon.terminate()
        try:
            self.daemon.wait(20)
        except subprocess.TimeoutExpired:
            self.daemon.kill()
            self.daemon.wait()
        shutil.rmtree(self.root, ignore_errors=True)


def send_many(flag):
    label = f"flag {'on' if flag else 'off'}"
    world = World(flag)
    try:
        if not world.is_up():
            check(f"{label}: the daemon starts", False)
            return
        targets = []
        for turn in range(ROUNDS):
            project = os.path.join(world.root, f"p{turn}")
            os.makedirs(project)
            made = world.cli("node", "create", project, "--title", "Target",
                             "--type", "turn", "--check", "none", "--prompt", "hello")
            found = re.search(r"[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}",
                              world.cli("status", project).stdout)
            if not found:
                check(f"{label}: a loop to write to", False, made.stdout[-300:])
                return
            targets.append((project, found.group()))
        began = time.monotonic()
        told, others = {}, []
        with concurrent.futures.ThreadPoolExecutor(AT_ONCE) as pool:
            for turn, (project, loop) in enumerate(targets):
                calls = {}
                for number in range(AT_ONCE):
                    mark = f"message-{turn}-{number}-end"
                    verb = (("node", "send", project, loop) if number % 2
                            else ("mail", "post", project))
                    calls[pool.submit(world.cli, *verb, mark)] = (mark, verb[1])
                for call in concurrent.futures.as_completed(calls):
                    mark, verb = calls[call]
                    answer = call.result()
                    line = (answer.stdout.strip().splitlines() or [""])[-1]
                    if answer.returncode == 0:
                        told[mark] = f"{verb}: {line}"
                    else:
                        others.append(f"{verb}: exit {answer.returncode}, {line}")
        # What the daemon has read but not yet applied when the last sender has gone.
        deadline = time.monotonic() + 10
        while True:
            text = world.files()
            lost = [mark for mark in told if mark not in text]
            if not lost or time.monotonic() > deadline:
                break
            time.sleep(0.5)
        sent = AT_ONCE * ROUNDS
        check(f"{label}: nearly all of {sent} messages are accepted", len(told) >= sent * 0.95,
              f"{len(told)} accepted, {time.monotonic() - began:.0f} s"
              + "".join(f"\n    {other}" for other in others[:5]))
        check(f"{label}: every accepted message is in the project's files", not lost,
              f"{len(lost)} of {len(told)} are nowhere"
              + "".join(f"\n    {mark}, its sender was told {told[mark]}" for mark in lost[:10]))
        check(f"{label}: the daemon still runs", world.daemon.poll() is None)
    finally:
        world.close()


for flag in (False, True):
    send_many(flag)
print("accepted: " + ("PASS" if not failures else f"{failures} FAILED"))
sys.exit(1 if failures else 0)
