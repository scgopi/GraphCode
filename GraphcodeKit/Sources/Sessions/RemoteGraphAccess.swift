import Foundation

/// What lets a session on a *remote* host use the graph the way a local one does: a
/// portable `graphcode` CLI shim, the home-relative paths it and the briefing land at
/// on that host, and the installer fragment that delivers them over the launch's own
/// ssh dial (issue #41 — before this, remote loops couldn't fan out at all).
///
/// **The shim is Python, not the Swift CLI, deliberately.** The real `graphcode` is a
/// macOS binary; the hosts remote projects live on mostly aren't Macs, and
/// cross-compiling GraphcodeKit for every remote platform would be a build system for
/// one file. python3 is already the launch path's scripting dependency (the Copilot
/// trust seed), it's validated at add-connection time the same way `zmx` is, and the
/// wire protocol it has to speak is four bytes of length plus JSON. The shim covers the
/// verbs the briefing teaches — create, send, memo, status, mailroom — and says so
/// for the rest, rather than half-implementing all of them.
///
/// **Paths are `~/`-relative on purpose.** Nothing local knows the remote home
/// directory, and every consumer expands them on the remote host itself: the installer
/// through `os.path.expanduser`, argv paths through the remote login shell (see
/// `ZmxSessionLauncher.remoteQuotedCommand`).
public enum RemoteGraphAccess {
  /// Where the shim is installed on the remote host — the same place a local install
  /// puts the real CLI (`SessionBriefing.installedCLIPath`), so the briefing's "if it's
  /// not on your PATH" line stays true verbatim on both kinds of host.
  public static let cliInstallPath = "~/.graphcode/bin/graphcode"

  /// Windows graphcoded publishes this user-only record for the remote loopback
  /// bridge. It is deliberately stable per remote home: every project on one
  /// forwarded host uses the same authenticated daemon endpoint.
  public static let bridgeStatePath = "~/.graphcode/bridge-state.json"
  /// Non-secret generation receipt used to decide whether a remote shim needs refresh.
  public static let bridgeStateGenerationPath = "~/.graphcode/bridge-state-generation"

  /// Where the receipt for the last installed shim lives.
  ///
  /// **Named for the shim alone, and it covers the shim alone.** The briefing, wake
  /// digest and prompt ride in the same delivery but are *not* what this stamps: they
  /// change constantly (the wake digest on nearly every ensure), so hashing them would
  /// fire delivery every tick and defeat the point. They stay correct through the other
  /// half of the gate — a missing session always re-delivers
  /// (`ZmxSessionLauncher.deliveryFragment`). Anyone adding a file to the manifest
  /// should not assume this stamp speaks for it.
  ///
  /// One constant in the home-relative form both readers take: the installer expands it
  /// with `os.path.expanduser`, and the ensure dial's `cat` gets it from the remote
  /// shell's own tilde expansion. Two spellings of one path is exactly the drift that
  /// would leave the stamp permanently mismatched and re-deliver on every tick.
  public static let shimStampPath = "~/.graphcode/bin/.shim-stamp"

  /// A content stamp for the shim, so an ensure can tell a host carrying the current CLI
  /// from one still carrying an older graphcode's.
  ///
  /// This exists because the shim is the one delivered file that is re-executed
  /// *throughout* a session's life rather than read once at startup: it speaks
  /// `FramedMessageIO` framing and `DaemonProtocol` JSON to this daemon, so a host left
  /// on an older copy breaks `graphcode node send` / `memo` / `resolve` for every loop
  /// already running there — silently, and for as long as those sessions live. Delivery
  /// therefore cannot simply be create-only like the hooks file.
  ///
  /// FNV-1a rather than a digest from CryptoKit: the question is only "same bytes or
  /// not", and Swift's own `hashValue` is seeded per process, so it would report a change
  /// on every daemon restart.
  public static var cliShimStamp: String {
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    for byte in cliShimSource.utf8 {
      hash ^= UInt64(byte)
      hash &*= 0x0000_0100_0000_01b3
    }
    return String(hash, radix: 16)
  }

  /// The remote twin of `SessionBriefing.directory(forProjectPath:)`.
  public static func briefingDirectory(forProjectPath projectPath: String) -> String {
    "~/.graphcode/briefings/\(SessionBriefing.slug(for: projectPath))"
  }

  public static func briefingPath(forProjectPath projectPath: String) -> String {
    briefingDirectory(forProjectPath: projectPath) + "/" + SessionBriefing.fileName
  }

  public static func copilotInstructionsPath(forProjectPath projectPath: String) -> String {
    briefingDirectory(forProjectPath: projectPath) + "/" + SessionBriefing.copilotInstructionsFile
  }

  /// The remote twin of `NodeMemory.directory(forProjectPath:nodeID:)`. Only the wake
  /// digest is delivered there — the log itself stays on the Mac, where the daemon
  /// appends to it; the digest is the budgeted, rebuildable view of it.
  public static func memoryDirectory(forProjectPath projectPath: String, nodeID: UUID) -> String {
    "~/.graphcode/memory/\(SessionBriefing.slug(for: projectPath))/\(nodeID.uuidString)"
  }

  public static func wakePath(forProjectPath projectPath: String, nodeID: UUID) -> String {
    memoryDirectory(forProjectPath: projectPath, nodeID: nodeID) + "/" + NodeMemory.wakeFileName
  }

  /// Where an oversized prompt lands on the remote host — delivered like the wake
  /// digest, and for the same reason the briefing is: too long to type (issue #57).
  public static func promptPath(forProjectPath projectPath: String, nodeID: UUID) -> String {
    memoryDirectory(forProjectPath: projectPath, nodeID: nodeID) + "/" + NodeMemory.promptFileName
  }

