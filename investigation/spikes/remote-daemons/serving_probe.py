#!/usr/bin/env python3
"""What a real graphcoded speaks, with the remoteDaemons flag, a host mark or a delegated
list on the disk, and with none of them. Everything lives in throwaway directories.

Usage: serving_probe.py <graphcoded>
"""

import json
import os
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "relay-crash"))
import throwaway  # noqa: E402

BINARY = os.path.abspath(sys.argv[1])
HELLO = {"version": 2, "kind": "hello", "supportedVersions": [1, 2]}
# RFC 6761: never resolves, so nothing here can reach a machine.
PROJECT = {"host": "ssh://dev@host.invalid", "macName": "ssh://dev@host.invalid/srv/app"}
failures = []


def check(name, condition, detail=""):
    print(("PASS " if condition else "FAIL ") + name + ("" if condition else f": {detail}"), flush=True)
    if not condition:
        failures.append(name)


class Daemon:
    def __init__(self, *files):
        self.root = os.path.realpath(tempfile.mkdtemp(prefix="gs", dir="/tmp"))
        self.support = f"{self.root}/s"
        for name in ("s", "z", "h"):
            os.makedirs(f"{self.root}/{name}")
        for name in files:
            self.put(name)
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(("ZMX", "GRAPHCODE"))}
        self.env.update(
            GRAPHCODE_SUPPORT_DIR=self.support, ZMX_DIR=f"{self.root}/z", HOME=f"{self.root}/h")
        self.process = self.start()
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline and not self.answers():
            time.sleep(0.05)

    def put(self, name):
        text = ""
        if name == "remote-delegated.json":
            text = json.dumps({"projects": [PROJECT], "version": 1}, separators=(",", ":"))
        elif name == "damaged":
            name, text = "remote-delegated.json", "{"
        with open(f"{self.support}/{name}", "w") as file:
            file.write(text)

    def start(self, *arguments):
        throwaway.require(self.env)
        return subprocess.Popen(
            [BINARY, *arguments], env=self.env, cwd=self.root, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT)

    def dial(self):
        client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        client.settimeout(5)
        client.connect(f"{self.support}/graphcoded.sock")
        return client

    def answers(self):
        try:
            self.dial().close()
            return True
        except OSError:
            return False

    def say(self, frame):
        """With the flag off a reply is sometimes lost: a connection that has just closed can
        take the next one's descriptor with it. That is what the flag fixes."""
        try:
            with self.dial() as client:
                client.settimeout(1)
                data = json.dumps(frame).encode()
                client.sendall(struct.pack(">I", len(data)) + data)
                size = struct.unpack(">I", client.recv(4, socket.MSG_WAITALL))[0]
                return json.loads(client.recv(size, socket.MSG_WAITALL))
        except (OSError, struct.error) as error:
            return {"no answer": str(error)}

    def ends(self, *arguments):
        """The exit code and output of a second graphcoded, or None if it kept running. It
        waits 5 seconds for the lock."""
        second = self.start(*arguments)
        try:
            output, _ = second.communicate(timeout=15)
            return second.returncode, output.decode()
        except subprocess.TimeoutExpired:
            second.kill()
            second.communicate()
            return None

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.process.kill()
        self.process.communicate()
        shutil.rmtree(self.root)


def soon(answer):
    """The daemon looks at its files at most once a second."""
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline and not answer()[0]:
        time.sleep(0.2)
    return answer()


def refuses_v2(daemon):
    answer = daemon.say(HELLO)
    return "errorOccurred" in answer, answer


def speaks_v2(daemon):
    answer = daemon.say(HELLO)
    return answer.get("selectedVersion") == 2 and "relay.v1" in answer.get("capabilities", []), answer


for name, files in {
    "the flag": ["remote-daemons.on"],
    "the trial file": ["remote-daemons.trial"],
    "a host mark": ["host-daemon.on"],
    "a delegated project": ["remote-delegated.json"],
    "a damaged list": ["damaged"],
}.items():
    with Daemon(*files) as daemon:
        check(f"{name}: v2 with relay.v1", *speaks_v2(daemon))
        answer = daemon.say({"listRecentProjects": {}})
        check(f"{name}: v1 still served", "recentProjectsListed" in answer, answer)
        ended = daemon.ends()
        check(f"{name}: a second daemon gives up", ended is not None and ended[0] == 1, ended)
        ended = daemon.ends("--version")
        check(f"{name}: --version starts nothing", ended is not None and ended[0] == 0, ended)
        check(f"{name}: the first daemon is still reached", daemon.answers())

with Daemon() as daemon:
    check("nothing: v2 is refused as before", *soon(lambda: refuses_v2(daemon)))
    files = sorted(os.listdir(daemon.support))
    check("nothing: no new files but the lock", {"graphcoded.lock", "tunnels", "hub-id", "relay"} & set(files) == {"graphcoded.lock"}, files)
    ended = daemon.ends()
    check("nothing: a second daemon gives up", ended is not None and ended[0] == 1, ended)
    daemon.put("remote-delegated.json")
    check("a first delegated project needs no restart", *soon(lambda: speaks_v2(daemon)))
    os.remove(f"{daemon.support}/remote-delegated.json")
    check("nor does taking the last one back", *soon(lambda: refuses_v2(daemon)))

with Daemon() as daemon:
    daemon.put("remote-daemons.trial")
    check("the trial file needs no restart", *soon(lambda: speaks_v2(daemon)))
    os.remove(f"{daemon.support}/remote-daemons.trial")
    check("nor does removing it", *soon(lambda: refuses_v2(daemon)))

print(f"{len(failures)} failed" if failures else "all passed")
sys.exit(bool(failures))
