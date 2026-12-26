#!/usr/bin/env python3
"""Kills a relay's sender and receiver with SIGKILL at every step and checks what arrived.

Each run sends six messages between two processes, kills one of them at one named point,
starts it again, and lets both finish. Then:

  - every message the sender was told is saved arrived, in order
  - every message is in the receiving Mailroom at most once
  - every message was typed once, except one the receiver had typed and not yet saved as
    typed when it died: the file it restarts from still lists that one, so it is typed
    again. Those are counted.
  - nothing is left waiting on either side

Usage: relay_crash.py <relay-crash binary> [random runs per kind, default 10]
Exit 0 when every run passes.
"""

import glob
import json
import os
import random
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time

import throwaway

BINARY = os.path.abspath(sys.argv[1])
RANDOM_RUNS = int(sys.argv[2]) if len(sys.argv) > 2 else 10
COUNT = 6
SENDER = ["s.saving", "s.saved", "s.sending", "s.sent", "s.answered", "s.settling", "s.settled"]
RECEIVER = ["r.received", "r.applying", "r.saving", "r.saved", "r.recorded", "r.answered"]
TYPING = ["r.typing", "r.typed"]
KINDS = ["send", "followUp", "post", "broadcast", "inner"]
repeated = {}


class Side:
    def __init__(self, role, directory, sock, env, kill_at=None):
        self.role, self.directory, self.sock, self.env = role, directory, sock, env
        self.kills = 0
        self.start(kill_at)

    def start(self, kill_at=None):
        env = dict(self.env)
        if kill_at:
            env["KILL_AT"] = kill_at
        throwaway.require(env)
        self.process = subprocess.Popen(
            [BINARY, self.role, self.directory, self.sock, str(COUNT)], env=env,
            stdout=subprocess.DEVNULL, stderr=open(f"{self.directory}/err.log", "a"))

    def revive(self):
        """Starts it again if it was killed. Returns its exit code if it ended by itself."""
        code = self.process.poll()
        if code == -signal.SIGKILL:
            self.kills += 1
            self.start()
            return None
        return code

    def end(self):
        if self.process.poll() is None:
            self.process.kill()
        self.process.wait()


def lines(directory, name):
    try:
        with open(f"{directory}/{name}") as file:
            return file.read().splitlines()
    except FileNotFoundError:
        return []


def numbers(texts):
    return [int(match.group(1)) for text in texts for match in [re.search(r"message-(\d+)\.", text)]
            if match]


def first_seen(values):
    return list(dict.fromkeys(values))


def graph_file(directory):
    files = [name for name in glob.glob(f"{directory}/projects/*.json")
             if not name.endswith(".mailroom.json")]
    with open(files[0]) as file:
        return json.load(file)


def run(kind, point, nth, seed=None):
    root = tempfile.mkdtemp(prefix="rc", dir="/tmp")  # short: sun_path is 104 bytes
    sides = [f"{root}/a", f"{root}/b"]
    for side in sides:
        os.makedirs(f"{side}/home")
        open(f"{side}/remote-daemons.on", "w").close()
    envs = [dict(os.environ, KIND=kind, GRAPHCODE_SUPPORT_DIR=side, HOME=f"{side}/home",
                 ZMX_DIR=f"{side}/zmx") for side in sides]
    at = f"{point}:{nth}" if point != "random" else None
    receiver = Side("receiver", sides[1], f"{root}/s", envs[1],
                    at if at and point.startswith("r.") else None)
    sender = Side("sender", sides[0], f"{root}/s", envs[0],
                  at if at and point.startswith("s.") else None)
    chance = random.Random(seed)
    strikes = [time.monotonic() + chance.uniform(0.01, 0.5) for _ in range(6)] if not at else []
    problems = []
    deadline = time.monotonic() + 60
    try:
        while True:
            for strike in [moment for moment in strikes if moment <= time.monotonic()]:
                strikes.remove(strike)
                side = chance.choice([sender, receiver])
                if side.process.poll() is None:
                    side.process.kill()
                    side.process.wait()
            receiver_code, sender_code = receiver.revive(), sender.revive()
            if receiver_code is not None:
                problems.append(f"receiver ended with {receiver_code}")
                break
            if sender_code is not None:
                if sender_code != 0:
                    problems.append(f"sender ended with {sender_code}")
                break
            if time.monotonic() > deadline:
                problems.append("did not finish in 60 s")
                break
            time.sleep(0.005)
        # Typing goes on after the answer, and a kill there comes after the sender is done.
        quiet_since, size = time.monotonic(), -1
        while time.monotonic() - quiet_since < 0.6 and time.monotonic() < deadline:
            if receiver.revive() is not None:
                problems.append("receiver ended")
                break
            now = len(lines(sides[1], "typed.log"))
            if now != size:
                quiet_since, size = time.monotonic(), now
            time.sleep(0.02)
        kills = sender.kills + receiver.kills
        if at and kills != 1:
            problems.append(f"killed {kills} times, not once: the point was not reached")
        problems += check(sides, kind, point)
    finally:
        sender.end()
        receiver.end()
    if problems:
        print(f"FAIL {kind} {point}:{nth} seed={seed} {root}", flush=True)
        for problem in problems:
            print(f"     {problem}", flush=True)
    else:
        shutil.rmtree(root)
    return not problems, sender.kills + receiver.kills


