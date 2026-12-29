#!/usr/bin/env python3
"""A real graphcoded as a host, with scripts/fake-graphcode-nod in the place where host setup puts
Nod. This script is the Mac: it speaks the link's protocol to the daemon's socket.

  too early · settings turn Nod on · launch · the log in order · a command once, also after the
  daemon was killed · a file for a message · the card · settings turn Nod off

usage: nod-host-e2e.py <dir with graphcoded and graphcode> <zmx binary>
"""

import base64
import json
import os
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time
import uuid

bin_dir, zmx = (os.path.abspath(path) for path in sys.argv[1:3])
root = tempfile.mkdtemp(prefix="gnh", dir="/tmp")  # short: sun_path is 104 bytes
support, home, zmx_dir = f"{root}/s", f"{root}/h", f"{root}/z"
project = os.path.realpath(root) + "/proj"
for directory in (f"{support}/bin", f"{support}/current/nod", home, zmx_dir, project):
    os.makedirs(directory)
shutil.copy(zmx, f"{support}/bin/zmx")
fake = shutil.copy(os.path.join(os.path.dirname(__file__), "fake-graphcode-nod"),
                   f"{support}/current/nod/graphcode-nod")
os.chmod(fake, 0o755)
for mark in ("host-daemon.on", "remote-daemons.on"):
    open(f"{support}/{mark}", "w").close()
env = {"HOME": home, "CFFIXED_USER_HOME": home, "PATH": "/opt/homebrew/bin:/usr/bin:/bin",
       "GRAPHCODE_SUPPORT_DIR": support, "ZMX_DIR": zmx_dir}
rules = {"shell": "ask", "network": "ask", "editsInWorktree": "reviewHunks",
         "editsOutsideWorktree": "never", "messagesOtherLoops": "draftForMe", "spendCapUSD": 0}
failures = []


def check(name, condition, detail=""):
    print(("PASS " if condition else "FAIL ") + name
          + (f" - {str(detail)[:600]}" if detail != "" and not condition else ""), flush=True)
    if not condition:
        failures.append(name)


def until(condition, seconds):
    deadline = time.time() + seconds
    while time.time() < deadline:
        found = condition()
        if found:
            return found
        time.sleep(0.3)
    return condition()


def cli(*words):
    done = subprocess.run([f"{bin_dir}/graphcode", *words], env=env, capture_output=True, text=True)
    return done.stdout + done.stderr


def start_daemon():
    process = subprocess.Popen([f"{bin_dir}/graphcoded"], env=env, cwd=root,
                               stdout=open(f"{root}/daemon.out", "a"), stderr=subprocess.STDOUT)
    until(lambda: os.path.exists(f"{support}/graphcoded.sock"), 20)
    return process


class Link:
    """One connection, as the Mac's daemon has it."""

    def __init__(self):
        self.socket = socket.socket(socket.AF_UNIX)
        self.socket.settimeout(60)

        def connected():
            try:
                self.socket.connect(f"{support}/graphcoded.sock")
                return True
            except OSError:
                return False
        until(connected, 20)
        self.write({"version": 2, "kind": "hello", "supportedVersions": [2],
                    "clientID": str(uuid.uuid4())})
        self.hello = self.read()

    def write(self, message):
        data = json.dumps(message).encode()
        self.socket.sendall(struct.pack(">I", len(data)) + data)

    def read(self):
        def exactly(count):
            data = b""
            while len(data) < count:
                part = self.socket.recv(count - len(data))
                if not part:
                    raise ConnectionError("closed")
                data += part
            return data
        return json.loads(exactly(struct.unpack(">I", exactly(4))[0]))

    def ask(self, command):
        name = str(uuid.uuid4()).upper()
        self.write({"version": 2, "kind": "request", "requestID": name, "command": command})
        while True:
            answer = self.read()
            if answer.get("requestID") == name:
                return answer

    def nod(self, node, request):
        answer = self.ask({"nod": {"projectPath": project, "nodeID": node, "request": request}})
        told = (answer.get("event") or {}).get("nod")
        return told["_0"] if told else {"refused": (answer.get("error") or answer)}

    def settings(self, nod):
        return self.ask({"hostSettings": {"_0": {"nod": nod} if nod else {}}})


class Log:
    """Reads the chat's log piece by piece and keeps its place, over any number of links."""

    def __init__(self, node):
        self.node, self.name, self.at, self.data = node, None, 0, b""

    def read(self, link):
        while True:
            place = {"at": self.at, **({"log": self.name} if self.name else {})}
            told = link.nod(self.node, {"events": place}).get("events")
            if not told or not told.get("data"):
                return self.records()
            if told["at"] == 0:
                self.data = b""
            self.name, piece = told["log"], base64.b64decode(told["data"])
            self.data += piece
            self.at = told["at"] + len(piece)

    def records(self):
        return [json.loads(line) for line in self.data.split(b"\n")[:-1]]


