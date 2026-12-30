#!/usr/bin/env python3
"""Runs on the host, as the host's user: python3 nod-start-inner.py PHASE EXPECT(direct|shell)"""
import base64, glob, json, os, re, shutil, signal, socket, struct, subprocess, sys, time, uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HOME = os.path.expanduser("~")
S = f"{HOME}/.graphcode"
PROJECT = f"{HOME}/proj"
SECRET = "zq7plainwordzq7"
PORT = 20000 + os.getuid()
CLI = f"{S}/bin/graphcode"
RULES = {"shell": "ask", "network": "ask", "editsInWorktree": "reviewHunks",
         "editsOutsideWorktree": "never", "messagesOtherLoops": "draftForMe", "spendCapUSD": 0}
UNIT = None


# ---- the stand-in for GitHub's model

MODEL = {"id": "gpt-5-mini", "name": "GPT-5 mini", "object": "model", "vendor": "openai", "version": "gpt-5-mini",
         "preview": False, "model_picker_enabled": True, "supported_endpoints": ["/chat/completions"],
         "policy": {"state": "enabled", "terms": ""}, "billing": {"is_premium": False, "multiplier": 0},
         "capabilities": {"type": "chat", "family": "gpt-5-mini", "object": "model_capabilities", "tokenizer": "o200k_base",
                          "limits": {"max_context_window_tokens": 128000, "max_prompt_tokens": 128000, "max_output_tokens": 16384},
                          "supports": {"streaming": True, "tool_calls": True, "parallel_tool_calls": True}}}


