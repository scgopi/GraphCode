#!/usr/bin/env python3
"""Sends many messages at once with the real command line, to a real graphcoded.

A message whose sender was told that it went through must be in the project's files. The
command line hangs up at the first change it hears of, also one that somebody else made,
so with many senders some have gone before the daemon reads their message.

And who is refused must be told so, also when somebody else's change comes first. That is
checked for the command line and for the Python one that loops on a host use.

A post that is on the board ends with 0, also when a loop that watches is not live, and what a
host may have done all the same ends with 75.

usage: accepted-messages-probe.py <graphcoded> <graphcode>
"""
import concurrent.futures
import json
import os
import pwd
import re
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import textwrap
import threading
import time
import uuid

daemon_binary, cli_binary = (os.path.abspath(path) for path in sys.argv[1:3])
AT_ONCE = 60
# A room keeps 200 notices and 200 letters, so every round has a project of its own.
ROUNDS = 10
failures = 0


def write_shim(path):
    """The Python command line, out of the Swift file that carries it."""
    source = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "GraphcodeKit",
                          "Sources", "Sessions", "RemoteGraphAccess.swift")
    with open(source, encoding="utf-8") as file:
        text = file.read()
    text = text[text.index("cliShimSource"):]
    text = text[text.index('#"""\n') + 5:]
    with open(path, "w", encoding="utf-8") as file:
        file.write(textwrap.dedent(text[:text.index('\n    """#')]))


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
        return self.run([cli_binary], *arguments)

    def run(self, program, *arguments, support=None, loop=None, errors=subprocess.STDOUT):
        environment = dict(self.environment, GRAPHCODE_SUPPORT_DIR=support or self.support)
        if loop:
            environment["ZMX_SESSION"] = "graphcode-" + loop
        try:
            return subprocess.run(
                [*program, *arguments], env=environment, timeout=60,
                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=errors,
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

    def make_loop(self, project, *kind):
        os.makedirs(project)
        kind = kind or ("--type", "turn", "--check", "none", "--prompt", "hello")
        made = self.cli("node", "create", project, "--title", "Target", *kind)
        found = re.search(r"[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}",
                          self.cli("status", project).stdout)
        return (found.group(), "") if found else (None, made.stdout[-300:])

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
            loop, trouble = world.make_loop(project)
            if not loop:
                check(f"{label}: a loop to write to", False, trouble)
                return
            targets.append((project, loop))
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


class SomebodyFirst:
    """Between one client and the daemon: before a command of the client goes on, somebody
    else's change is made, and the client has its graph."""

    def __init__(self, world, change):
        self.world, self.change = world, change
        self.support = os.path.join(world.root, "between")
        os.makedirs(self.support, exist_ok=True)
        path = os.path.join(self.support, "graphcoded.sock")
        if os.path.exists(path):
            os.unlink(path)
        self.listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.listener.bind(path)
        self.listener.listen(1)
        self.graphs = 0
        self.came = threading.Condition()
        threading.Thread(target=self.serve, daemon=True).start()

    @staticmethod
    def frame(source):
        def exactly(count):
            data = b""
            while len(data) < count:
                more = source.recv(count - len(data))
                if not more:
                    raise EOFError
                data += more
            return data
        head = exactly(4)
        return head + exactly(struct.unpack(">I", head)[0])

    def serve(self):
        client, _ = self.listener.accept()
        daemon = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        daemon.connect(os.path.join(self.world.support, "graphcoded.sock"))
        threading.Thread(target=self.answers, args=(daemon, client), daemon=True).start()
        try:
            while True:
                command = self.frame(client)
                if "graphCommand" in json.loads(command[4:]):
                    before = self.graphs
                    self.change()
                    with self.came:
                        self.came.wait_for(lambda: self.graphs > before, 10)
                daemon.sendall(command)
        except (EOFError, OSError):
            daemon.close()

    def answers(self, daemon, client):
        try:
            while True:
                event = self.frame(daemon)
                client.sendall(event)
                if "graphChanged" in json.loads(event[4:]):
                    with self.came:
                        self.graphs += 1
                        self.came.notify_all()
        except (EOFError, OSError):
            client.close()


class HostGone(SomebodyFirst):
    """Passes on the open, and answers what comes after it as a daemon whose host fell silent."""

    def __init__(self, world, refusal):
        self.refusal = refusal
        super().__init__(world, None)

    def serve(self):
        client, _ = self.listener.accept()
        daemon = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        daemon.connect(os.path.join(self.world.support, "graphcoded.sock"))
        threading.Thread(target=self.answers, args=(daemon, client), daemon=True).start()
        try:
            while True:
                command = self.frame(client)
                asked = json.loads(command[4:])
                if "openProject" in asked or "replyID" not in asked:
                    daemon.sendall(command)
                    continue
                reply = json.dumps({"reply": {"id": asked["replyID"], "_1": {
                    "refused": self.refusal}}}).encode()
                client.sendall(struct.pack(">I", len(reply)) + reply)
        except (EOFError, OSError):
            daemon.close()


def end_with_the_right_code(flag):
    label = f"flag {'on' if flag else 'off'}"
    world = World(flag)
    try:
        if not world.is_up():
            check(f"{label}: the daemon starts", False)
            return
        shim = os.path.join(world.root, "graphcode.py")
        write_shim(shim)
        clients = {"command line": [cli_binary], "Python one": [sys.executable, shim]}
        project = os.path.join(world.root, "watched")
        loop, trouble = world.make_loop(project, "--type", "goal", "--goal", "done")
        if not loop:
            check(f"{label}: a loop that watches", False, trouble)
            return
        ready = [world.run([cli_binary], "mail", "watch", project, loop=loop),
                 world.run([cli_binary], "node", "done", project, loop, "over", loop=loop)]
        check(f"{label}: a loop watches and is over", not any(one.returncode for one in ready),
              " ".join(one.stdout.strip()[-120:] for one in ready))
        said = {}
        for name, program in clients.items():
            mark = f"watched-{name}-end".replace(" ", "-")
            answer = world.run(program, "mail", "post", project, mark, errors=subprocess.PIPE)
            kept = world.cli("mail", "list", project, "--json").stdout.count(mark)
            check(f"{label}: {name}: a post is posted though a loop that watches is not live",
                  answer.returncode == 0 and kept == 1 and answer.stdout.startswith("posted #"),
                  f"exit {answer.returncode}, there {kept} times: {answer.stdout.strip()}")
            check(f"{label}: {name}: who was not reached is said beside the answer",
                  "Target" in answer.stderr, answer.stderr.strip()[-200:])
            said[name] = answer.stderr
            for refusal, code in (({"_0": "box fell silent", "isUnknown": True}, 75),
                                  ({"_0": "no such loop"}, 1)):
                for verb in (("node", "memo", project, loop, "x"), ("mail", "list", project)):
                    between = HostGone(world, refusal)
                    answer = world.run(program, *verb, support=between.support)
                    check(f"{label}: {name}: {' '.join(verb[:2])} ends with {code} after "
                          f"'{refusal['_0']}'",
                          answer.returncode == code and refusal["_0"] in answer.stdout,
                          f"exit {answer.returncode}: {answer.stdout.strip()[-160:]}")
        check(f"{label}: both say it in the same words", len(set(said.values())) == 1, str(said))
    finally:
        world.close()


def refuse_some(flag):
    label = f"flag {'on' if flag else 'off'}"
    world = World(flag)
    try:
        if not world.is_up():
            check(f"{label}: the daemon starts", False)
            return
        shim = os.path.join(world.root, "graphcode.py")
        write_shim(shim)
        clients = {"command line": [cli_binary], "Python one": [sys.executable, shim]}
        for name, program in clients.items():
            project = os.path.join(world.root, name.replace(" ", "-"))
            loop, trouble = world.make_loop(project)
            if not loop:
                check(f"{label}: a loop to write to", False, trouble)
                return
            missing = str(uuid.uuid4()).upper()
            for verb in (("node", "send", project, missing, "nobody"),
                         ("node", "memo", project, missing, "nobody"),
                         ("mail", "post", project, "--topic", "x" * 200, "too long a topic")):
                mark = f"valid-{name}-{verb[1]}-end".replace(" ", "-")
                between = SomebodyFirst(world, lambda: world.cli("mail", "post", project, mark))
                answer = world.run(program, *verb, support=between.support)
                kept = world.cli("mail", "list", project, "--json").stdout.count(mark)
                check(f"{label}: {name}: {' '.join(verb[:2])} hears its own answer after "
                      "somebody's change", answer.returncode == 1 and kept == 1,
                      f"exit {answer.returncode}, the change is there {kept} times: "
                      + answer.stdout.strip()[-160:])

            calls, wrong, unknown, marks = {}, [], [], []
            with concurrent.futures.ThreadPoolExecutor(AT_ONCE) as pool:
                for number in range(AT_ONCE * 2):
                    mark = f"beside-{number}-end"
                    if number % 2:
                        call = pool.submit(world.run, program, "node", "send", project,
                                           missing, mark)
                    else:
                        call = pool.submit(world.run, program, "mail", "post", project, mark)
                    calls[call] = (mark, bool(number % 2))
                for call in concurrent.futures.as_completed(calls):
                    mark, is_refused = calls[call]
                    answer = call.result()
                    if answer.returncode == 75:
                        unknown.append(mark)
                    elif (answer.returncode == 0) == is_refused:
                        wrong.append(f"{mark}: exit {answer.returncode}, "
                                     + answer.stdout.strip()[-160:])
                    elif not is_refused:
                        marks.append(mark)
            check(f"{label}: {name}: of {AT_ONCE} refused and {AT_ONCE} valid ones at once, "
                  "each hears its own answer", not wrong and len(unknown) <= 6,
                  f"{len(wrong)} wrong, {len(unknown)} unknown"
                  + "".join(f"\n    {one}" for one in wrong[:5]))
            room = world.cli("mail", "list", project, "--json").stdout
            counts = [room.count(mark) for mark in marks]
            check(f"{label}: {name}: every accepted post is there once",
                  bool(marks) and set(counts) == {1}, f"{len(marks)} accepted, {set(counts)}")
    finally:
        world.close()


for flag in (False, True):
    send_many(flag)
    refuse_some(flag)
    end_with_the_right_code(flag)
print("accepted: " + ("PASS" if not failures else f"{failures} FAILED"))
sys.exit(1 if failures else 0)
