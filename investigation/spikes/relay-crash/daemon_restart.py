#!/usr/bin/env python3
"""Kills a real graphcoded while follow-ups wait for a busy loop, starts it again with no
client connected, and checks that they are typed once each, in order, when the loop is idle.

The loop's session is a shell loop in a private zmx that writes down what is typed into it.
Everything lives in a throwaway directory; the installed daemon is not touched.

Usage: daemon_restart.py <dir with graphcoded and graphcode> [zmx binary]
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

import throwaway

bin_dir = os.path.abspath(sys.argv[1])
zmx_source = sys.argv[2] if len(sys.argv) > 2 else os.path.expanduser("~/.graphcode/bin/zmx")
root = os.path.realpath(tempfile.mkdtemp(prefix="gr", dir="/tmp"))  # short: sun_path is 104 bytes
support, project, home = f"{root}/s", f"{root}/proj", f"{root}/home"
for directory in (f"{support}/bin", project, home, f"{root}/zmx"):
    os.makedirs(directory)
zmx = f"{support}/bin/zmx"
shutil.copy(zmx_source, zmx)
open(f"{support}/remote-daemons.on", "w").close()
env = {key: value for key, value in os.environ.items() if not key.startswith(("ZMX", "GRAPHCODE"))}
env.update(GRAPHCODE_SUPPORT_DIR=support, ZMX_DIR=f"{root}/zmx", HOME=home)
failures = []


def check(name, condition, detail=""):
    print(("PASS " if condition else "FAIL ") + name + ("" if condition else f": {detail}"), flush=True)
    if not condition:
        failures.append(name)


def start_daemon():
    throwaway.require(env)
    return subprocess.Popen([f"{bin_dir}/graphcoded"], env=env, cwd=root,
                            stdout=open(f"{root}/daemon.log", "a"), stderr=subprocess.STDOUT)


def run(*command):
    throwaway.require(env)
    result = subprocess.run(command, env=env, capture_output=True, text=True, timeout=60)
    return result.returncode, result.stdout + result.stderr


def cli(*args):
    return run(f"{bin_dir}/graphcode", *args)


def wait(condition, seconds):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if condition():
            return True
        time.sleep(0.1)
    return False


def typed():
    try:
        with open(f"{root}/typed") as file:
            return re.findall(r"message-\d+", file.read())
    except FileNotFoundError:
        return []


def saved_mail():
    for name in os.listdir(f"{support}/projects"):
        if name.endswith(".json") and not name.endswith(".mailroom.json"):
            with open(f"{support}/projects/{name}") as file:
                return (json.load(file).get("savedMail") or {}).get("followUps") or []
    return []


daemon = start_daemon()
session = None
try:
    check("daemon listens", wait(lambda: os.path.exists(f"{support}/graphcoded.sock"), 20))
    window = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    window.connect(f"{support}/graphcoded.sock")
    frame = json.dumps({"openProject": {"path": project}}).encode()
    window.sendall(struct.pack(">I", len(frame)) + frame)
    time.sleep(1)

    code, output = cli("node", "create", project, "--title", "Busy", "--type", "main")
    node = re.search(r"[0-9A-F]{8}(?:-[0-9A-F]{4}){3}-[0-9A-F]{12}", output)
    check("loop created", code == 0 and node, output)
    session = f"graphcode-{node.group(0)}"
    script = f'while IFS= read -r line; do printf "%s\\n" "$line" >> {root}/typed; done'
    code, output = run(zmx, "run", session, "-d", "/bin/sh", "-c", script)
    check("session started", code == 0, output)
    run(zmx, "set", session, "presence=busy")

    for number in (1, 2, 3):
        code, output = cli("node", "send", project, node.group(0), "--follow-up", f"message-{number}")
        check(f"follow-up {number} accepted", code == 0, output)
    check("all three are on the disk", len(saved_mail()) == 3, saved_mail())
    check("none typed while busy", typed() == [], typed())

    window.close()
    daemon.send_signal(signal.SIGKILL)
    daemon.wait()
    daemon = start_daemon()
    time.sleep(8)
    check("still none typed while busy, after the restart", typed() == [], typed())
    check("still on the disk", len(saved_mail()) == 3, saved_mail())
    run(zmx, "set", session, "presence=idle")
    wait(lambda: len(typed()) >= 3, 60)
    time.sleep(3)
    check("typed once each, in order", typed() == ["message-1", "message-2", "message-3"], typed())
    check("nothing left on the disk", wait(lambda: saved_mail() == [], 5), saved_mail())
finally:
    daemon.kill()
    daemon.wait()
    if session:
        run(zmx, "kill", session)
if failures:
    print(f"{len(failures)} failed; kept {root}")
    sys.exit(1)
shutil.rmtree(root)
print("all passed")
