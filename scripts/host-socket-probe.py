#!/usr/bin/env python3
"""Runs a real graphcoded and takes its socket path away, the way a released Mac does.

On a host marked as having its own daemon (`host-daemon.on` in the support directory),
the path must come back without dropping a connection. Without the mark nothing changes.

usage: host-socket-probe.py <graphcoded>
"""
import json
import os
import pwd
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import time

daemon_binary = os.path.abspath(sys.argv[1])
failures = 0


def check(name, passed, detail=""):
    global failures
    failures += 0 if passed else 1
    print(f"host-socket: {'ok  ' if passed else 'FAIL'} {name}{' - ' + detail if detail else ''}")


def request(connection):
    message = b'{"listRecentProjects":{}}'
    connection.sendall(struct.pack(">I", len(message)) + message)
    header = b""
    while len(header) < 4:
        part = connection.recv(4 - len(header))
        if not part:
            raise ConnectionError("closed")
        header += part
    left = struct.unpack(">I", header)[0]
    body = b""
    while len(body) < left:
        part = connection.recv(left - len(body))
        if not part:
            raise ConnectionError("closed")
        body += part
    return json.loads(body)


def dial(path):
    connection = socket.socket(socket.AF_UNIX)
    connection.settimeout(5)
    connection.connect(path)
    return connection


def answers(path):
    try:
        with dial(path) as connection:
            return "recentProjectsListed" in request(connection)
    except (OSError, ConnectionError, ValueError):
        return False


def until(condition, seconds):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if condition():
            return True
        time.sleep(0.2)
    return condition()


class Host:
    def __init__(self, marked, flag):
        self.root = tempfile.mkdtemp(prefix="gchsp.", dir="/tmp")
        self.support = os.path.join(self.root, "s")
        os.makedirs(self.support)
        self.path = os.path.join(self.support, "graphcoded.sock")
        if marked:
            with open(os.path.join(self.support, "host-daemon.on"), "w") as mark:
                mark.write('{"version":1}\n')
        if flag:
            open(os.path.join(self.support, "remote-daemons.on"), "w").close()
        self.process = None

    def environment(self):
        # On macOS HOME alone does not keep a daemon out of the real ~/.graphcode.
        zmx = os.path.join(self.root, "z")
        home = os.path.realpath(pwd.getpwuid(os.getuid()).pw_dir)
        for path in (self.support, zmx):
            if not os.path.isabs(path) or os.path.realpath(path).startswith(home + os.sep):
                sys.exit("host-socket: refusing to run outside a throwaway directory")
        return {
            "HOME": self.root,
            "PATH": "/usr/bin:/bin",
            "GRAPHCODE_SUPPORT_DIR": self.support,
            "ZMX_DIR": zmx,
        }

    def start(self):
        self.output = open(os.path.join(self.root, "out"), "ab")
        self.process = subprocess.Popen(
            [daemon_binary], env=self.environment(), stdout=self.output, stderr=self.output)

    def stop(self):
        if self.process and self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.wait(20)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait()

    def refuses_a_second(self):
        if self.process.poll() is not None:
            return False
        try:
            second = subprocess.run(
                [daemon_binary], timeout=10, capture_output=True,
                env=self.environment())
        except subprocess.TimeoutExpired:
            return False
        return second.returncode == 1

    def close(self):
        self.stop()
        shutil.rmtree(self.root, ignore_errors=True)

    def foreign(self):
        """A listener that is not a graphcoded, as a Mac's `ssh -R` leaves one."""
        beside = self.path + ".x"
        listener = socket.socket(socket.AF_UNIX)
        listener.bind(beside)
        listener.listen(4)
        os.replace(beside, self.path)
        return listener

    def log(self):
        try:
            with open(os.path.join(self.support, "graphcoded.log")) as log:
                return log.read()
        except OSError:
            return ""


def marked_host(flag):
    label = f"marked, flag {'on' if flag else 'off'}"
    host = Host(marked=True, flag=flag)
    try:
        forward = host.foreign()
        host.start()
        check(f"{label}: starts while a forward holds the path", until(lambda: answers(host.path), 15))

        check(f"{label}: a second daemon is refused", host.refuses_a_second())
        check(f"{label}: and the first still answers", answers(host.path))

        kept = None
        try:
            kept = dial(host.path)
            request(kept)
            os.unlink(host.path)
        except (OSError, ConnectionError):
            pass
        check(f"{label}: comes back after the path is removed", until(lambda: answers(host.path), 20))
        taken = host.foreign()
        check(f"{label}: comes back after the path is replaced", until(lambda: answers(host.path), 40))
        try:
            alive = "recentProjectsListed" in request(kept)
        except (OSError, ConnectionError, AttributeError):
            alive = False
        check(f"{label}: an open connection lived through both", alive)
        check(f"{label}: each rebind is in the log", host.log().count("event=socket-rebound") == 2)

        running = host.process.poll() is None
        last = host.foreign()
        inode = os.lstat(host.path).st_ino
        host.stop()
        kept_path = os.path.exists(host.path) and os.lstat(host.path).st_ino == inode
        check(f"{label}: exit leaves a path that is not its own", running and kept_path)
        for listener in (forward, taken, last):
            listener.close()
    finally:
        host.close()


def marked_host_cleans_up():
    host = Host(marked=True, flag=True)
    try:
        host.start()
        up = until(lambda: answers(host.path), 15)
        host.stop()
        check("marked: exit removes its own path", up and not os.path.lexists(host.path))
    finally:
        host.close()


def unmarked_host():
    host = Host(marked=False, flag=True)
    try:
        forward = host.foreign()
        host.start()
        refused = until(lambda: host.process.poll() is not None, 15)
        check("unmarked, flag on: a live path refuses the start", refused and host.process.returncode == 1)
        forward.close()
    finally:
        host.close()
    for flag in (True, False):
        label = f"unmarked, flag {'on' if flag else 'off'}"
        host = Host(marked=False, flag=flag)
        try:
            host.start()
            up = until(lambda: answers(host.path), 15)
            if up:
                os.unlink(host.path)
            time.sleep(8)
            check(f"{label}: a removed path stays removed", up and not os.path.lexists(host.path))
            taken = host.foreign()
            host.stop()
            check(f"{label}: exit removes whatever is at the path", not os.path.lexists(host.path))
            taken.close()
        finally:
            host.close()


for flag in (True, False):
    marked_host(flag)
marked_host_cleans_up()
unmarked_host()
print(f"host-socket: {'PASS' if failures == 0 else str(failures) + ' FAILED'}")
sys.exit(1 if failures else 0)