  /// A shell fragment that lands `files` (home-relative path → content) on the remote
  /// host, or `nil` when there's nothing to send. One `python3 -c` with a base64 JSON
  /// manifest (`deflated` first — see there for the size bound it keeps the dial
  /// under) rather than heredocs or scp: a single argument survives every quoting
  /// layer between here and the remote shell, needs no extra ssh round-trip, and
  /// content can't collide with a delimiter. Neutered because delivery must never block
  /// the launch it precedes — a session without its briefing is the old behaviour, which
  /// works.
  ///
  /// **Neutered is not silent.** It used to be: the fragment ended `>/dev/null 2>&1
  /// || true`, and when `f6b8af41` left the embedded python with an unbalanced `exec(`,
  /// every delivery raised `SyntaxError` and threw the evidence away. Remote hosts got
  /// nothing at all for five days and no machine on either end held a word about it.
  /// Failure is still non-fatal here, but its stderr now reaches the host's own dial log
  /// as `delivery install failed <reason>`, which is the difference between a five-day
  /// mystery and a one-line answer.
  ///
  /// `receipt` is a path and content written **after** every manifest entry has landed,
  /// as proof that the whole delivery succeeded.
  ///
  /// It cannot simply be another manifest entry. The comprehension is not transactional
  /// and iterates `sorted(m.items())`, where `.` (0x2E) sorts before `g` (0x67) — so a
  /// receipt at `~/.graphcode/bin/.shim-stamp` would be written *before*
  /// `~/.graphcode/bin/graphcode`, and any host whose shim write fails would end up
  /// claiming a CLI it never received. Permanently, too: the matching stamp then skips
  /// every later delivery, so the host can never be upgraded again.
  ///
  /// The trigger is a shim that can't be overwritten under a directory that can —
  /// a `graphcode` owned by another uid, a devcontainer feature's own copy, `chattr +i`.
  /// *Not* a full disk, though that was the first guess: on a genuinely full volume both
  /// writes fail and nothing is stranded, so it takes the freak case of enough free
  /// blocks for a 12-byte stamp but not a 31 KB shim.
  ///
  /// Ordering alone is sufficient: a write that fails raises, which aborts the
  /// comprehension before the trailing statement is reached.
  ///
  /// Every file arrives whole, under another name first. Sessions run the shim all the
  /// time, and written in place it is empty for a moment: an empty script exits 0 and
  /// prints nothing, so a loop's message was reported as sent and never existed.
  ///
  /// `neutered` is what makes the `|| true` above optional. It holds for everything a
  /// session can rediscover or do without — the shim, the briefing, the wake digest —
  /// but not for a prompt that has moved to a file: there the delivery *is* the
  /// instructions, and a launch that proceeds without it starts an agent whose entire
  /// brief is a pointer at a file that isn't there. That caller
  /// (`ZmxSessionLauncher.remotePromptDelivery`) chains the launch behind this command's
  /// exit status instead, so a failed delivery costs a retry rather than a blind pass.
  ///
  /// With a `spool`, the manifest rides the dial's stdin instead of the command line
  /// (`RemotePayloadSpool`) and the argument names the file it was spooled to.
  public static func installerScript(
    files: [String: String], receipt: (path: String, content: String)? = nil,
    neutered: Bool = true, spool: RemotePayloadSpool? = nil
  ) -> String? {
    guard !files.isEmpty,
      let json = try? JSONSerialization.data(withJSONObject: files, options: [.sortedKeys])
    else { return nil }
    let payload = deflated(json)
    let encoded = payload.data.base64EncodedString()
    let source = "(open(a[1:]).read() if a[:1]==\"@\" else a)"
    let decode =
      payload.deflated
      ? "zlib.decompress(base64.b64decode(\(source)),-15)" : "base64.b64decode(\(source))"
    let program =
      "import base64,errno,json,os,sys,tempfile,zlib; "
      + "a=sys.argv[1]; m=json.loads(\(decode)); "
      + "exec('def w(p,c):\\n"
      + " p=os.path.expanduser(p); d=os.path.dirname(p)\\n"
      + " g=p.endswith(\"/graphcode\"); s=p.endswith(\"/bridge-state.json\")\\n"
      // `RemoteDaemons.isHost`: a host with its own daemon has the real CLI there, read-only.
      + " if g and os.path.exists(os.path.dirname(d)+\"/host-daemon.on\"): return\\n"
      + " os.makedirs(d,exist_ok=True)\\n"
      + " if not s:\\n"
      + "  p=os.path.realpath(p)\\n"
      // `os.replace` would also replace a file that may not be written. Only asked, not opened:
      // Linux refuses to run a script that is open for writing.
      + "  if os.path.exists(p) and not os.access(p,os.W_OK): raise PermissionError(p)\\n"
      + " b=c.encode(); t=\"\"\\n"
      + " try:\\n"
      + "  fd,t=tempfile.mkstemp(prefix=\".gc-\",dir=os.path.dirname(p))\\n"
      + "  with os.fdopen(fd,\"wb\") as f:\\n"
      + "   f.write(b); f.flush(); os.fchmod(fd,0o755 if g else 0o600 if s else 0o644); os.fsync(fd)\\n"
      + "  os.replace(t,p); t=\"\"\\n"
      + " except OSError as e:\\n"
      // A folder that takes no new file, or a file mounted by itself: only in place works.
      + "  if s or e.errno not in (errno.EACCES,errno.EPERM,errno.EBUSY) or not os.path.exists(p): raise\\n"
      + "  with open(p,\"wb\") as f: f.write(b)\\n"
      + "  os.chmod(p,0o755 if g else 0o644)\\n"
      + " finally:\\n"
      + "  if t: os.unlink(t)\\n"
      + "'); "
      + "[w(p,c) for p,c in sorted(m.items())]; "
      + "len(sys.argv)>2 and w(sys.argv[2],sys.argv[3])"
    let argument =
      spool.map { "\"@\($0.reference(for: encoded))\"" }
      ?? RemoteProjectLocation.shellQuoted(encoded)
    var tail: [String] = []
    if let receipt { tail = [receipt.path, receipt.content] }
    let install =
      (["python3", "-c", program].map(RemoteProjectLocation.shellQuoted) + [argument]
      + tail.map(RemoteProjectLocation.shellQuoted)).joined(separator: " ")
    // stderr into a variable, stdout to `/dev/null` — `2>&1 >/dev/null` in that order,
    // so the substitution keeps the diagnosis and drops the noise.
    return "gc_di_err=$(\(install) 2>&1 >/dev/null); gc_di_rc=$?; "
      + "if [ \"$gc_di_rc\" -ne 0 ]; then "
      + "gc_di_err=$(printf '%s' \"$gc_di_err\" | tr -d '\\r' | tr '\\n\\t' '  ' "
      + "| tail -c \(errorDetailBytes)); "
      // A byte-wise `tail` lands mid-character sooner or later, and one orphan
      // continuation byte makes `grep` and `sed` fail on the *whole* log under a UTF-8
      // locale — every other dial on the host hidden by the line meant to explain one.
      // `iconv -c` drops the partial character; where it doesn't exist (musl, busybox —
      // it lives in glibc's libc-bin) the fallback strips high bytes outright, which
      // costs a non-ASCII path its accents and keeps the log readable, which is the
      // property that matters.
      + "gc_di_err=$(printf '%s' \"$gc_di_err\" | iconv -c -f UTF-8 -t UTF-8 2>/dev/null "
      + "|| printf '%s' \"$gc_di_err\" | LC_ALL=C tr -d '\\200-\\377'); "
      + "[ -n \"$gc_di_err\" ] || gc_di_err=\"rc=$gc_di_rc\"; "
      + DialLog.fragment(
        session: "delivery", dial: "install", event: "failed", detailVariable: "gc_di_err")
      + "; fi; "
      + (neutered ? "true" : "[ \"$gc_di_rc\" -eq 0 ]")
  }

  /// The manifest as raw DEFLATE (`zlib.decompress(…, -15)` on the host), where this
  /// platform's Foundation can make it. The whole remote command reaches the host's
  /// login shell as one `-c` argument, and Linux refuses any single argument over
  /// 128 KiB (`MAX_ARG_STRLEN`) with E2BIG before a byte of it runs. The shim alone was
  /// ~80 KB once base64'd twice; add a briefing (twice, for Copilot) and a long-lived
  /// loop's wake digest and the ensure crossed it — so exactly the loops with the most
  /// memory were never restored after a reboot, and their dial log never said why.
  static func deflated(_ json: Data) -> (data: Data, deflated: Bool) {
    #if canImport(Darwin)
      if let packed = try? (json as NSData).compressed(using: .zlib) as Data {
        return (packed, true)
      }
    #endif
    return (json, false)
  }

  /// The inverse of `installerScript`'s payload argument, for tests that assert on what a
  /// delivery carries.
  static func manifest(fromInstallerArgument argument: String) -> [String: String]? {
    guard let data = Data(base64Encoded: argument) else { return nil }
    var json = data
    #if canImport(Darwin)
      if let inflated = try? (data as NSData).decompressed(using: .zlib) as Data {
        json = inflated
      }
    #endif
    return (try? JSONSerialization.jsonObject(with: json)) as? [String: String]
  }

  /// How much of a failed delivery's stderr reaches the dial log — the **last** bytes,
  /// not the first. A python traceback opens with frames and interpreter paths and ends
  /// with the line that names the fault, so keeping the head throws away the answer:
  /// measured, `NotADirectoryError` fell outside the first 400 bytes of the very failure
  /// this was written to explain.
  ///
  /// The size is **derived, not chosen**, and `DialLogBoundTests` locks it: `DialLog`
  /// trims by keeping its last `keptLines` lines, so a line longer than
  /// `maxBytes / keptLines` breaks its own bound — the trim can never get the file back
  /// under `maxBytes`, and from then on every append by every loop on the host re-reads
  /// and rewrites the whole thing. At 400 bytes it did exactly that: 5000 × 445 = 2.2 MB
  /// against a 1 MB cap. Deriving it means raising `keptLines` can never silently
  /// reintroduce that, and what is left still carries the part that names the fault.
  static let errorDetailBytes =
    DialLog.maxBytes / DialLog.keptLines - dialLineOverhead

  /// The fixed part of a delivery-failure line **as it lands on disk** — timestamp, the
  /// three literal fields, the spaces between them, and the newline that terminates it.
  ///
  /// The terminator is the point. `wc -c`, which is what the trim measures the file
  /// with, counts it; the first version of this budget did not, so a line computed as
  /// exactly 209 bytes was 210 on disk and 5000 of them came to 1,050,000 against a
  /// 1,048,576 cap — the same permanent-trim bug this constant exists to prevent,
  /// reintroduced by one byte. Writing the literal with its `\n` keeps the two
  /// measurements the same measurement.
  static let dialLineOverhead =
    "2026-09-20T21:38:23Z delivery install failed \n".utf8.count

