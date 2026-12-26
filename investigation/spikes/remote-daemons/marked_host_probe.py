#!/usr/bin/env python3
"""Whether a real graphcoded starts a loop's session when zmx is only on the PATH: on a host
marked as having its own daemon with the remoteDaemons flag off, and on an unmarked machine
with the flag off, where it never looked there and must not start to.

The agent is a script in a throwaway HOME, and zmx is private to the run.

Usage: marked_host_probe.py <dir with graphcoded and graphcode> [zmx binary]
"""

import os
import shutil
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "relay-crash"))
import throwaway  # noqa: E402

BIN = os.path.abspath(sys.argv[1])
ZMX = sys.argv[2] if len(sys.argv) > 2 else os.path.expanduser("~/.graphcode/bin/zmx")
failures = 0


def sessions(marked):
    """Creates one loop and returns the sessions zmx has some seconds later."""
    root = os.path.realpath(tempfile.mkdtemp(prefix="gm", dir="/tmp"))
    support, project, home, tools = (f"{root}/{name}" for name in ("s", "proj", "home", "tools"))
    for directory in (support, project, home, tools, f"{root}/zmx"):
        os.makedirs(directory)
    shutil.copy(ZMX, f"{tools}/zmx")
    with open(f"{tools}/claude", "w") as file:
        file.write("#!/bin/sh\nexec sleep 600\n")
    os.chmod(f"{tools}/claude", 0o755)
    with open(f"{home}/.zshrc", "w") as file:
        file.write(f'export PATH="{tools}:$PATH"\n')
    if marked:
        open(f"{support}/host-daemon.on", "w").close()
    env = {k: v for k, v in os.environ.items()
           if not k.startswith(("ZMX", "GRAPHCODE", "CLAUDE", "ZDOTDIR"))}
    env.update(GRAPHCODE_SUPPORT_DIR=support, ZMX_DIR=f"{root}/zmx", HOME=home,
               PATH="/usr/bin:/bin:/usr/sbin:/sbin")
    throwaway.require(env)

    def run(*command):
        done = subprocess.run(command, env=env, cwd=root, capture_output=True, text=True, timeout=30)
        return done.stdout + done.stderr

    listing = ""
    with open(f"{root}/daemon.log", "w") as log:
        daemon = subprocess.Popen(
            [f"{BIN}/graphcoded"], env=env, cwd=root, stdout=log, stderr=subprocess.STDOUT)
    try:
        for _ in range(200):
            if os.path.exists(f"{support}/graphcoded.sock"):
                break
            time.sleep(0.1)
        created = run(f"{BIN}/graphcode", "node", "create", project, "--title", "Probe",
                      "--type", "goal", "--goal", "nothing")
        if "Probe" not in created:
            sys.exit(f"the loop was not created: {created}")
        for _ in range(40 if marked else 16):
            listing = run(f"{tools}/zmx", "ls")
            if "graphcode-" in listing:
                break
            time.sleep(0.5)
    finally:
        daemon.kill()
        daemon.wait()
        for word in listing.replace("=", " ").replace("\t", " ").split():
            if word.startswith("graphcode-"):
                run(f"{tools}/zmx", "kill", word)
        shutil.rmtree(root, ignore_errors=True)
    return [line for line in listing.splitlines() if "graphcode-" in line]


for name, marked, expected in (("a marked host", True, 1), ("an unmarked machine", False, 0)):
    found = sessions(marked)
    good = len(found) == expected
    failures += not good
    print(("PASS " if good else "FAIL ") + f"{name}, flag off: {len(found)} of {expected} sessions")
sys.exit(bool(failures))