def send(text, attachments=()):
    return {"type": "send", "text": text, "delivery": "queue", "attachments": list(attachments)}


def carry(link, node, name, command):
    answer = link.nod(node, {"command": {"id": name, "_1": command, "keep": []}})
    return (answer.get("command") or {}).get("_0", answer)


def said(records, text):
    return [r for r in records if r["type"] == "userMessage" and r["text"] == text]


def node_named(title):
    for line in cli("status", project).splitlines():
        if line.strip().endswith(title):
            return line.split()[0]
    return None


daemon = start_daemon()
node = None
try:
    link = Link()
    listed = link.hello.get("capabilities") or []
    check("the host says that it can run Nod and its chat",
          {"nod.v1", "nodChat.v1"} <= set(listed), listed)

    create = ("node", "create", project, "--title", "NodThere", "--type", "goal",
              "--goal", "Reply DONE when told to", "--backend", "nod")
    refused = cli(*create)
    check("before the Mac said so, a Nod loop is refused", "is not enabled" in refused, refused)
    check("and so is a question about one",
          "not enabled" in json.dumps(link.nod(str(uuid.uuid4()), {"card": {}})))

    answer = link.settings(rules)
    check("the Mac's rules are taken", answer.get("error") is None, answer)
    link.ask({"openProject": {"path": project}})
    created = cli(*create)
    node = node_named("NodThere")
    check("a Nod loop can be made now", node is not None, created)
    if not node:
        raise SystemExit(1)

    log = Log(node)
    records = until(lambda: (r := log.read(link)) and r[-1]["type"] == "turnEnded" and r, 180) or []
    check("its first turn arrives", bool(records), log.records())
    with open(f"{support}/nod/{node}/argv.json") as out:
        argv = json.loads(out.readline())
    check("it was started with GitHub Copilot", argv[argv.index("--engine") + 1] == "copilot", argv)

    once = str(uuid.uuid4()).upper()
    check("a message is carried out", carry(link, node, once, send("first")) == {"done": {}})
    check("the same one again is not", carry(link, node, once, send("first")) == {"done": {}})

    daemon.send_signal(signal.SIGKILL)
    daemon.wait()
    daemon = start_daemon()
    link = Link()
    check("nor after the daemon was killed", carry(link, node, once, send("first")) == {"done": {}})
    later = str(uuid.uuid4()).upper()
    carry(link, node, later, send("second"))
    records = until(lambda: (r := log.read(link)) and said(r, "second")
                    and r[-1]["type"] == "turnEnded" and r, 60) or log.records()
    check("each message is there once",
          [len(said(records, text)) for text in ("first", "second")] == [1, 1], records)
    check("the log goes on where it was, with nothing lost or doubled",
          [r["seq"] for r in records] == list(range(1, len(records) + 1)),
          [r["seq"] for r in records])

    content = os.urandom(700_000)
    name, pieces = str(uuid.uuid4()).upper(), [content[:512 * 1024], content[512 * 1024:]]
    at, told = 0, {}
    for index, piece in enumerate(pieces):
        told = link.nod(node, {"file": {"id": name, "name": "../../picture.png", "at": at,
                                        "data": base64.b64encode(piece).decode(),
                                        "isLast": index == len(pieces) - 1}})
        at += len(piece)
    path = (told.get("file") or {}).get("path") or ""
    check("a file arrives whole", os.path.exists(path) and open(path, "rb").read() == content, told)
    check("in the loop's own folder", path.startswith(f"{support}/nod/{node}/attachments/"), path)

    carry(link, node, str(uuid.uuid4()).upper(), send("please ASK"))
    card = until(lambda: (c := link.nod(node, {"card": {}}).get("card", {}).get("_0", {}))
                 and "swift package resolve" in json.dumps(c) and c, 30)
    check("the card says what it asks", bool(card), link.nod(node, {"card": {}}))

    link.settings(None)
    check("Nod turned off on the Mac is off here",
          "not enabled" in json.dumps(link.nod(node, {"card": {}})))
finally:
    if node:
        cli("node", "delete", project, node)
    daemon.terminate()
    daemon.wait(timeout=20)
    if node:
        subprocess.run([f"{support}/bin/zmx", "kill", f"graphcode-{node}", "--force"], env=env,
                       capture_output=True)

print(f"{'FAILED' if failures else 'OK'}: {len(failures)} failed")
if failures:
    for name in ("daemon.out", "s/graphcoded.log"):
        if os.path.exists(f"{root}/{name}"):
            print(f"--- {name}\n" + open(f"{root}/{name}").read()[-6000:])
else:
    shutil.rmtree(root, ignore_errors=True)
sys.exit(1 if failures else 0)