  /// Installs bridge state through the SSH command's stdin. Only the byte count and
  /// SHA-256 digest appear in the remote command; the capability-bearing JSON never
  /// appears in argv, shell history, or a process listing.
  public static func bridgeStateInstallerScript(length: Int, sha256: String) -> String {
    let program = """
      import fcntl
      import hashlib
      import json
      import os
      import sys
      import tempfile

      count = int(sys.argv[1])
      digest = sys.argv[2]
      data = sys.stdin.buffer.read(count)
      if len(data) != count or hashlib.sha256(data).hexdigest() != digest:
          raise ValueError("invalid bridge state transfer")
      state = json.loads(data.decode("utf-8"))
      state_path = os.path.expanduser(sys.argv[3])
      generation_path = os.path.expanduser(sys.argv[4])
      directory = os.path.dirname(state_path)
      os.makedirs(directory, exist_ok=True)

      def atomic_write(path, payload):
          folder = os.path.dirname(path)
          fd, temporary = tempfile.mkstemp(dir=folder)
          try:
              with os.fdopen(fd, "wb") as output:
                  output.write(payload)
                  output.flush()
                  os.fsync(output.fileno())
              os.chmod(temporary, 0o600)
              os.replace(temporary, path)
          finally:
              try:
                  os.unlink(temporary)
              except FileNotFoundError:
                  pass

      lock_path = state_path + ".lock"
      with open(lock_path, "a+", encoding="ascii") as lock:
          os.chmod(lock_path, 0o600)
          fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
          try:
              current = None
              try:
                  with open(state_path, "r", encoding="utf-8") as existing:
                      current = json.load(existing)
              except (OSError, ValueError):
                  pass
              current_generation = (
                  current.get("generation")
                  if isinstance(current, dict)
                  and isinstance(current.get("generation"), int)
                  and not isinstance(current.get("generation"), bool)
                  else 0
              )
              incoming_generation = state["generation"]
              if current_generation < incoming_generation:
                  atomic_write(state_path, data)
                  current_generation = incoming_generation
              atomic_write(generation_path, str(current_generation).encode("ascii"))
          finally:
              fcntl.flock(lock.fileno(), fcntl.LOCK_UN)
      """
    return [
      "python3", "-c", program, String(length), sha256,
      bridgeStatePath, bridgeStateGenerationPath,
    ].map(RemoteProjectLocation.shellQuoted).joined(separator: " ")
  }

  /// The remote `graphcode` CLI. It speaks `FramedMessageIO`'s framing and
  /// `DaemonProtocol`'s JSON over the authenticated loopback bridge whenever valid
  /// state can be reached. Only an absent, invalid, or unreachable bridge falls back
  /// to the explicitly available Unix socket `RemoteSocketForwarder` puts at the
  /// canonical `~/.graphcode/graphcoded.sock`. `RemoteCLIShimTests` pins the wire
  /// contract by running this very source against a Swift-decoded socket.
  public static let cliShimSource = #"""
    #!/usr/bin/env python3
    # The remote half of the `graphcode` CLI, delivered by the Mac that launched this
    # host's sessions (RemoteGraphAccess.swift is the source of truth). It speaks
    # graphcoded's framed-JSON protocol over the unix socket ssh forwards here -- a
    # deliberate subset: the verbs a loop needs to fan out, report back, and remember.
    import errno
    import json
    import math
    import os
    import socket
    import struct
    import sys
    import time
    import unicodedata
    import uuid

    SESSION_PREFIX = "graphcode-"

    HELP = """graphcode (remote) -- drive the graph on the Mac these sessions belong to.

    USAGE
      graphcode projects
      graphcode status <project-path>
      graphcode models <project-path> [--json]   providers and model ids a Nod loop can run on
      graphcode node create <project-path> --title <t> --type <turn|goal|time|composite> [options]
      graphcode node stop <project-path> <node-id>
      graphcode node restart <project-path> <node-id>  kill its session, resume it in place
      graphcode node delete <project-path> <node-id>   irreversible; stop is reversible
      graphcode node send <project-path> <node-id> <message...>
      graphcode node memo <project-path> <node-id> <note...>
      graphcode node done <project-path> <node-id> [result...]
      graphcode mail post <project-path> [--topic <t>] <notice...>
      graphcode mail inbox <project-path> [--headlines] [--full] [--mark] [--json]
      graphcode mail read <project-path> <post-id>
      graphcode mail list <project-path> [--search <text>] [--json]
      graphcode mail watch <project-path> [--topic <t>] [--off]

    SAFETY
      Use `graphcode projects` to discover paths and `graphcode status` before retrying.
      `node stop` is reversible; `node delete` removes the node, edges, memory and
      session irreversibly. `--help` and `-h` only print help. The machine-wide
      `graphcode reap` recovery runs on the Mac, not this remote host: use it only there,
      and run `graphcode reap --dry-run` before the destructive form.

    MAILROOM
      The shared board any loop can post to and any loop can read -- check it at the
      start of a pass. `sync` and `watch` are the calling loop's, so they need a
      session ($ZMX_SESSION); `list` and `read` are read-only and move no cursor. A
      large backlog prints as headlines and says so -- deep-read with `read <post-id>`.

    NODE OPTIONS
      --into <composite-id>  create inside that composite's sub-graph
      --check <text>         what a human verifies each turn (--type turn)
      --goal <text>          required for --type goal
      --predicate <cmd>      optional stop condition for --type goal (exit 0 = met)
      --prompt <text>        required for --type time or turn; a time loop's cadence
                             goes inside it (/loop 1h ...). A main loop with one
                             starts at once, without one it waits to be opened
      --backend <name>       claudeCode | copilotCLI | codex | openCode | pi | antigravity | nod
      --model <tier>         fast | standard | capable. With --backend nod also an exact
                             id from `graphcode models`
      --provider <name>      with --backend nod: claude | copilot | codex | antigravity
      --level <level>        with --backend nod: low | medium | high | xhigh | max
      --metric <cmd>         performance measure; last stdout line must be a number
      --direction <d>        minimize | maximize (default: maximize)

    EXIT CODES
      0   done
      1   bad usage, or graphcoded refused the command
      69  graphcoded unreachable -- nothing was sent, so retrying is safe
      75  sent but never acknowledged -- it may have been applied. Check `graphcode
          status` rather than re-running: create, send and memo are not idempotent.

    <project-path> is this project's ssh:// path -- your briefing states it exactly.
    The remaining verbs (update, pilot, arm, edge, usage) run from the Mac's own shell."""


    # The same exit codes the Swift CLI uses, because a wrapper on either side of the ssh
    # link has to tell "you typed it wrong" from "graphcoded wasn't there" from "it may
    # well have been applied" -- only the middle one is safe to retry blindly, since
    # create/send/memo are not idempotent.
    EXIT_USAGE = 1
    EXIT_UNAVAILABLE = 69
    EXIT_AMBIGUOUS = 75


    def fail(message, code=EXIT_USAGE):
        sys.stderr.write("graphcode: %s\n" % message)
        sys.exit(code)


    def socket_path():
        override = os.environ.get("GRAPHCODE_SOCKET")
        if override:
            return os.path.expanduser(override)
        support = os.environ.get("GRAPHCODE_SUPPORT_DIR") or "~/.graphcode"
        support = os.path.expanduser(support)
        if not os.path.isabs(support):
            support = os.path.join(os.path.expanduser("~"), support)
        return os.path.join(support, "graphcoded.sock")


    def bridge_state_path():
        override = os.environ.get("GRAPHCODE_BRIDGE_STATE")
        if override:
            return os.path.expanduser(override)
        support = os.environ.get("GRAPHCODE_SUPPORT_DIR") or "~/.graphcode"
        support = os.path.expanduser(support)
        if not os.path.isabs(support):
            support = os.path.join(os.path.expanduser("~"), support)
        return os.path.join(support, "bridge-state.json")