class Model(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a): pass

    def reply(self, data, kind="application/json", code=200):
        data = data if isinstance(data, bytes) else json.dumps(data).encode()
        self.send_response(code)
        self.send_header("content-type", kind)
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        path = self.path.split("?")[0]
        if path.endswith("/models"): return self.reply({"object": "list", "data": [MODEL]})
        if path.endswith("/user"):
            return self.reply({"login": "nobody", "id": 1, "copilot_plan": "individual", "chat_enabled": True,
                               "endpoints": {"api": f"http://127.0.0.1:{PORT}"}})
        self.reply({}, code=404)

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("content-length") or 0)) or b"{}")
        if not self.path.split("?")[0].endswith("/chat/completions"): return self.reply({}, code=404)
        users = [m for m in body["messages"] if m["role"] == "user"]
        if body.get("tools"):
            text = f"answer with {len(users)} user messages seen"
            with open(f"{HOME}/model.log", "a") as f: f.write(json.dumps([m["content"] for m in users]) + "\n")
        else: text = "ALLOW: fine"
        base = {"id": "r", "created": 1, "model": MODEL["id"], "usage": {"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2}}
        message = {"role": "assistant", "content": text}
        if not body.get("stream"):
            return self.reply({**base, "object": "chat.completion", "choices": [{"index": 0, "message": message, "finish_reason": "stop"}]})
        chunk = lambda delta, end: "data: " + json.dumps({**base, "object": "chat.completion.chunk", "choices": [{"index": 0, "delta": delta, "finish_reason": end}]}) + "\n\n"
        self.reply((chunk(message, None) + chunk({}, "stop") + "data: [DONE]\n\n").encode(), "text/event-stream")


# ---- helpers

def note(text): print("NOTE " + text, flush=True)


def check(name, good, detail=""):
    print(("PASS " if good else "FAIL ") + name + (f" - {str(detail)[:900]}" if not good and detail != "" else ""), flush=True)
    return bool(good)


def until(condition, seconds, pause=0.2):
    end = time.time() + seconds
    while time.time() < end:
        found = condition()
        if found: return found
        time.sleep(pause)
    return condition()


def run(*words, limit=90):
    try:
        done = subprocess.run(words, capture_output=True, text=True, timeout=limit, stdin=subprocess.DEVNULL)
        return done.returncode, done.stdout + done.stderr
    except subprocess.TimeoutExpired:
        return 124, "no answer"


def cli(*words): return run(CLI, *words)


class Link:
    def __init__(self):
        self.s = None
        def connected():
            s = socket.socket(socket.AF_UNIX)
            s.settimeout(90)
            try:
                s.connect(f"{S}/graphcoded.sock")
                self.s = s
                return True
            except OSError:
                s.close()
        if not until(connected, 40): raise SystemExit("FAIL the daemon's socket never answered")
        self.write({"version": 2, "kind": "hello", "supportedVersions": [2], "clientID": str(uuid.uuid4())})
        self.read()

    def write(self, message):
        data = json.dumps(message).encode()
        self.s.sendall(struct.pack(">I", len(data)) + data)

    def exactly(self, count):
        data = b""
        while len(data) < count:
            part = self.s.recv(count - len(data))
            if not part: raise ConnectionError("closed")
            data += part
        return data

    def read(self): return json.loads(self.exactly(struct.unpack(">I", self.exactly(4))[0]))

    def ask(self, command):
        name = str(uuid.uuid4()).upper()
        self.write({"version": 2, "kind": "request", "requestID": name, "command": command})
        while True:
            answer = self.read()
            if answer.get("requestID") == name: return answer

    def send(self, node, text):
        request = {"command": {"id": str(uuid.uuid4()).upper(), "keep": [],
                               "_1": {"type": "send", "text": text, "delivery": "queue", "attachments": []}}}
        answer = self.ask({"nod": {"projectPath": PROJECT, "nodeID": node, "request": request}})
        return json.dumps((answer.get("event") or {}).get("nod") or answer.get("error") or answer)


def processes():
    found = {}
    for path in glob.glob("/proc/[0-9]*"):
        try:
            if os.stat(path).st_uid != os.getuid(): continue
            words = open(f"{path}/cmdline", "rb").read().split(b"\0")[:-1]
            state, parent = open(f"{path}/stat").read().rsplit(")", 1)[1].split()[:2]
            if state != "Z": found[int(path[6:])] = (int(parent), [w.decode(errors="replace") for w in words])
        except (OSError, ValueError): pass
    return found


def nod_pid(node):
    for pid, (_, words) in processes().items():
        if words and words[0].endswith("graphcode-nod") and node in words: return pid
    return None


def above(pid):
    all_, names = processes(), []
    while pid in all_:
        pid, words = all_[pid]
        if pid in all_ and all_[pid][1]: names.append(os.path.basename(all_[pid][1][0]))
    return names


def daemon_pid():
    return next((pid for pid, (_, w) in processes().items() if w and w[0].endswith("/graphcoded")), None)


def zmx_path():
    return f"{S}/bin/zmx" if os.path.exists(f"{S}/bin/zmx") else shutil.which("zmx", path=f"{HOME}/tools:/usr/local/bin")


def zmx_sessions(node):
    return [line for line in run(zmx_path(), "ls")[1].splitlines() if node in line]


def events(node):
    try:
        with open(f"{S}/nod/{node}/events.jsonl") as f:
            return [json.loads(l) for l in f if l.endswith("\n")]
    except OSError: return []


def starts(node):
    try: return [json.loads(l) for l in open(f"{S}/nod/{node}/starts.jsonl")]
    except OSError: return []


def runtimes():
    try: return [json.loads(l) for l in open(f"{HOME}/runtime-starts")]
    except OSError: return []


def show(node):
    keep = [r for r in events(node) if r["type"] in ("sessionStarted", "turnStarted", "userMessage", "assistantText", "turnEnded", "activity", "failure", "queueChanged")]
    print("     log: " + " | ".join(f"{r['type']}:{r.get('text') or r.get('delta') or r.get('line') or r.get('message') or r.get('resumed') or ''}"[:160] for r in keep[-16:]), flush=True)
    print("     session: " + run(zmx_path(), "history", f"graphcode-{node}")[1][-1800:], flush=True)
    print("     folder: " + str(sorted(os.listdir(f"{S}/nod/{node}")) if os.path.isdir(f"{S}/nod/{node}") else "none")
          + " processes: " + str([(p, q, " ".join(w)[:140]) for p, (q, w) in sorted(processes().items())]), flush=True)
    print(f"     nod pid {nod_pid(node)}, zmx {zmx_sessions(node)}, starts {starts(node)[-3:]}", flush=True)


def said(node, text): return [i for i, r in enumerate(events(node)) if r["type"] == "userMessage" and text in r["text"]]


def answered(node, text):
    at, log = said(node, text), events(node)
    if not at: return False
    rest = log[at[-1]:]
    return any(r["type"] == "assistantText" and r["final"] for r in rest) and any(r["type"] == "turnEnded" for r in rest)


def conversations(node): return [r["conversationID"] for r in events(node) if r["type"] == "sessionStarted"]


def create(title, goal, limit=60, timed=False):
    began = time.time()
    code, out = cli("node", "create", PROJECT, "--title", title, *(["--type", "time", "--prompt", goal] if timed else ["--type", "goal", "--goal", goal]), "--backend", "nod")
    node = None
    for line in cli("status", PROJECT)[1].splitlines():
        if line.strip().endswith(title): node = line.split()[0]
    if not check(f"{title}: made", node, f"{code} {out}"): return None
    up = until(lambda: nod_pid(node) and time.time() - began, limit, 0.05)
    ready = until(lambda: any(r["type"] == "turnEnded" for r in events(node)) and time.time() - began, limit)
    note(f"{title}: process after {up and round(up, 2)} s, first turn over after {ready and round(ready, 2)} s, times {starts(node)}")
    if not check(f"{title}: it starts and answers its first task", ready): show(node)
    return node


def message(node, how, text, name, limit=60):
    before, chats = len(events(node)), conversations(node)
    began = time.time()
    if how == "link":
        told = Link().send(node, text)
        if "notRunning" in told:
            code, out = cli("node", "open", PROJECT, node)
            note(f"{name}: not running, so opened as the app does: exit {code} {out.strip()!r}")
            again = until(lambda: "done" in (x := Link().send(node, text)) and x, limit, 1)
            told = f"notRunning, after opening {again}"
    else:
        code, out = cli("node", "send", PROJECT, node, *(["--follow-up"] if how == "follow-up" else []), text)
        told = f"exit {code} {out.strip()}"
    good = until(lambda: answered(node, text), limit)
    took = time.time() - began
    time.sleep(3)
    once = len(said(node, text)) == 1
    same = conversations(node)[-1:] == chats[-1:]
    note(f"{name} ({how}): told {told[:200]!r}, answered after {round(took, 2) if good else None} s")
    if not check(f"{name}: a message ({how}) is answered, once, in the same conversation", good and once and same,
                 f"answered {bool(good)}, times said {len(said(node, text))}, conversations {conversations(node)}"): show(node)
    return good


def changes_after_first_turn(node):
    """Conversations that took the place of one in which something had been said."""
    found, last, talked = [], None, False
    for r in events(node):
        if r["type"] == "turnStarted": talked = True
        if r["type"] == "sessionStarted":
            if last and r["conversationID"] != last and talked: found.append((last, r["conversationID"]))
            last = r["conversationID"]
    return found


def seen_by_model():
    """How many of the person's messages the model got with the last request."""
    return len(json.loads(open(f"{HOME}/model.log").readlines()[-1]))


def restart_daemon(kill=False):
    old = daemon_pid()
    if kill or not UNIT: os.kill(old, signal.SIGKILL)
    else: run("systemctl", "--user", "restart", UNIT)
    new = until(lambda: (p := daemon_pid()) and p != old and p, 40)
    if not new: check("the daemon comes back", False, f"{old}")
    Link()
    return new


def secret_places():
    found = []
    for top in (HOME, "/tmp", f"/run/user/{os.getuid()}"):
        for at, _, files in os.walk(top):
            for name in files:
                path = f"{at}/{name}"
                if name in (".zshrc", "runtime-starts", "copilot-runtime", "inner.py") or not os.path.isfile(path) or os.path.getsize(path) > 30_000_000: continue
                try:
                    data = open(path, "rb").read()
                    if SECRET.encode() in data or base64.b64encode(SECRET.encode())[:-4] in data: found.append(path)
                except OSError: pass
    found += [f"process {pid} {w[:2]}" for pid, (_, w) in processes().items() if SECRET in " ".join(w)]
    if SECRET in run(zmx_path(), "ls")[1]: found.append("zmx ls")
    return found


def how_started(node, expect, name):
    chain = above(nod_pid(node))
    note(f"{name}: above Nod: {chain}")
    shells = [n for n in chain[:chain.index('graphcoded')] if n.lstrip('-') in ("zsh", "bash", "sh")] if "graphcoded" in chain else [n for n in chain if n.lstrip("-") in ("zsh", "bash", "sh")]
    check(f"{name}: started {'without a shell' if expect == 'direct' else 'through the login shell as before'}", bool(shells) == (expect == "shell"), chain)


def slow(seconds):
    if seconds is None: os.path.exists(f"{HOME}/slow") and os.remove(f"{HOME}/slow")
    else: open(f"{HOME}/slow", "w").write(str(seconds))


def hung(): return [pid for pid, (_, w) in processes().items() if w[:2] == ["sleep", "100000"]]


def prepare():
    """Puts the stand-in between Nod and GitHub, and turns Nod on as the Mac does."""
    try: socket.create_connection(("127.0.0.1", PORT), 1).close()
    except OSError:
        subprocess.Popen([sys.executable, __file__, "model"], start_new_session=True, stdin=subprocess.DEVNULL,
                         stdout=open(f"{HOME}/model.out", "a"), stderr=subprocess.STDOUT)
        until(lambda: subprocess.run(["bash", "-c", f"</dev/tcp/127.0.0.1/{PORT}"], capture_output=True).returncode == 0, 10)
    link = Link()
    answer = link.ask({"hostSettings": {"_0": {"nod": RULES}}})
    check("Nod is turned on", answer.get("error") is None, answer)
    link.ask({"openProject": {"path": PROJECT}})


def stopped_and_restarted(node, expect, name):
    pid = nod_pid(node)
    message(node, "cli", f"{name} while-it-runs", f"{name} running")
    check(f"{name}: by the same process", nod_pid(node) == pid, f"{pid} {nod_pid(node)}")
    if UNIT:
        restart_daemon()
        message(node, "link", f"{name} daemon-restarted", f"{name} after a daemon restart")
        check(f"{name}: the chat outlives a restart of the daemon", nod_pid(node) == pid, f"{pid} {nod_pid(node)}")
    restart_daemon(kill=True)
    message(node, "link", f"{name} daemon-killed", f"{name} after the daemon was killed")
    check(f"{name}: and its kill", nod_pid(node) == pid, f"{pid} {nod_pid(node)}")

    code, out = cli("node", "restart", PROJECT, node)
    new = until(lambda: (p := nod_pid(node)) and p != pid and p, 60)
    if not check(f"{name}: node restart gives a new process", new, f"exit {code} {out}"): show(node)
    message(node, "cli", f"{name} chat-restarted", f"{name} after its restart")
    check(f"{name}: the model still knows all that was said", seen_by_model() >= len([r for r in events(node) if r["type"] == "userMessage"]),
          f"{seen_by_model()}")
    if new: how_started(node, expect, f"{name} restarted")

    for how in ("cli", "link"):
        pid, was = nod_pid(node), conversations(node)[-1]
        if pid: os.kill(pid, signal.SIGKILL)
        time.sleep(3)
        kept = conversations(node)[-1] == was
        check(f"{name}: killed ({how}), still the same conversation", kept, conversations(node))
        note(f"{name}: after the chat's process was killed: pid {nod_pid(node)}, zmx {zmx_sessions(node)}")
        message(node, how, f"{name} killed-then-{how}", f"{name} whose process had ended", 90)

    run(zmx_path(), "kill", f"graphcode-{node}", "--force")
    time.sleep(2)
    note(f"{name}: after zmx kill: pid {nod_pid(node)}, zmx {zmx_sessions(node)}")
    message(node, "link", f"{name} session-killed", f"{name} whose session was killed", 90)

    code, out = cli("node", "stop", PROJECT, node)
    time.sleep(3)
    note(f"{name}: node stop: exit {code} {out.strip()!r}, pid {nod_pid(node)}, zmx {zmx_sessions(node)}")
    code, out = cli("node", "send", PROJECT, node, f"{name} stopped-then-sent")
    came = until(lambda: answered(node, f"{name} stopped-then-sent"), 30)
    note(f"{name}: a message to it after node stop: exit {code} {out.strip()!r}, answered {bool(came)}, said {len(said(node, 'stopped-then-sent'))} times")
    code, out = cli("node", "open", PROJECT, node)
    until(lambda: nod_pid(node), 40)
    note(f"{name}: node open after node stop: exit {code} {out.strip()!r}, pid {nod_pid(node)}")
    if nod_pid(node): message(node, "link", f"{name} opened-again", f"{name} stopped and opened again")


# ---- phases

def normal(expect):
    prepare()
    task = "Say hello.\nSecond line with 'quotes', \"more\", $HOME, `id` and ünïcode 🙂"
    a = create("Alpha", task)
    if not a: return
    first = [r["text"] for r in events(a) if r["type"] == "userMessage"][:1]
    note(f"the first task as it arrived: {first}")
    check("special characters of the task arrive as they are", first and all(w in first[0] for w in ("'quotes'", '"more"', "$HOME", "`id`", "ünïcode 🙂")), first)
    how_started(a, expect, "Alpha")
    got = runtimes()[-1]
    note(f"the provider's program got: {got}")
    check("the provider's program has the login shell's variables, key included", got["shell"] == "yes" and got["key"] and got["late"] == "yes", got)
    check("and its PATH", f"{HOME}/tools" in got["path"].split(":"), got["path"])
    check("but not Nod's bundle of them", not got["given"], got["given"])
    check("the key is in no file, process list or session list", not (p := secret_places()), p)
    kept = f"{S}/nod/variables.json"
    if expect == "direct":
        check("the kept copy is there", until(lambda: os.path.exists(kept), 10))
        check("and only its owner can read it", oct(os.stat(kept).st_mode & 0o777) == "0o600", oct(os.stat(kept).st_mode))
    long = "A long task. " + "word " * 1500 + "end-of-long"
    b = create("Beta", long)
    if b:
        if expect == "direct": check("a long task arrives whole", any("end-of-long" in r["text"] for r in events(b) if r["type"] == "userMessage"), [r["text"][-80:] for r in events(b) if r["type"] == "userMessage"])
        how_started(b, expect, "Beta")
    stopped_and_restarted(a, expect, "Alpha")

    if b:
        pids = {n: nod_pid(n) for n in (a, b)}
        for pid, (_, w) in processes().items():
            if w and (w[0].endswith("graphcode-nod") or os.path.basename(w[0]) == "zmx" or "copilot-runtime" in w[0]):
                try: os.kill(pid, signal.SIGKILL)
                except OSError: pass
        restart_daemon(kill=True)
        back = until(lambda: nod_pid(b), 90)
        note(f"after all sessions and the daemon ended at once, as in a reboot: {pids} -> {nod_pid(a)}, {nod_pid(b)}")
        check("Beta comes back by itself", back)
        message(b, "link", "Beta after-reboot", "Beta after everything ended", 90)
        cli("node", "delete", PROJECT, b)
        check("a deleted chat leaves no process and no session", until(lambda: not nod_pid(b) and not zmx_sessions(b), 30), f"{nod_pid(b)} {zmx_sessions(b)}")
    check("and the key is still nowhere", not (p := secret_places()), p)


def hanging(expect):
    prepare()
    a = create("Before", "Say hello before-the-hang")
    if not a: return
    until(lambda: os.path.exists(f"{S}/nod/variables.json"), 10)
    slow(100000)
    restart_daemon()
    b = create("WithCopy", "Say hello with-copy", 40)
    if b:
        up = (starts(b) or [{}])[0]
        check("WithCopy: from the kept copy", up.get("variables") == "kept", up)
        got = runtimes()[-1]
        check("WithCopy: with the shell's PATH but without the key", f"{HOME}/tools" in got["path"].split(":") and not got["key"], got)
        lines = [r["line"] for r in events(b) if r["type"] == "activity"]
        note(f"WithCopy says: {lines}")
        check("WithCopy: it says that it runs without the keys", any("without the keys" in l for l in lines), lines)
        check("WithCopy: the first message waits about 3 s at most", up.get("firstMessageOut", 99999) - up.get("nodUp", 0) < 3500, up)
        message(b, "cli", "WithCopy goes-on", "WithCopy under a shell that hangs", 40)
        cli("node", "restart", PROJECT, b)
        time.sleep(4)
        message(b, "cli", "WithCopy restarted", "WithCopy restarted under a shell that hangs", 40)
    pid = nod_pid(a)
    if pid: os.kill(pid, signal.SIGKILL)
    time.sleep(3)
    message(a, "link", "Before revived", "a chat from before, whose process ended, under a shell that hangs", 60)
    done_hanging(a, b)


def done_hanging(*nodes):
    note(f"shells that hang now: {len(hung())}")
    for node in nodes:
        if node: cli("node", "delete", PROJECT, node)
    slow(None)
    began = time.time()
    gone = until(lambda: not hung(), 230, 2)
    note(f"after the chats were deleted the last hanging shell ended after {round(time.time() - began)} s")
    if not check("no hanging shell is left behind", gone, [(p, processes().get(processes().get(p, (0,))[0])) for p in hung()]):
        for p in hung(): os.kill(p, signal.SIGKILL)
    check("the key is in no file, process list or session list", not (p := secret_places()), p)


def hanging_no_copy(expect):
    prepare()
    if os.path.exists(f"{S}/nod/variables.json"): os.remove(f"{S}/nod/variables.json")
    slow(100000)
    restart_daemon()
    c = create("NoCopy", "Say hello no-copy", 40)
    if c:
        lines = [r["line"] for r in events(c) if r["type"] == "activity"]
        note(f"NoCopy says: {lines}")
        check("NoCopy: it says what it waited for", any("login shell" in l for l in lines), lines)
        check("NoCopy: without a copy", (starts(c) or [{}])[0].get("variables") == "none", starts(c))
    done_hanging(c)


def hanging_timed(expect):
    prepare()
    create("First", "Say hello first")
    slow(100000)
    restart_daemon()
    t = create("Timed", "/loop 1h Say hello timed", 60, timed=True)
    if t:
        up = (starts(t) or [{}])[0]
        note(f"Timed says: {[r['line'] for r in events(t) if r['type'] == 'activity']}")
        check("Timed: up at once, its first message waits up to 30 s", up.get("nodUp", 99999) < 3000 and 27000 < up.get("firstMessageOut", 0) < 34000, up)
    done_hanging(t)


def slow_shell(expect):
    prepare()
    if os.path.exists(f"{S}/nod/variables.json"): os.remove(f"{S}/nod/variables.json")
    slow(12)
    restart_daemon()
    d = create("Slow", "Say hello slow-shell", 60)
    if d:
        before = len(runtimes())
        note(f"Slow: first program got {runtimes()[-1]}")
        until(lambda: len(runtimes()) > before or runtimes()[-1]["late"] == "yes", 40)
        message(d, "cli", "Slow later", "Slow after its shell answered", 60)
        got = runtimes()[-1]
        check("Slow: what the shell said later is taken up, key included", got["late"] == "yes" and got["key"], got)
        check("Slow: and the conversation is still known", seen_by_model() >= 2, seen_by_model())
        check("Slow: once", len(runtimes()) - before <= 1, runtimes()[before:])
        slow(None)
        rc = open(f"{HOME}/.zshrc").read()
        open(f"{HOME}/.zshrc", "w").write(rc.replace(" FROM_SHELL=yes", " NEW_ONE=yes"))
        old, before = nod_pid(d), len(runtimes())
        cli("node", "restart", PROJECT, d)
        until(lambda: (q := nod_pid(d)) and q != old, 60)
        message(d, "cli", "Slow edited", "Slow after its start file was edited and it was restarted", 60)
        note(f"Slow: programs started then: {runtimes()[before:]}")
        check("Slow: a setting taken out of the start file is gone", runtimes()[-1]["shell"] is None, runtimes()[-1])
        open(f"{HOME}/.zshrc", "w").write(rc)
    check("the key is in no file, process list or session list", not (p := secret_places()), p)


def asking(expect):
    """The start file stops at a question, as compinit does where a folder is open to others."""
    with open(f"{HOME}/.zshrc", "a") as f: f.write('[ ! -e ~/asks ] || read -q "?Continue [y/n]? "\n')
    prepare()
    a = create("Asked", "Say hello asked", 40)
    if a:
        note(f"Asked says: {[r['line'] for r in events(a) if r['type'] == 'activity']}")
        message(a, "cli", "Asked goes-on", "Asked", 40)


def timing(expect):
    prepare()
    create("Warm", "Say hello warm")
    time.sleep(8)
    rows = {"chat": [], "first chat after a daemon start": []}
    for i in range(10):
        kind = "chat" if i % 2 == 0 else "first chat after a daemon start"
        if i % 2:
            restart_daemon()
        node, began = None, time.time()
        title = f"T{i}"
        cli("node", "create", PROJECT, "--title", title, "--type", "goal", "--goal", "Say hello", "--backend", "nod")
        for line in cli("status", PROJECT)[1].splitlines():
            if line.strip().endswith(title): node = line.split()[0]
        def at(kind_):
            return next((r["at"] for r in events(node) if r["type"] == kind_ and (kind_ != "assistantText" or r["delta"])), None)
        got = until(lambda: at("assistantText"), 60, 0.02)
        took = time.time() - began
        rows[kind].append(round(took, 2))
        note(f"{kind}: first answer {took:.2f} s after the command, times {starts(node)}")
        cli("node", "delete", PROJECT, node)
        time.sleep(4)
    for kind, all_ in rows.items(): note(f"MEDIAN {kind}: {sorted(all_)[len(all_) // 2]} s of {all_}")
    check("timed", True)


def on_disk(conversation):
    """The provider's own files of a conversation, and how much is in them."""
    found = {}
    for at, _, files in os.walk(f"{HOME}/copilot"):
        if conversation in at:
            for name in files: found[os.path.relpath(f"{at}/{name}", HOME)] = os.path.getsize(f"{at}/{name}")
    return found


def in_graph(node):
    """The loop as the daemon tells it to an app."""
    def find(x):
        if isinstance(x, dict):
            if x.get("id") == node and "loopType" in x: return x
            x = list(x.values())
        if isinstance(x, list):
            for y in x:
                if (f := find(y)): return f
    n = find(Link().ask({"openProject": {"path": PROJECT}})) or {}
    state = n.get("state")
    return {"state": next(iter(state)) if isinstance(state, dict) else state, "startTrouble": n.get("startTrouble"), "launchFailure": n.get("launchFailure")}


def banked(node):
    try: return open(f"{S}/sessions/{node}.id").read().strip()
    except OSError: return None


def with_a_word(title):
    prepare()
    node = create(title, f"Say hello {title}")
    message(node, "link", f"{title} the-word-is-heron", f"{title} a word")
    return node, conversations(node)[-1]


def break_program(node, broken=True):
    if broken:
        open(f"{HOME}/broken", "w").close()
        pid = nod_pid(node)
        note(f"restart: {cli('node', 'restart', PROJECT, node)}")
        check("the process before is gone", until(lambda: nod_pid(node) != pid, 20))
    else: os.remove(f"{HOME}/broken")


def back_with_everything(node, was, name):
    message(node, "link", f"{name} do-you-remember", name)
    check(f"{name}: the same conversation", conversations(node)[-1] == was, conversations(node))
    check(f"{name}: the model still gets the word from before", "the-word-is-heron" in open(f"{HOME}/model.log").readlines()[-1])


def broken(expect):
    node, was = with_a_word("Broken")
    began = time.time()
    break_program(node)
    seen = until(lambda: (g := in_graph(node))["startTrouble"] and g, 90, 1)
    note(f"trouble after {round(time.time() - began)} s: {seen}")
    check("the trouble shows while it still tries", seen and seen["state"] == "running", in_graph(node))
    over = until(lambda: (g := in_graph(node))["state"] == "stopped" and g, 1200, 5)
    note(f"stopped after {round(time.time() - began)} s: {in_graph(node)}")
    check("it is stopped with the reason", over and over["launchFailure"] and over["launchFailure"]["keepsConversation"], in_graph(node))
    check("its id is kept", banked(node) == was, f"{banked(node)} {was}")
    check("the conversation is on the disk", on_disk(was), was)
    note(f"on the disk: {on_disk(was)}")
    note("failures in the chat: " + str([r["message"] for r in events(node) if r["type"] == "failure"]))
    time.sleep(20)
    check("nothing tries any more", not nod_pid(node))
    break_program(node, False)
    note(f"restart: {cli('node', 'restart', PROJECT, node)}")
    check("Restart starts it", until(lambda: nod_pid(node), 60))
    back_with_everything(node, was, "after Restart")
    check("the reason is gone", in_graph(node)["launchFailure"] is None, in_graph(node))


def recovers(expect):
    node, was = with_a_word("Recovers")
    break_program(node)
    until(lambda: in_graph(node)["startTrouble"], 90, 1)
    time.sleep(45)
    break_program(node, False)
    began = time.time()
    check("it comes back by itself", until(lambda: nod_pid(node), 200, 1))
    note(f"back {round(time.time() - began)} s after the repair")
    back_with_everything(node, was, "came back by itself")
    check("the trouble is over", until(lambda: in_graph(node)["startTrouble"] is None, 60, 2), in_graph(node))


def lost(expect):
    node, was = with_a_word("Lost")
    pid = nod_pid(node)
    for at in {os.path.dirname(f"{HOME}/{p}") for p in on_disk(was)}: shutil.rmtree(at, ignore_errors=True)
    check("the provider's files are gone", not on_disk(was), on_disk(was))
    cli("node", "restart", PROJECT, node)
    until(lambda: (p := nod_pid(node)) and p != pid and len(conversations(node)) > 1, 90)
    note(f"conversations {conversations(node)}, failures {[r['message'] for r in events(node) if r['type'] == 'failure']}")
    check("a new conversation, as the old one is not there", conversations(node)[-1] != was, conversations(node))
    check("the chat says so", any("no longer has the conversation" in r["message"] for r in events(node) if r["type"] == "failure"))
    message(node, "link", "Lost do-you-remember", "Lost")
    check("the new one is told what was said", "the-word-is-heron" in open(f"{HOME}/model.log").readlines()[-1])
    time.sleep(40)
    past = f"{S}/sessions/{node}.history"
    check("the old id is on record", os.path.exists(past) and was in open(past).read(), banked(node))


def dying(expect):
    """One, then two ends of the process, soon after a restart or well after it."""
    prepare()
    def new_pid(node, old): return until(lambda: (p := nod_pid(node)) and p != old and p, 90, 0.05)
    def judged():
        found = []
        for at, _, files in os.walk(S):
            for name in files:
                if name.endswith((".log", ".jsonl")) and "/nod/" not in at:
                    try: found += [l.strip()[-160:] for l in open(f"{at}/{name}", errors="replace") if "resume-dead" in l]
                    except OSError: pass
        return found
    for title, pauses in (("OnceSoon", [1]), ("TwiceSoon", [1, 1]), ("TwiceLater", [8, 8])):
        node = create(title, f"Say hello {title}")
        if not node: continue
        time.sleep(6)
        was, before, pid = conversations(node)[-1], len(judged()), nod_pid(node)
        cli("node", "restart", PROJECT, node)
        pid = new_pid(node, pid)
        for pause in pauses:
            time.sleep(pause)
            if not pid: break
            os.kill(pid, signal.SIGKILL)
            pid = new_pid(node, pid)
        time.sleep(7)
        now = conversations(node)
        note(f"{title}: files of the conversation from before: {on_disk(was)}")
        check(f"{title}: the conversation from before is on the disk", on_disk(was), was)
        note(f"{title}: judged dead {judged()[before:]}, conversations {now}")
        message(node, "link", f"{title} afterwards", f"{title} afterwards")
        check(f"{title}: the conversation is the one from before", now[-1] == was, now)


def upgraded_before(expect):
    prepare()
    a = create("Older", "Say hello older")
    message(a, "cli", "Older first", "Older before the upgrade")
    open(f"{HOME}/older", "w").write(f"{a} {nod_pid(a)}")


def upgraded_after(expect):
    prepare()
    a, pid = open(f"{HOME}/older").read().split()
    back = until(lambda: nod_pid(a), 60)
    note(f"after the upgrade: pid {pid} -> {back}, conversations {conversations(a)}")
    if not check("the chat is there after the upgrade", back): show(a)
    message(a, "cli", "Older after-upgrade", "Older after the upgrade")
    if back: how_started(a, "shell", "Older")
    check("Older: the model still knows what was said before the upgrade", "Older first" in open(f"{HOME}/model.log").readlines()[-1])
    b = create("Beside", "Say hello beside")
    if b: how_started(b, "shell", "Beside, with the zmx from before")
    stopped_and_restarted(a, "shell", "Older")
    for node in (a, b): node and cli("node", "delete", PROJECT, node)
    until(lambda: not nod_pid(a) and not nod_pid(b), 30)


def upgraded_empty(expect):
    prepare()
    a = create("Fresh", "Say hello fresh")
    if a: how_started(a, "direct", "Fresh, with the new zmx")
    if a: message(a, "cli", "Fresh message", "Fresh")


def zmx_replaced(expect):
    """The owner puts a newer zmx in place while chats run and the daemon stays."""
    prepare()
    a = create("Running", "Say hello running")
    if not a: return
    how_started(a, "shell", "Running")
    pid, at = nod_pid(a), zmx_path()
    shutil.copy(f"{HOME}/new-zmx", at + ".new")
    os.replace(at + ".new", at)
    message(a, "cli", "Running new-zmx", "Running under the new zmx")
    check("Running: by the same process", nod_pid(a) == pid)
    b = create("After", "Say hello after")
    if b: how_started(b, "direct", "After, with the new zmx")
    cli("node", "restart", PROJECT, a)
    until(lambda: (p := nod_pid(a)) and p != pid, 60)
    message(a, "cli", "Running restarted", "Running restarted by the new zmx")
    how_started(a, "direct", "Running restarted")


if __name__ == "__main__":
    phase, expect = sys.argv[1], (sys.argv[2:] or ["direct"])[0]
    if phase == "model":
        ThreadingHTTPServer(("127.0.0.1", PORT), Model).serve_forever()
    os.environ["PATH"] = f"{HOME}/tools:/usr/local/bin:/usr/bin:/bin"
    os.environ.setdefault("XDG_RUNTIME_DIR", f"/run/user/{os.getuid()}")
    units = glob.glob(f"{HOME}/.config/systemd/user/*graphcode*.service")
    UNIT = os.path.basename(units[0]) if units else None
    note(f"phase {phase}, service {UNIT}, zmx {zmx_path()}, daemon {daemon_pid()}")
    try: globals()[phase](expect)
    except SystemExit as stop: print(stop)
    except Exception:
        import traceback
        print("FAIL the phase broke off\n" + traceback.format_exc())
    lost = {n: c for n in os.listdir(f"{S}/nod") if (c := changes_after_first_turn(n))} if os.path.isdir(f"{S}/nod") else {}
    if phase not in ("timing", "lost"): check("no chat ever lost a conversation in which something was said", not lost, lost)
    for name in ("host-setup/start.log",):
        text = open(f"{S}/{name}").read()[-1500:] if os.path.exists(f"{S}/{name}") else ""
        if text.strip(): print(f"     {name}: {text}")