def check(sides, kind, point):
    problems = []
    accepted = [int(line) for line in lines(sides[0], "accepted.log")]
    attempted = [int(line) for line in lines(sides[0], "attempted.log")]
    if attempted != list(range(1, COUNT + 1)):
        problems.append(f"attempted {attempted}")
    if lines(sides[0], "refused.log"):
        problems.append(f"refused: {lines(sides[0], 'refused.log')}")

    rooms = glob.glob(f"{sides[1]}/projects/*.mailroom.json")
    posts = json.load(open(rooms[0])) if rooms else []
    posted = numbers([post["body"] for post in posts])
    if len(set(posted)) != len(posted):
        problems.append(f"in the Mailroom twice: {posted}")

    typed = lines(sides[1], "typed.log")
    for loop in {"send": "1", "followUp": "1", "inner": "2", "broadcast": "1", "post": ""}[kind]:
        arrived = numbers([line for line in typed if line.startswith(loop + " ")])
        done, owed = set(), set()
        for line in typed:
            number = numbers([line])[0]
            if line.startswith("restart "):
                owed.add(number)
            elif line.startswith(loop + " "):
                if number in done and number not in owed:
                    problems.append(f"typed twice: {number} in {typed}")
                if number in done:
                    repeated[point] = repeated.get(point, 0) + 1
                done.add(number)
                owed.discard(number)
        problems += arrival(accepted, attempted, arrived)
    if kind in ("post", "send", "broadcast"):
        problems += [f"Mailroom: {problem}" for problem in arrival(accepted, attempted, posted)]

    mail = graph_file(sides[1]).get("savedMail") or {}
    if mail.get("followUps") or mail.get("sends"):
        problems.append(f"still waiting at the receiver: {mail}")
    for name in glob.glob(f"{sides[0]}/relay/outbox-*"):
        if ".damaged-" in name:
            problems.append(f"damaged: {name}")
    return problems


def arrival(accepted, attempted, arrived):
    problems = []
    seen = first_seen(arrived)
    if seen != sorted(seen):
        problems.append(f"out of order: {arrived}")
    if missing := set(accepted) - set(seen):
        problems.append(f"lost: {sorted(missing)}")
    if unknown := set(seen) - set(attempted):
        problems.append(f"never sent: {sorted(unknown)}")
    return problems


passed = failed = kills = 0
started = time.monotonic()
for kind in KINDS:
    points = SENDER + RECEIVER + ([] if kind == "post" else TYPING)
    cases = [(point, nth, None) for point in points for nth in (1, 2, 4)]
    cases += [("random", index, f"{kind}-{index}") for index in range(RANDOM_RUNS)]
    before = passed, failed
    for point, nth, seed in cases:
        ok, count = run(kind, point, nth, seed)
        passed, failed, kills = passed + ok, failed + (not ok), kills + count
    print(f"{kind}: {passed - before[0]} passed, {failed - before[1]} failed", flush=True)
print(f"typed again after a kill in the known gap: {repeated}")
print(f"{passed} passed, {failed} failed, {kills} SIGKILLs, {time.monotonic() - started:.0f} s")
sys.exit(1 if failed else 0)