    def read_bridge_state(path):
        with open(path, "r", encoding="utf-8") as stream:
            state = json.load(stream)
        if not isinstance(state, dict):
            raise ValueError("bridge state is not an object")
        if state.get("schema_version") != 1 or state.get("protocol_version") != 1:
            raise ValueError("unsupported bridge state")
        if state.get("host") != "127.0.0.1":
            raise ValueError("bridge state is not loopback-only")
        try:
            uuid.UUID(state["daemon_instance_id"])
        except (KeyError, TypeError, ValueError):
            raise ValueError("invalid daemon instance")
        generation = state.get("generation")
        port = state.get("port")
        capability = state.get("capability")
        issued = state.get("issued_at")
        expires = state.get("expires_at")
        if (not isinstance(generation, int) or isinstance(generation, bool)
                or generation < 1 or not isinstance(port, int)
                or isinstance(port, bool) or not 1 <= port <= 65535
                or not isinstance(capability, str)
                or len(capability) != 64
                or not all(c in "0123456789abcdef" for c in capability)
                or not isinstance(issued, (int, float))
                or isinstance(issued, bool)
                or not isinstance(expires, (int, float))
                or isinstance(expires, bool)
                or not math.isfinite(issued) or not math.isfinite(expires)
                or expires <= issued):
            raise ValueError("invalid bridge state")
        previous = state.get("previous")
        if previous is not None:
            if (not isinstance(previous, dict)
                    or not isinstance(previous.get("generation"), int)
                    or isinstance(previous.get("generation"), bool)
                    or previous["generation"] < 1
                    or previous["generation"] >= generation
                    or not isinstance(previous.get("capability"), str)
                    or len(previous["capability"]) != 64
                    or not all(c in "0123456789abcdef"
                               for c in previous["capability"])
                    or not isinstance(previous.get("expires_at"), (int, float))
                    or isinstance(previous.get("expires_at"), bool)
                    or not math.isfinite(previous["expires_at"])
                    or previous["expires_at"] <= issued
                    or previous["expires_at"] > expires):
                raise ValueError("invalid previous bridge state")
        if time.time() >= expires:
            raise ValueError("bridge state expired")
        return state


    # Dialling is retried; nothing past the first send is. Nothing has been written when a
    # dial fails, so a redial cannot duplicate a mutation. It matters more here than it
    # does on the Mac: this socket is an ssh forward, so it disappears and comes back
    # whenever the link is re-established, and a fan-out that happened to land in that
    # window used to fail outright.
    DIAL_ATTEMPTS = 4
    ANSWER_TIMEOUT = 10
    DIAL_BACKOFF = (0.05, 0.15, 0.35)
    RETRYABLE_DIAL_ERRNOS = (errno.ECONNREFUSED, errno.ENOENT, errno.EAGAIN, errno.EINTR)


    class Daemon:
        def __init__(self):
            self.is_told = False
            self.graph = None
            problem = None
            for attempt in range(DIAL_ATTEMPTS):
                state_path = bridge_state_path()
                if os.path.exists(state_path):
                    sock = None
                    try:
                        state = read_bridge_state(state_path)
                        sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
                        sock.settimeout(ANSWER_TIMEOUT)
                        sock.connect((state["host"], state["port"]))
                        self.sock = sock
                        self.bridge_state = state
                        self.bridge = True
                        return
                    except (OSError, ValueError) as error:
                        if isinstance(error, ValueError):
                            if os.name == "nt":
                                fail("bridge state is invalid or expired; retry after the "
                                     "host reconnects", EXIT_UNAVAILABLE)
                            try:
                                os.unlink(state_path)
                            except OSError:
                                pass
                        if sock is not None:
                            sock.close()
                        problem = error
                        if os.name == "nt" and getattr(
                                error, "errno", None) not in RETRYABLE_DIAL_ERRNOS:
                            break
                # A Unix socket is a deliberately explicit fallback. Windows hosts
                # cannot use the macOS forwarding path, so a missing or broken bridge
                # state remains unavailable there rather than silently using another
                # transport.
                if os.name != "nt":
                    path = socket_path()
                    if os.path.exists(path):
                        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                        sock.settimeout(ANSWER_TIMEOUT)
                        try:
                            sock.connect(path)
                            self.sock = sock
                            self.bridge_state = None
                            self.bridge = False
                            return
                        except OSError as error:
                            sock.close()
                            problem = error
                            if error.errno not in RETRYABLE_DIAL_ERRNOS:
                                break
                    elif not os.path.exists(state_path):
                        problem = None
                if attempt < DIAL_ATTEMPTS - 1:
                    time.sleep(DIAL_BACKOFF[min(attempt, len(DIAL_BACKOFF) - 1)])
            if problem is None:
                fail("graphcoded isn't reachable -- the ssh forward from the Mac "
                     "may be down; it returns when graphcode there next launches a loop "
                     "on this host.", EXIT_UNAVAILABLE)
            fail("couldn't reach graphcoded: %s" % problem, EXIT_UNAVAILABLE)

        def send(self, command, reply_id=None):
            if reply_id:
                command = dict(command, replyID=reply_id)
            data = json.dumps(command).encode("utf-8")
            if self.bridge:
                data = json.dumps({
                    "capability": self.bridge_state["capability"],
                    "generation": self.bridge_state["generation"],
                    "request": command,
                }).encode("utf-8")
            self.sock.sendall(struct.pack(">I", len(data)) + data)

        def read_exactly(self, count):
            data = b""
            while len(data) < count:
                chunk = self.sock.recv(count - len(data))
                if not chunk:
                    fail("graphcoded closed the connection before answering. The command "
                         "may still have been applied -- check with `graphcode status` "
                         "rather than re-running it.", EXIT_AMBIGUOUS)
                data += chunk
            return data

        def timed_out(self):
            fail("timed out waiting for graphcoded to answer. The command may "
                 "still have been applied -- check with `graphcode status`.",
                 EXIT_AMBIGUOUS)

        def wait_for(self, keys, limit=64):
            for _ in range(limit):
                try:
                    length = struct.unpack(">I", self.read_exactly(4))[0]
                    event = json.loads(self.read_exactly(length).decode("utf-8"))
                except socket.timeout:
                    self.timed_out()
                if isinstance(event, dict) and event.get("ok") is False:
                    error = event.get("error") or "remote bridge refused the request"
                    fail("remote bridge: %s" % error, EXIT_UNAVAILABLE)
                for key in keys:
                    if isinstance(event, dict) and key in event:
                        return key, event[key]
            fail("graphcoded never acknowledged the command", EXIT_AMBIGUOUS)

        def ask(self, command, wanted="graphChanged"):
            # Matches DaemonExchange: the answer to this very command, whatever others change
            # meanwhile. A daemon that does not know replyID does not answer the open with
            # one, and the first graph or error counts, as it always did.
            reply_id = str(uuid.uuid4()).upper()
            deadline = time.monotonic() + ANSWER_TIMEOUT
            self.send(command, reply_id if self.is_told or "openProject" in command else None)
            found = None
            while True:
                left = deadline - time.monotonic()
                if left <= 0:
                    self.timed_out()
                self.sock.settimeout(left)
                key, value = self.wait_for(["reply", wanted, "errorOccurred"])
                if key == wanted:
                    found = value
                    if not self.is_told:
                        return found
                elif key == "errorOccurred":
                    if not self.is_told:
                        fail(self.worded(value["_0"]))
                elif value["id"] == reply_id:
                    outcome = value["_1"]
                    if "received" in outcome:
                        self.is_told = True
                    elif "refused" in outcome:
                        fail(self.worded(outcome["refused"]["_0"]),
                             EXIT_AMBIGUOUS if outcome["refused"].get("isUnknown")
                             else EXIT_USAGE)
                    else:
                        if outcome["accepted"].get("note"):
                            sys.stderr.write("graphcode: %s\n" % outcome["accepted"]["note"])
                        if wanted == "graphChanged":
                            found = found or {"_0": self.graph}
                            found["_0"]["waitsForHost"] = outcome["accepted"].get("waitsForHost")
                        return found

        too_old = None

        def worded(self, reason):
            return self.too_old if self.too_old and reason.startswith("unrecognized command") \
                else reason

        def open_project(self, path):
            self.graph = self.ask({"openProject": {"path": path}})["_0"]
            return self.graph

        def carry_out(self, project, inner):
            return self.ask(graph_command(project, inner))["_0"]

        def mailbox(self, path, query):
            # The read half of every mail verb: posts no longer ride `graphChanged`
            # (only their digest does), so a verb asks for exactly the posts it prints.
            found = self.ask({"mailbox": {"projectPath": path, "query": query}}, "mailbox")
            if found is None:
                fail("graphcoded never answered the mailbox request", EXIT_AMBIGUOUS)
            return found["mailbox"]

        def known_projects(self):
            self.send({"listRecentProjects": {}})
            _, value = self.wait_for(["recentProjectsListed"])
            return [p.get("path") for p in (value["_0"] or []) if p.get("path")]


