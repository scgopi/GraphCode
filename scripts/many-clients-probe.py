#!/usr/bin/env python3
"""Runs a real graphcoded with many quiet clients beside the one that asks.

A quiet client must not cost the others their answer, one too many must be told so, and
every thread and place must come back when the clients leave.

usage: many-clients-probe.py <graphcoded> <graphcode>
"""
import collections
import json
import os
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import time

daemon_binary, client_binary = map(os.path.abspath, sys.argv[1:3])
PLACES = 128
FLOOD = 300
failures = 0


def check(name, passed, detail=""):
    global failures
    failures += 0 if passed else 1
    print(f"many-clients: {'ok  ' if passed else 'FAIL'} {name}{' - ' + detail if detail else ''}", flush=True)


def threads(process):
    if os.path.isdir("/proc/self/task"):
        return len(os.listdir(f"/proc/{process.pid}/task"))
    return len(subprocess.run(["ps", "-M", "-p", str(process.pid)], capture_output=True, text=True).stdout.splitlines()) - 1


def processor_seconds(process):
    text = subprocess.run(["ps", "-o", "time=", "-p", str(process.pid)], capture_output=True, text=True).stdout.strip()
    seconds = 0.0
    for part in text.replace("-", ":").split(":"):
        seconds = seconds * 60 + float(part)
    return seconds


def settles(value, wanted, seconds=10):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if wanted(value()):
            return True
        time.sleep(0.1)
    return False


def whole_answer(client):
    """The length and the text can arrive apart."""
    answer = b""
    while len(answer) < 4 or len(answer) < 4 + struct.unpack(">I", answer[:4])[0]:
        part = client.recv(4096)
        if not part:
            raise EOFError(f"closed after {len(answer)} bytes")
        answer += part
    return answer


def refusal(path):
    """What one more client meets."""
    try:
        with socket.socket(socket.AF_UNIX) as extra:
            extra.settimeout(2)
            extra.connect(path)
            return "refused" if b"128 clients" in whole_answer(extra) else "another answer"
    except socket.timeout:
        return "silent"
    except EOFError as error:
        return str(error)
    except OSError as error:
        return f"{type(error).__name__} {error.errno}"


def run(serves_hosts):
    print(f"many-clients: remote daemons {'on' if serves_hosts else 'off'}")
    root = tempfile.mkdtemp(prefix="gcm", dir="/tmp")
    support = os.path.join(root, ".graphcode")
    project = os.path.join(root, "proj")
    os.makedirs(support)
    os.makedirs(project)
    if serves_hosts:
        open(os.path.join(support, "remote-daemons.on"), "w").close()
    path = os.path.join(support, "graphcoded.sock")
    environment = dict(
        os.environ, HOME=root, CFFIXED_USER_HOME=root, GRAPHCODE_SUPPORT_DIR=support,
        ZMX_DIR=os.path.join(root, "z"))
    environment.pop("ZMX_SESSION", None)
    # What launchd gives it.
    daemon = subprocess.Popen(
        ["/bin/sh", "-c", 'ulimit -n 256; exec "$0"', daemon_binary], env=environment, cwd=root,
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    clients = []
    message = b'{"listRecentProjects":{}}'

    def connect():
        client = socket.socket(socket.AF_UNIX)
        client.settimeout(5)
        client.connect(path)
        client.sendall(struct.pack(">I", len(message)) + message)
        clients.append(client)
        return client

    def fill(count):
        while len(clients) < count:
            connect()
            time.sleep(0.01)
        time.sleep(0.5)

    def take_the_last_place():
        """The client before may have left a moment ago, with its place not yet free again."""
        end = time.monotonic() + 10
        while time.monotonic() < end:
            last = connect()
            try:
                if b"128 clients" not in whole_answer(last):
                    return True
            except (OSError, EOFError):
                pass
            clients.pop().close()
            time.sleep(0.1)
        return False

    def status():
        began = time.monotonic()
        answer = subprocess.run(
            [client_binary, "status", project], env=environment, capture_output=True, text=True, timeout=60)
        return answer, time.monotonic() - began

    def leave():
        for client in clients:
            client.close()
        clients.clear()

    try:
        check("the daemon listens", settles(lambda: os.path.exists(path), bool, 20))
        time.sleep(1)
        status()
        before = threads(daemon)
        fill(PLACES - 1)
        answer, took = status()
        check(f"{PLACES - 1} quiet clients leave the others their answer", answer.returncode == 0 and took < 5,
              f"{took:.2f} s, exit {answer.returncode} {answer.stderr.strip()[:120]}")
        check("a quiet client costs few threads", threads(daemon) <= before + 2 * PLACES + 8, str(threads(daemon)))

        check("the last place is taken", take_the_last_place())
        answer, took = status()
        check("one too many is told so", answer.returncode != 0 and "128 clients" in answer.stderr and took < 5,
              f"{took:.2f} s, exit {answer.returncode} {answer.stderr.strip()[:160]}")
        answers = collections.Counter()
        for _ in range(FLOOD):
            answers[refusal(path)] += 1
            if answers["silent"] == 3:
                break
        check("a flood is refused and not a crash", answers["refused"] == FLOOD and daemon.poll() is None,
              f"{answers['refused']} of {FLOOD}, all answers {dict(answers)}")
        spent = processor_seconds(daemon)
        time.sleep(2)
        check("a full daemon rests", processor_seconds(daemon) - spent < 0.5)

        leave()
        check("the threads end with their clients", settles(lambda: threads(daemon), lambda now: now <= before + 8),
              f"{threads(daemon)}, {before} before")
        answer, took = status()
        check("the places are free again", answer.returncode == 0 and took < 5, f"{took:.2f} s")

        fill(100)
        daemon.terminate()
        try:
            daemon.wait(10)
            check("the daemon stops with its clients connected", True)
        except subprocess.TimeoutExpired:
            check("the daemon stops with its clients connected", False)
    finally:
        leave()
        if daemon.poll() is None:
            daemon.kill()
            daemon.wait()
        shutil.rmtree(root, ignore_errors=True)


for serves_hosts in (False, True):
    run(serves_hosts)
sys.exit(1 if failures else 0)