    def self_node_id():
        name = os.environ.get("ZMX_SESSION", "")
        if not name.startswith(SESSION_PREFIX):
            return None
        try:
            return str(uuid.UUID(name[len(SESSION_PREFIX):])).upper()
        except ValueError:
            return None


    def parse_uuid(raw, name):
        try:
            return str(uuid.UUID(raw)).upper()
        except ValueError:
            fail("invalid value for %s: %s" % (name, raw))


    def parse_flags(arguments):
        flags = {}
        index = 0
        while index < len(arguments):
            argument = arguments[index]
            if not argument.startswith("--"):
                index += 1
                continue
            name = argument[2:]
            if index + 1 < len(arguments) and not arguments[index + 1].startswith("--"):
                flags[name] = arguments[index + 1]
                index += 2
            else:
                flags[name] = ""
                index += 1
        return flags


    # The renderers, ported from GraphcodeCommand: the daemon does the subtraction, the
    # search and the triage (`Mailroom.serve`), and what comes back in a mailbox is
    # exactly what prints -- this only decides the words around it. RemoteCLIShimTests
    # asserts each renderer byte-equal against GraphcodeCommand's, which is the only thing
    # that makes a second copy of it safe to have.
    # Foundation encodes Date as seconds since 2001-01-01, not since the epoch.
    REFERENCE_DATE_OFFSET = 978307200
    # Spelled out rather than left to strftime("%b"), which follows the remote host's
    # LC_TIME; the Swift side pins en_US_POSIX.
    MONTH_ABBREVIATIONS = ("Jan", "Feb", "Mar", "Apr", "May", "Jun",
                           "Jul", "Aug", "Sep", "Oct", "Nov", "Dec")
    EM_DASH = "\u2014"
    ELLIPSIS = "\u2026"
    HEADLINE_BUDGET = 80


    def board_digest(graph):
        # What the snapshot says about the room in place of the room -- or, from a daemon
        # that still ships posts, the same two numbers read off them (LoopGraph.boardDigest).
        digest = graph.get("mailroomDigest")
        if digest is not None:
            return digest
        posts = graph.get("mailroom") or []
        return {"count": len(posts), "latestID": posts[-1].get("id", 0) if posts else 0}


    def mailroom_cursor(graph, reader):
        # (cursor, the graph knows this reader). The distinction is the status line's: a
        # foreign or stale id gets the plain count, never "0 unread for you".
        for node in graph.get("nodes") or []:
            if str(node.get("id") or "").upper() == reader:
                return node.get("lastMailroomRead"), True
        return None, False


    def post_stamp(at):
        moment = time.localtime((at or 0) + REFERENCE_DATE_OFFSET)
        return "%s %d, %02d:%02d" % (MONTH_ABBREVIATIONS[moment.tm_mon - 1],
                                     moment.tm_mday, moment.tm_hour, moment.tm_min)


    def render_post(post):
        # Presence, not truthiness: Swift maps over the Optional, so a post whose topic
        # is the empty string renders " ()". The daemon refuses one today; matching the
        # Optional exactly is what keeps that a daemon rule rather than a second rule
        # this renderer would have to be re-audited against if it ever moved.
        topic = (" (%s)" % post["topic"]) if post.get("topic") is not None else ""
        return "#%s%s from %s at %s %s %s" % (
            post.get("id"), topic, post.get("author"), post_stamp(post.get("at")),
            EM_DASH, post.get("body") or "")


    def grapheme_clusters(text):
        # Swift measures and slices a String in extended grapheme clusters, Python in
        # code points, so `text[:80]` would cut a headline early -- 15 characters into a
        # body of decomposed accents, where the Mac cuts at 30 -- and could land between
        # a base character and its combining mark, ending the line on a mangled glyph.
        # This is UAX #29 reduced to the joins that actually reach a note: combining
        # marks, ZWJ sequences, variation selectors, skin-tone modifiers and flags. The
        # parity test drives each of them through both renderers.
        clusters = []
        joining = False
        flag_open = False
        for character in text:
            code = ord(character)
            regional = 0x1F1E6 <= code <= 0x1F1FF
            zero_width_joiner = code == 0x200D
            extends = (unicodedata.category(character) in ("Mn", "Mc", "Me")
                       or 0xFE00 <= code <= 0xFE0F
                       or 0xE0100 <= code <= 0xE01EF
                       or 0x1F3FB <= code <= 0x1F3FF)
            attaches = extends or zero_width_joiner or joining or (regional and flag_open)
            if clusters and attaches:
                clusters[-1] += character
            else:
                clusters.append(character)
            joining = zero_width_joiner
            flag_open = regional and not flag_open
        return clusters


    def render_headline(post):
        full = render_post(post).replace("\n", " ")
        clusters = grapheme_clusters(full)
        if len(clusters) <= HEADLINE_BUDGET:
            return full
        return "".join(clusters[:HEADLINE_BUDGET]) + ELLIPSIS


    MAX_NOTICES = 200
    MAX_LETTERS = 200


    def render_board(mailbox, project, unread, headlines=False, search=None):
        posts = mailbox.get("posts") or []
        pruned = mailbox.get("prunedUnread") or 0
        if not posts:
            if search:
                if unread:
                    return "no unread posts match '%s'" % search
                return "no posts match '%s'" % search
            if not unread:
                return ("the room is empty %s post one: graphcode mail post "
                        "<project-path> <notice%s>" % (EM_DASH, ELLIPSIS))
            if pruned > 0:
                return ("no unread posts %s but %d landed since your last inbox and were "
                        "pruned before you read them; the room keeps %d notices and %d "
                        "letters, read it more often" % (EM_DASH, pruned, MAX_NOTICES,
                                                         MAX_LETTERS))
            return "no unread posts"
        trimmed = bool(mailbox.get("bodiesTrimmed"))
        triaged = trimmed and not headlines
        label = "mailroom, unread" if unread else "mailroom"
        header = "%s %s: %d post%s" % (project.get("name", "?"), label, len(posts),
                                       "" if len(posts) == 1 else "s")
        if triaged:
            header += (" %s headlines only, that is a lot to read at once. Full text: "
                       "graphcode mail read %s <post-id>"
                       % (EM_DASH, project.get("path", "")))
        lines = [header]
        for post in posts:
            lines.append("  " + (render_headline(post) if headlines or trimmed
                                 else render_post(post)))
        if unread and pruned > 0:
            lines.append("  %d post%s landed since your last inbox and %s pruned before you "
                         "read %s %s the room keeps %d notices and %d letters; read it more "
                         "often" % (pruned, "" if pruned == 1 else "s",
                                    "was" if pruned == 1 else "were",
                                    "it" if pruned == 1 else "them", EM_DASH,
                                    MAX_NOTICES, MAX_LETTERS))
        remaining = mailbox.get("remaining") or 0
        if remaining > 0:
            lines.append("  %d more unread past #%s %s run the same command again for the "
                         "next page" % (remaining, mailbox.get("highestDeliveredID") or 0,
                                        EM_DASH))
        return "\n".join(lines)


    def iso8601(at):
        moment = time.gmtime((at or 0) + REFERENCE_DATE_OFFSET)
        return "%04d-%02d-%02dT%02d:%02d:%02dZ" % (
            moment.tm_year, moment.tm_mon, moment.tm_mday,
            moment.tm_hour, moment.tm_min, moment.tm_sec)


    def encoded_post(post):
        # What JSONEncoder makes of a MailroomPost: absent rather than null for the
        # optionals, ISO-8601 for the date, and `kind` defaulted the way the hand-written
        # decoder defaults it for boards saved before records had their own quota.
        encoded = {"id": post.get("id"), "at": iso8601(post.get("at")),
                   "author": post.get("author"), "body": post.get("body"),
                   "kind": post.get("kind") or "note"}
        if post.get("authorID") is not None:
            encoded["authorID"] = post["authorID"]
        if post.get("topic") is not None:
            encoded["topic"] = post["topic"]
        # Always sent by a daemon that knows the flag; one that predates it says nothing,
        # and neither does this.
        if post.get("wasWritten") is not None:
            encoded["wasWritten"] = post["wasWritten"]
        return encoded


    def render_board_json(mailbox):
        board = {"posts": [encoded_post(post) for post in (mailbox.get("posts") or [])]}
        if mailbox.get("lastRead") is not None:
            board["lastRead"] = mailbox["lastRead"]
        if (mailbox.get("remaining") or 0) > 0:
            board["remaining"] = mailbox["remaining"]
        if (mailbox.get("prunedUnread") or 0) > 0:
            board["prunedUnread"] = mailbox["prunedUnread"]
        # Swift's JSONEncoder escapes forward slashes and emits non-ASCII raw; json.dumps
        # does neither by default. `/` cannot occur outside a string in JSON, so escaping
        # the dumped text wholesale is exact. A body carrying a path or a URL is what makes
        # this visible, which is why the parity fixture has one.
        encoded = json.dumps(board, sort_keys=True, separators=(",", ":"), ensure_ascii=False)
        return encoded.replace("/", "\\/")


    def mailroom_status_line(graph, reader):
        digest = board_digest(graph)
        count = digest.get("count") or 0
        if not count:
            return None
        plural = "" if count == 1 else "s"
        cursor, known = mailroom_cursor(graph, reader) if reader else (None, False)
        if not known:
            return "mailroom: %d post%s" % (count, plural)
        unread = (digest.get("latestID") or 0) > (cursor or 0)
        return "mailroom: %d post%s, %s" % (
            count, plural, "unread mail for you" if unread else "nothing unread for you")


    def render_posted(graph, topic):
        latest = board_digest(graph).get("latestID") or 0
        if not latest:
            return "posted"
        spelled = (topic or "").strip().lower()
        return "posted #%s%s" % (latest, (" (%s)" % spelled) if spelled else "")


    def render(graph):
        project = graph.get("project") or {}
        lines = [str(project.get("name", "?"))]
        nodes = graph.get("nodes") or []
        if not nodes:
            lines.append("  no loops yet")
        for node in nodes:
            state = node.get("state")
            if isinstance(state, dict):
                state = next(iter(state), "?")
            lines.append("  %s  %s  %s  %s" % (
                node.get("id"), state, node.get("loopType"), node.get("title")))
        # The board rides last: one line, only when there is anything on it, so a
        # project that never touched the Mailroom renders as it always did. This is
        # the cheap "is there mail I should care about" check the briefing sends every
        # loop to `status` for, and the snapshot already holds everything it needs.
        board = mailroom_status_line(graph, self_node_id())
        if board:
            lines.append("  " + board)
        return "\n".join(lines)


    def done_report(graph, node_id):
        # The Swift CLI's words for the same outcome (graphcode-cli main.swift).
        stack = list(graph.get("nodes") or [])
        while stack:
            node = stack.pop()
            stack.extend((node.get("subGraph") or {}).get("nodes") or [])
            if str(node.get("id", "")).lower() != str(node_id).lower():
                continue
            state = node.get("state")
            if isinstance(state, dict):
                state = next(iter(state), "?")
            if state in ("succeeded", "failed", "stalled", "stopped"):
                return "resolved: %s" % state
            if node.get("pendingCompletion"):
                return "held: resolves when the loops it created have resolved"
            if ((node.get("goal") or {}).get("predicate") or "").strip():
                return "reported: the goal's predicate decides"
            return "not resolved: %s" % state
        return "reported"


    def graph_command(project, command):
        return {"graphCommand": {"projectPath": project, "command": command}}


    def normalized(path):
        parts = []
        for segment in path.split("/"):
            if not segment or segment == ".":
                continue
            if segment == "..":
                if parts:
                    parts.pop()
                continue
            parts.append(segment)
        return "/" + "/".join(parts)


    def remote_parts(project):
        # (host, path) for a project this daemon reaches over ssh, else (None, None).
        for scheme in ("ssh://", "codespace://"):
            if project.startswith(scheme):
                rest = project[len(scheme):]
                separator = rest.find("/")
                if separator < 1:
                    return None, None
                authority = rest[:separator].split("@")[-1].split(":")[0]
                return authority, normalized(rest[separator:])
        return None, None


    def this_host_names():
        names = [os.environ.get("CODESPACE_NAME", "")]
        try:
            names.append(os.uname().nodename)
        except Exception:
            pass
        return [name for name in names if name]


    def resolve_project(daemon, project):
        # A path spelled the way *this host* sees it -- the session's working directory,
        # its worktree -- named as the project it belongs to. The Mac keys graphs by the
        # ssh:// or codespace:// URI, and opening one is create-if-missing, so a local
        # spelling used to add a second project with the same name and put the loops in
        # there rather than in the graph the human is watching.
        if not project.startswith("/"):
            return project
        here = normalized(project)
        matches = []
        for known in daemon.known_projects():
            host, path = remote_parts(known)
            if path is None:
                continue
            if here == path or here.startswith(path.rstrip("/") + "/"):
                matches.append((known, host))
        if not matches:
            return project
        if len(matches) > 1:
            local = this_host_names()
            preferred = [match for match in matches if match[1] in local]
            if len(preferred) != 1:
                fail("%s is inside more than one project graphcode knows (%s). Name the "
                     "one you mean -- your briefing states it exactly."
                     % (project, ", ".join(sorted(match[0] for match in matches))))
            matches = preferred
        resolved = matches[0][0]
        sys.stderr.write("graphcode: %s is this host's path for %s\n" % (project, resolved))
        return resolved


    def run_and_print(project, inner=None, note=None):
        daemon = Daemon()
        project = resolve_project(daemon, project)
        before = graph = daemon.open_project(project)
        if inner is not None:
            graph = daemon.carry_out(project, inner)
        print(render(graph))
        words = note(before, graph) if note else None
        if words:
            print(words)


    def restart_note(node_id):
        # The Swift CLI's words (GraphcodeCommand.restartNote).
        def find(graph):
            nodes = graph.get("nodes") or []
            return next((n for n in nodes if str(n.get("id", "")).lower() == node_id.lower()), {})

        def note(before, after):
            node = find(after)
            if node.get("loopType") not in ("sketch", "turnBased"):
                return None
            if (node.get("sessionRestarts") or 0) <= (find(before).get("sessionRestarts") or 0):
                return None
            if node.get("backend") == "nod":
                return (
                    "%s is starting again and goes on with the same conversation. Nothing was sent "
                    "to it. If it does not come back, open it in GraphCode, or run on the Mac: "
                    'graphcode node open "%s" %s'
                    % (node.get("title"), after["project"]["path"], node["id"])
                )
            return (
                "The session of %s has ended. If its pane is open in GraphCode, it comes back "
                "there by itself. If not, open it there, or run on the Mac: "
                'graphcode node open "%s" %s'
                % (node.get("title"), after["project"]["path"], node["id"])
            )

        return note


    def waiting_line(graph):
        # Matches GraphcodeCommand.renderWaiting: set only for a message or post that is
        # saved for a machine that cannot be reached.
        host = graph.get("waitsForHost")
        if host:
            return ("saved %s waiting for %s, it goes out when that machine can be reached"
                    % (EM_DASH, host))
        return None


    def run_with_verdict(project, inner, acknowledgement):
        daemon = Daemon()
        project = resolve_project(daemon, project)
        daemon.open_project(project)
        graph = daemon.carry_out(project, inner)
        print(waiting_line(graph) or acknowledgement)


    def run_and_report(project, inner, report):
        # `run_with_verdict` with the acknowledgement computed from the graph that comes
        # back rather than fixed in advance -- what `mail post` needs to name the
        # sequence number the note landed at.
        daemon = Daemon()
        project = resolve_project(daemon, project)
        daemon.open_project(project)
        graph = daemon.carry_out(project, inner)
        print(waiting_line(graph) or report(graph))


    def folded_title(raw):
        # The one-word CamelCase shape every loop name has -- LoopName.folded on the Mac.
        words = []
        for word in raw.split():
            start, end = 0, len(word)
            while start < end and not word[start].isalnum():
                start += 1
            while end > start and not word[end - 1].isalnum():
                end -= 1
            if end > start:
                words.append(word[start].upper() + word[start + 1:end])
        return "".join(words) or raw.strip()


    def make_draft(flags):
        if not flags.get("title"):
            fail("missing --title")
        if not flags.get("type"):
            fail("missing --type")
        types = {"main": "sketch", "sketch": "sketch",
                 "turn": "turnBased", "turnBased": "turnBased",
                 "goal": "goalBased", "goalBased": "goalBased",
                 "time": "timeBased", "timeBased": "timeBased",
                 "composite": "proactive", "proactive": "proactive"}
        if flags["type"] not in types:
            fail("invalid value for --type: %s" % flags["type"])
        loop_type = types[flags["type"]]
        required = {"turnBased": "prompt", "goalBased": "goal", "timeBased": "prompt"}
        needed = required.get(loop_type)
        if needed and not flags.get(needed):
            fail("a %s loop needs --%s" % (flags["type"], needed))
        draft = {
            "id": str(uuid.uuid4()).upper(),
            "title": folded_title(flags["title"]),
            "loopType": loop_type,
            "pausesBeforeWritesOnly": False,
        }
        if flags.get("check"):
            draft["checkDescription"] = flags["check"]
        if flags.get("prompt"):
            draft["triggerPrompt"] = flags["prompt"]
            if loop_type in ("turnBased", "sketch"):
                draft["firstInstruction"] = flags["prompt"]
            if loop_type == "sketch":
                draft["startsAtOnce"] = True
        if flags.get("goal"):
            direction = flags.get("direction", "maximize")
            if direction not in ("minimize", "maximize"):
                fail("invalid value for --direction: %s" % direction)
            goal = {"summary": flags["goal"], "pollIntervalSeconds": 60,
                    "metricDirection": direction}
            if flags.get("predicate"):
                goal["predicate"] = flags["predicate"]
            if flags.get("metric"):
                goal["metricCommand"] = flags["metric"]
            draft["goal"] = goal
        if flags.get("backend"):
            if flags["backend"] not in ("claudeCode", "copilotCLI", "codex", "openCode", "pi",
                                         "antigravity", "nod"):
                fail("invalid value for --backend: %s" % flags["backend"])
            draft["backend"] = flags["backend"]
        is_nod = draft.get("backend") == "nod"
        for flag in ("provider", "level"):
            if flag in flags and not is_nod:
                fail("--%s is only for loops with GraphCode Nod: add --backend nod" % flag)
            if flag in flags and not flags[flag]:
                fail("missing a value for --%s" % flag)
        if flags.get("model"):
            if flags["model"] in ("fast", "standard", "capable"):
                draft["modelTier"] = flags["model"]
            elif not is_nod:
                fail("invalid value for --model: %s" % flags["model"])
        creator = self_node_id()
        if creator:
            draft["createdBy"] = creator
        return draft


    def nod_wish(flags, draft):
        if draft.get("backend") != "nod":
            return None
        exact = flags.get("model") and "modelTier" not in draft
        if not (exact or flags.get("provider") or flags.get("level")):
            return None
        wish = {"loopType": draft["loopType"]}
        for name in ("provider", "model", "level"):
            if flags.get(name):
                wish[name] = flags[name]
        return wish


    def nod_models(project, wish=None):
        daemon = Daemon()
        project = resolve_project(daemon, project)
        daemon.open_project(project)
        request = {"projectPath": project}
        if wish:
            request["wish"] = wish
        daemon.too_old = ("this graphcoded is too old to choose a provider, an exact model or a "
                          "level. Update GraphCode. Nothing was created")
        return daemon.ask({"nodModels": request}, "nodModels")["_0"]


    def render_models(answer):
        lines = []
        for provider in answer["providers"]:
            signed_in = {True: "signed in", False: "not signed in"}.get(
                provider.get("isSignedIn"), "sign-in unknown")
            notes = ["default"] if provider["isDefault"] else []
            notes.append(provider.get("problem") or signed_in)
            lines.append("%s  %s (%s)" % (provider["id"], provider["name"], ", ".join(notes)))
            if provider.get("note"):
                lines.append("  " + provider["note"])
            for model in provider["models"]:
                levels = model.get("levels")
                lines.append("  %s%s" % (
                    model["id"], "  [%s]" % " ".join(levels) if levels else ""))
            for model in provider.get("switchedOff") or []:
                lines.append("  %s  (switched off for your account)" % model["id"])
        return "\n".join(lines)


    def choose_model(project, draft, wish):
        answer = nod_models(project, wish)
        if answer.get("refusal"):
            fail("node creation refused: %s" % answer["refusal"])
        if not answer.get("pick"):
            fail("graphcoded named no model")
        for warning in answer.get("warnings") or []:
            sys.stderr.write("graphcode: %s\n" % warning)
        draft["nodPick"] = answer["pick"]
        draft.pop("modelTier", None)


    HELP_FLAGS = ("--help", "-h")


    def wants_help(arguments):
        # `--help` standing where an argument was expected asks for help, rather than being
        # the parse error that missing argument would otherwise be. Only ever checked
        # before a positional is consumed: the trailing words of send/memo are the message
        # itself, where `--help` is text somebody may well want to transmit.
        return bool(arguments) and arguments[0] in HELP_FLAGS


    MAILROOM_FLAGS = {
        "post": ("topic",),
        "inbox": ("headlines", "mark", "json", "full"),
        "sync": ("headlines", "mark", "json", "full"),
        "read": (),
        "list": ("search", "json"),
        "watch": ("topic", "off"),
    }


    def mailroom_post_id(raw):
        # One-based by construction -- the daemon's ids start at 1 -- so "-7" is a typo,
        # never a post, and says so here rather than at the lookup.
        digits = raw[1:] if raw[:1] in ("+", "-") else raw
        if digits and all(character in "0123456789" for character in digits):
            value = int(raw)
            if value >= 1:
                return value
        fail("invalid value for post-id: %s" % raw)


    def mailroom(arguments):
        # Parsed in GraphcodeCommand.parseMailroom's order -- subcommand, project path,
        # help anywhere, then the flags that subcommand allows -- so a mistyped flag is
        # refused here rather than silently ignored on the way to the daemon.
        if not arguments:
            fail("missing mail subcommand")
        subverb = arguments.pop(0)
        if wants_help(arguments):
            print(HELP)
            return
        if not arguments or arguments[0].startswith("--"):
            fail("missing project-path")
        project = arguments.pop(0)
        if any(argument in HELP_FLAGS for argument in arguments):
            print(HELP)
            return
        if subverb not in MAILROOM_FLAGS:
            fail("unknown command: mail %s" % subverb)
        for argument in arguments:
            if argument.startswith("--") and argument[2:] not in MAILROOM_FLAGS[subverb]:
                fail("unknown option: %s" % argument)
        flags = parse_flags(arguments)

        if subverb == "post":
            # The note is joined argv words, the node send/memo bargain. A trailing
            # `--topic` with no value goes with the flag: it was never the note's text.
            words = list(arguments)
            if "--topic" in words:
                index = words.index("--topic")
                del words[index:index + 2]
            text = " ".join(words).strip()
            if not text:
                fail("missing note")
            payload = {"text": text, "topic": flags.get("topic"), "from": self_node_id()}
            run_and_report(project, {"mailroomPost": payload},
                           lambda graph: render_posted(graph, flags.get("topic")))
            return

        if subverb in ("inbox", "sync"):
            reader = self_node_id()
            if not reader:
                fail("mail inbox needs a loop identity %s run it from inside a loop's "
                     "session ($ZMX_SESSION); a human reading the board wants `graphcode "
                     "mail list`" % EM_DASH)
            daemon = Daemon()
            project = resolve_project(daemon, project)
            graph = daemon.open_project(project)
            headlines = "headlines" in flags
            full = "full" in flags
            if "mark" in flags:
                # Everything marked read, nothing printed -- still page by page through
                # the mailbox, since a cursor only moves through mail handed over.
                mailbox = None
                while True:
                    mailbox = daemon.mailbox(project, {
                        "selection": {"unread": {"reader": reader}},
                        "fullBodies": False, "advanceCursor": True})
                    if not (mailbox.get("remaining") or 0) > 0:
                        break
                highest = mailbox.get("highestDeliveredID")
                if highest is not None:
                    print("marked read up to #%d" % highest)
                elif not ((mailbox.get("digest") or {}).get("latestID") or 0):
                    print("marked read %s the room is empty" % EM_DASH)
                else:
                    print("marked read %s nothing was unread" % EM_DASH)
                return
            # One request does both halves: a page of unread posts, and the cursor moved
            # to the highest one in that page in the same daemon turn. Bodies are the
            # room's call unless a flag insists (MailboxQuery.fullBodies).
            query = {"selection": {"unread": {"reader": reader}}, "advanceCursor": True}
            if "json" in flags or full:
                query["fullBodies"] = True
            elif headlines:
                query["fullBodies"] = False
            mailbox = daemon.mailbox(project, query)
            if "json" in flags:
                print(render_board_json(mailbox))
            else:
                print(render_board(mailbox, graph.get("project") or {}, True,
                                   headlines=headlines))
            return

        if subverb == "read":
            if not arguments or arguments[0].startswith("--"):
                fail("missing post-id")
            post_id = mailroom_post_id(arguments[0])
            daemon = Daemon()
            project = resolve_project(daemon, project)
            daemon.open_project(project)
            mailbox = daemon.mailbox(project, {"selection": {"post": {"id": post_id}}})
            for post in mailbox.get("posts") or []:
                print(render_post(post))
                return
            fail("no post #%d on this board %s `graphcode mail list %s` shows the "
                 "ids that exist" % (post_id, EM_DASH, project))

        if subverb == "list":
            daemon = Daemon()
            project = resolve_project(daemon, project)
            graph = daemon.open_project(project)
            query = {"selection": {"board": {}}, "fullBodies": True}
            if flags.get("search"):
                query["search"] = flags["search"]
            mailbox = daemon.mailbox(project, query)
            if "json" in flags:
                print(render_board_json(mailbox))
            else:
                print(render_board(mailbox, graph.get("project") or {}, False,
                                   search=flags.get("search")))
            return

        watcher = self_node_id()
        if not watcher:
            fail("mail watch needs a loop identity %s run it from inside a loop's "
                 "session ($ZMX_SESSION); the mail is delivered to the loop that watches"
                 % EM_DASH)
        on = "off" not in flags
        topic = flags.get("topic")
        if not on:
            acknowledgement = "stopped watching"
        elif topic is None:
            acknowledgement = ("watching all posts %s they are typed in when the loop goes "
                               "idle" % EM_DASH)
        else:
            acknowledgement = ("watching '%s' %s matching posts are typed in when the loop "
                               "goes idle" % (topic, EM_DASH))
        run_with_verdict(project, {"mailroomWatch": {"on": on, "topic": topic,
                                                        "from": watcher}}, acknowledgement)

    def main(arguments):
        if not arguments or arguments[0] in ("help", "-h", "--help"):
            print(HELP)
            return
        verb = arguments.pop(0)
        if wants_help(arguments):
            print(HELP)
            return
        if verb == "projects":
            daemon = Daemon()
            daemon.send({"listRecentProjects": {}})
            _, value = daemon.wait_for(["recentProjectsListed"])
            projects = value["_0"]
            if not projects:
                print("no projects yet")
            for project in projects:
                print("%s  %s" % (project.get("name"), project.get("path")))
            return
        if verb == "status":
            if not arguments:
                fail("missing project-path")
            run_and_print(arguments[0])
            return
        if verb == "models":
            if not arguments or arguments[0].startswith("--"):
                fail("missing project-path")
            answer = nod_models(arguments[0])
            if "--json" in arguments:
                print(json.dumps(answer["providers"], indent=2, sort_keys=True,
                                 ensure_ascii=False))
            else:
                print(render_models(answer))
            return
        if verb in ("mail", "mailroom", "artifactory"):
            mailroom(arguments)
            return
        if verb != "node":
            fail("unknown or Mac-only command: %s (see `graphcode help`)" % verb)
        if len(arguments) < 2:
            fail("missing node subcommand or project-path")
        subverb = arguments.pop(0)
        if wants_help(arguments):
            print(HELP)
            return
        project = arguments.pop(0)
        if subverb == "create":
            flags = parse_flags(arguments)
            if "help" in flags:
                print(HELP)
                return
            draft = make_draft(flags)
            wish = nod_wish(flags, draft)
            if wish:
                choose_model(project, draft, wish)
            create = {"createNode": {"_0": draft}}
            if flags.get("into"):
                into = parse_uuid(flags["into"], "--into")
                create = {"subGraphCommand": {"nodeID": into, "command": create}}
            run_and_print(project, create)
            return
        if subverb not in ("stop", "restart", "delete", "send", "memo", "done"):
            fail("node %s runs from the Mac's own shell, not from a remote host" % subverb)
        if not arguments:
            fail("missing node-id")
        node_id = parse_uuid(arguments.pop(0), "node-id")
        if subverb == "stop":
            run_and_print(project, {"stopNode": {"_0": node_id}})
        elif subverb == "restart":
            run_and_print(project, {"restartNode": {"_0": node_id}}, restart_note(node_id))
        elif subverb == "delete":
            run_and_print(project, {"deleteNode": {"_0": node_id}})
        elif subverb == "done":
            payload = {"_0": node_id}
            result = " ".join(arguments).strip()
            if result:
                payload["result"] = result
            sender = self_node_id()
            if sender:
                payload["from"] = sender
            run_and_report(project, {"completeNode": payload},
                           lambda graph: done_report(graph, node_id))
        else:
            follow_up = False
            if subverb == "send" and arguments and arguments[0] == "--follow-up":
                follow_up = True
                arguments.pop(0)
            text = " ".join(arguments).strip()
            if not text:
                fail("missing %s" % ("message" if subverb == "send" else "note"))
            payload = {"_0": node_id, "text": text}
            sender = self_node_id()
            if sender:
                payload["from"] = sender
            if subverb == "send":
                if follow_up:
                    payload["followUp"] = True
                run_with_verdict(project, {"messageNode": payload},
                                 "accepted — typed in when the loop next goes idle"
                                 if follow_up else "accepted — typing it in now")
            else:
                run_with_verdict(project, {"memoNode": payload}, "noted")


    main(sys.argv[1:])
    """#
}

/// Payloads that ride a dial's stdin rather than its command line.
///
/// sshd hands the remote command to the login shell as one `-c` argument, and Linux
/// refuses any single argument over 128 KiB (`MAX_ARG_STRLEN`) with E2BIG before a byte
/// of it runs. The daemon's ensure carried the CLI shim, the briefing (twice, for
/// Copilot) and the loop's wake digest inline, so the loops with the most memory crossed
/// it: their ensure failed before the first dial-log fragment, every sweep, and after a
/// reboot their panes waited on graphcoded forever. Spooled, the command line holds
/// only a byte count and digest per payload, whatever the loop remembers.
///
/// The stdin is the daemon's PTY in canonical mode (`PTYProcessSession`), which drops a
/// line past `MAX_CANON` — 1024 bytes on macOS — so each payload travels as base64
/// wrapped at 76 columns, which the installer's decode skips over.
public final class RemotePayloadSpool {
  private var chunks: [Data] = []

  public init() {}

  /// Registers `text` and returns the shell expression naming the file it lands in.
  func reference(for text: String) -> String {
    var wrapped = ""
    var line = Substring(text)
    while !line.isEmpty {
      wrapped += String(line.prefix(76)) + "\n"
      line = line.dropFirst(76)
    }
    chunks.append(Data(wrapped.utf8))
    return "$gc_pl\(chunks.count - 1)"
  }

  /// Everything the dial must write to its stdin, in the order the prelude reads it.
  public var input: Data { chunks.reduce(Data(), +) }

  /// Reads each payload off stdin into its own temporary file, verifying length and
  /// digest — a short or garbled read leaves the file empty, which the installer then
  /// reports as a failed delivery in the host's dial log. Then stdin is closed, so
  /// nothing later in the script can block on a stream that never ends. The alarm
  /// bounds a dial whose input never arrives.
  var prelude: String? {
    guard !chunks.isEmpty else { return nil }
    let names = chunks.indices.map { "gc_pl\($0)" }
    let program = """
      import hashlib,signal,sys
      signal.alarm(60)
      a=sys.argv[1:]
      for i in range(0,len(a),3):
       n=int(a[i+1]); d=sys.stdin.buffer.read(n)
       ok=len(d)==n and hashlib.sha256(d).hexdigest()==a[i+2]
       open(a[i],"wb").write(d if ok else b"")
      """
    let specs = zip(names, chunks).map { name, chunk in
      "\"$\(name)\" \(chunk.count) \(GraphcodeSHA256.hex(chunk))"
    }
    return names.map { "\($0)=$(mktemp)" }.joined(separator: " && ")
      + " && python3 -c \(RemoteProjectLocation.shellQuoted(program)) "
      + specs.joined(separator: " ") + " 2>/dev/null; exec </dev/null; "
  }

  var cleanup: String {
    "rm -f " + chunks.indices.map { "\"$gc_pl\($0)\"" }.joined(separator: " ")
  }
}
