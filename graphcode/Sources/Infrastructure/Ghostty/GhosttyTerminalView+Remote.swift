import Foundation
import GraphcodeKit

/// The remote half of `GhosttyTerminalView`: the ssh dial a surface runs when its
/// project lives on another machine, and the reconnect behaviour that keeps it alive
/// across network drops and host reboots.
extension GhosttyTerminalView {
  /// Only an agent surface: a plain remote shell has no composer for a path to land in,
  /// and an agent surface's id is its loop's (`TerminalLayout`), which names the folder
  /// the image goes to.
  var remoteImagePasteTarget: RemoteImagePasteTarget? {
    guard launchesClaudeCode, let projectPath, let location = remoteLocation else { return nil }
    return RemoteImagePasteTarget(projectPath: projectPath, nodeID: surfaceID, host: location.host)
  }

  /// The argv for a surface whose project is remote: a local `/bin/sh` reconnect loop
  /// (`SSHReconnectLoop`) around the `ssh -t … zmx attach` dial — both kinds: an agent
  /// surface joins (or, when it owns the launch, creates) the loop's session on the
  /// remote host — see `remoteAgentScripts` for who owns what — and a plain shell opens
  /// a remote shell in the repository, which is the shell a remote project's extra tabs
  /// should give you.
  ///
  /// The opening prompt cannot ride in through the local environment the way it does
  /// locally: sshd does not accept arbitrary client env. It is assigned inside the
  /// remote command instead, single-quote-escaped, where the session's shell — spawned
  /// by remote zmx under this very process — inherits it and expands the same
  /// `"$GRAPHCODE_TRIGGER_PROMPT"` reference the local path uses.
  ///
  /// A plain shell's reconnect is the same create-or-attach as its connect — it has no
  /// side effect to guard. An agent surface's reconnect is `remoteAgentScripts`'s
  /// second script; see there for the session-gone split it makes.
  func remoteCommand(
    at location: RemoteProjectLocation, settings: GraphcodeSettings,
    list: DelegatedProjects = DelegatedProjects()
  ) -> [String] {
    RemoteProjectLocation.prepareControlSocketDirectory()
    let scripts =
      list.nameOnHost(location).map { hostScripts(project: $0, at: location) }
      ?? launchScripts(at: location, settings: settings)
    let connect = location.sshCommandLine(
      remoteCommand: location.remoteLoginShellCommand(scripts.connect), interactive: true)
    let reconnect = location.sshCommandLine(
      remoteCommand: location.remoteLoginShellCommand(scripts.reconnect), interactive: true)
    let stamp = ZmxSessionLauncher.redialStamp(for: location)
    try? FileManager.default.createDirectory(
      at: stamp.deletingLastPathComponent(), withIntermediateDirectories: true)
    guard location.isCodespace else {
      return [
        "/bin/sh", "-c",
        SSHReconnectLoop.script(connect: connect, reconnect: reconnect, redialStamp: stamp.path),
      ]
    }
    return [
      "/bin/sh", "-c",
      SSHReconnectLoop.codespaceScript(
        connect: connect, reconnect: reconnect,
        pauseMarker: CodespaceDialBreaker.reconnectMarker(for: location).path,
        redialStamp: stamp.path),
    ]
  }

  private func launchScripts(
    at location: RemoteProjectLocation, settings: GraphcodeSettings
  ) -> (connect: String, reconnect: String) {
    let quoted = RemoteProjectLocation.shellQuoted
    let delivery =
      ZmxSessionLauncher.remoteDeliveryScript(
        forNode: nil, backend: backend, at: location, settings: settings
      )
      .map { $0 + "; " } ?? ""
    let agentScripts =
      launchesClaudeCode
      ? remoteAgentScripts(delivery: delivery, at: location, settings: settings) : nil
    // A plain shell — and a backend graphcode can't launch — is create-or-attach both
    // times: there is no agent pass to accidentally run twice.
    let shell =
      delivery + "cd \(quoted(location.remotePath)) && "
      + ZmxSessionLauncher.quotedCommand(["zmx", "attach", sessionName])
    return (agentScripts?.connect ?? shell, agentScripts?.reconnect ?? shell)
  }

  /// An agent surface's connect and reconnect scripts, built from fragments computed
  /// once so the two dials cannot drift apart on preparation.
  ///
  /// Both dials open the same way (`reattachOrRetry`): `zmx get` exits 0 for a live
  /// session and 1 for a missing one — the same existence probe the daemon's ensure
  /// uses. A live session is reattached (refreshing the boot marker, so a survived
  /// reboot cannot poison a later verdict). Any exit but the explicit 1 says nothing
  /// about the session — `command not found` while the host boots, a broken login shell
  /// after wake — so it exits 255, the one code the outer loop retries.
  ///
  /// The connect used to be a bare create-or-attach carrying the goal prompt, which
  /// held only while one surface process survived a whole outage: surfaces are
  /// LRU-retained (`SurfaceRetentionPolicy`) and every rebuild — a screen switch, an
  /// app relaunch, reopening the loop — dialed connect again. Rebuilt while the remote
  /// host's reboot had the session down, that dial re-ran the goal from scratch and
  /// its `SessionStart` hook rebanked the fresh ID over the one holding the work,
  /// racing the very restore `graphcoded` was making. So a missing session now takes
  /// the same ownership split on *both* dials:
  ///
  /// - An **unattended** loop (time- or goal-based) is `graphcoded`'s to (re)start: its
  ///   ensure runs at node creation, at graph load, and every liveness sweep, with the
  ///   banked resume ID under `RemoteEnsureGate`. The pane only announces and keeps
  ///   dialing; the moment the daemon has the session, the reattach branch picks it up.
  ///   A loop the daemon will never restore — resolved, killed — leaves the pane at
  ///   that banner until the human closes it: visibly waiting, never silently
  ///   relaunching.
  /// - An **attended** loop (turn-based, or a sketch — `LoopType.runsUnattended`) has
  ///   no other restorer — the daemon deliberately never starts one — so the pane
  ///   restores it itself: `restoreScript`, whose fresh
  ///   fall-through is also the legitimate first launch of a loop nothing has banked
  ///   an ID for. Only the connect writes the boot marker on that create
  ///   (`freshPrefix`); the reconnect's restore runs behind a *proven* reboot and
  ///   deliberately leaves the marker alone — see `restoreScript`.
  ///
  /// The reconnect additionally splits a missing session on the boot marker
  /// (`RemoteBootMarker`): the same boot (or nothing to compare) means the loop
  /// finished while disconnected — recreating it would launch a second agent pass
  /// behind the human's back, so the pane closes with a notice, exactly as it always
  /// has. Not when another machine runs the project now: its daemon may only be replacing
  /// the session, so the pane says so and stays. A changed boot proves the session died
  /// with the machine and enters the split above. The connect has no such verdict to make:
  /// it is the first dial, so a missing session is either not started yet or died while no
  /// pane was watching — both roads lead to the same owner.
  ///
  /// The get-then-attach race (session dying in between) recreates a blank shell,
  /// accepted because the window is milliseconds.
  func remoteAgentScripts(
    delivery: String, at location: RemoteProjectLocation, settings: GraphcodeSettings
  ) -> (connect: String, reconnect: String)? {
    let quoted = RemoteProjectLocation.shellQuoted
    let briefingPath = remoteBriefingPath(settings: settings)
    guard
      let agentLaunch = agentCommand(
        settings: settings, briefingPath: briefingPath,
        remoteSettingsPath: remotePresenceSettingsPath, isRemote: true)
    else { return nil }
    let markerWrite = RemoteBootMarker.writeFragment(forSessionName: sessionName)
    let hooksWrite =
      PresenceHooks.remoteWriteFragment(forBackend: backend)
      .map { $0 + " && " } ?? ""
    var promptExport = ""
    if let prompt = sessionEnvironment(briefingPath: briefingPath)[Self.promptVariable] {
      promptExport = "export \(Self.promptVariable)=\(quoted(prompt)) && "
    }
    let attachFresh = ZmxSessionLauncher.quotedCommand(
      ["zmx", "attach", sessionName] + agentLaunch)
    // Every branch below records itself in the remote host's dial log
    // (`DialLog.fragment`) before it acts — the banners announce the same decisions,
    // but they die with the scrollback.
    let log = { (dial: String, event: String) in
      DialLog.fragment(session: self.sessionName, dial: dial, event: event) + "; "
    }
    // Copilot has no hooks, so joining a live session is also the moment its resume ID
    // gets banked — the daemon's ensure does the same for unattended loops, but a
    // turn-based loop's only dial is this one. `[ -s ]`-guarded, so it walks the
    // session-state directory once per session lifetime.
    let bank =
      backend == .copilotCLI
      ? SurfaceRef.nodeID(fromZmxSessionName: sessionName).map {
        CopilotSessionLog.remoteIDBankFragment(forNodeID: $0) + "; "
      } ?? "" : ""
    let reattachOrRetry = { (dial: String) in
      clearHuskFragment
        + "\(ZmxSessionLauncher.quotedCommand(["zmx", "get", sessionName])) >/dev/null 2>&1; "
        + "gc_rc=$?; if [ \"$gc_rc\" -eq 0 ]; then \(log(dial, "attach-live"))\(bank)\(markerWrite); "
        + "\(joinLiveFragment); fi; "
        + "[ \"$gc_rc\" -ne 1 ] && exit 255; "
    }
    // The app takes a pane that ends with 0 for a loop that finished, so this one says why
    // and stays.
    let stay =
      log("restore", "skipped-not-owner")
      + ZmxSessionLauncher.remotePaneClaimRelease(sessionName: sessionName)
      + #"printf '\033[1;33m── Another machine runs this project now. ──\033[0m\r\n"#
      + #"Press Enter to try again, or close this pane.\r\n'; IFS= read -r gc_line; exit 255"#
    let ownerCheck =
      ProjectOwnership.macCheckFragment(at: location) + "[ \"$gc_own\" = 1 ] || { \(stay); }; "
    let restorePreparation =
      ownerCheck + "if cd \(quoted(location.remotePath)); then " + hooksWrite
    let connectMissing: String
    if !loopType.runsUnattended {
      connectMissing =
        restoreScript(
          preparation: restorePreparation, promptExport: promptExport,
          attachFresh: attachFresh, freshPrefix: markerWrite + "; ", ownerCheck: ownerCheck,
          dial: "connect", settings: settings)
        + "; exit 255"
    } else {
      connectMissing =
        log("connect", "wait-daemon")
        + #"printf '\033[1;33m── Loop session is not running; waiting for graphcoded "#
        + #"to start it. ──\033[0m\r\n'; exit 255"#
    }
    let connect = delivery + reattachOrRetry("connect") + connectMissing
    let rebootBranch: String
    if !loopType.runsUnattended {
      rebootBranch =
        #"printf '\033[1;33m── Remote machine rebooted; restoring the session. ──\033[0m\r\n'; "#
        + restoreScript(
          preparation: delivery + restorePreparation, promptExport: promptExport,
          attachFresh: attachFresh, ownerCheck: ownerCheck, dial: "reboot", settings: settings)
        + "; exit 255"
    } else {
      rebootBranch =
        log("reboot", "wait-daemon")
        + #"printf '\033[1;33m── Remote machine rebooted; waiting for the loop session "#
        + #"to be restored. ──\033[0m\r\n'; exit 255"#
    }
    let markerFile = RemoteBootMarker.markerExpression(forSessionName: sessionName)
    let reconnect =
      reattachOrRetry("reconnect")
      + "\(RemoteBootMarker.captureFragment); gc_last=$(cat \(markerFile) 2>/dev/null); "
      + "if [ -n \"$gc_boot\" ] && [ -n \"$gc_last\" ] && [ \"$gc_boot\" != \"$gc_last\" ]; then "
      + rebootBranch + "; fi; "
      + ProjectOwnership.anotherOwnerFragment(at: location, otherwise: stay)
      + log("reconnect", "session-ended")
      + #"printf '\033[2m── Remote session ended while disconnected. ──\033[0m\r\n'; exit 0"#
    return (connect, reconnect)
  }

  /// `graphcoded` resumes an attended loop after a reboot with `zmx run`, which leaves a
  /// shell behind when the agent ends. Joining that would show a bare prompt, so it goes
  /// first and the loop is opened as any missing one is.
  var clearHuskFragment: String {
    loopType.runsUnattended
      ? "" : ZmxSessionLauncher.remoteClearHuskFragment(sessionName: sessionName)
  }

  /// `graphcoded` relaunches an unattended loop whose agent died in a new session, ending
  /// the one this pane is in (`endFinishedSessionFragment`). Passed through, that exit would
  /// read as the loop finishing, so a pane whose session has been replaced joins the new
  /// one. The same session still there is a human detaching.
  var joinLiveFragment: String {
    let attach = ZmxSessionLauncher.quotedCommand(["zmx", "attach", sessionName])
    guard loopType.runsUnattended else { return "exec \(attach)" }
    let sessionPID = sessionPIDExpression
    return "gc_pid=\(sessionPID); \(attach); gc_rc=$?; sleep 3; gc_new=\(sessionPID); "
      + "[ -n \"$gc_pid\" ] && [ -n \"$gc_new\" ] && [ \"$gc_new\" != \"$gc_pid\" ] && exit 255; "
      + "exit \"$gc_rc\""
  }

  var sessionPIDExpression: String {
    "$(zmx ls 2>/dev/null | grep \"name=\(sessionName)$(printf '\\t')\" "
      + "| sed -n 's/.*pid=\\([0-9][0-9]*\\).*/\\1/p' | head -1)"
  }

  /// The attended restore a missing session sends both dials into: the preparation
  /// the caller assembled (cd, hooks — the connect's delivery already ran), then
  /// resume-or-fresh.
  ///
  /// The resume ID outlives the attempt: it is dropped only once a resume has been seen to
  /// die, twice, and the human has said yes. A resume that dies within seconds is a dead ID — `claude --resume`
  /// against a pruned transcript exits immediately — and this attached script can see that,
  /// so it measures: an attach that twice returned in under five seconds asks before the
  /// fresh launch (`StartOverPrompt`) instead of closing the pane with a pass-through exit code. One that
  /// lived longer was a real session, and its exit is the session ending, passed through as
  /// ever. An attach back that soon without its agent having run (`gc_ran`) — no session
  /// made, or no CLI on the `PATH` yet, on a host still booting — says nothing about the
  /// conversation: the pane redials, and it is kept.
  ///
  /// `graphcoded` restores attended loops too when no pane does, so the launch is made under
  /// the claim both take, looking again for a session once it is held.
  ///
  /// `freshPrefix` runs just before the fresh launch. The connect passes the boot
  /// marker write there — the create is an attach, and a first launch that recorded no
  /// boot would read as "ended while disconnected" on its first real reboot. The
  /// reconnect passes nothing: its restore runs behind a proven reboot, and a marker
  /// rewritten before the session is back would make a drop mid-restore redial into
  /// "same boot" and close the pane on a reboot that was real.
  ///
  /// `ownerCheck` runs again right before each launch: the claim, a failed resume and the
  /// question before starting over can each take longer than a handover.
  ///
  /// The trailing `exit 255` in the caller catches a preparation step failing (the
  /// repository directory not mounted yet, a hooks write refused) — the host is
  /// mid-boot, so keep dialing rather than letting it read as "the loop finished".
  private func restoreScript(
    preparation: String, promptExport: String, attachFresh: String, freshPrefix: String = "",
    ownerCheck: String, dial: String, settings: GraphcodeSettings
  ) -> String {
    let log = { (event: String) in
      DialLog.fragment(session: self.sessionName, dial: dial, event: event) + "; "
    }
    let get = ZmxSessionLauncher.quotedCommand(["zmx", "get", sessionName])
    let handoff = ZmxSessionLauncher.remotePaneClaimHandoff(sessionName: sessionName)
    let joinLive =
      "if \(get) >/dev/null 2>&1; then \(log("attach-live"))\(handoff)"
      + "exec \(ZmxSessionLauncher.quotedCommand(["zmx", "attach", sessionName])); fi; "
    var script =
      preparation + "{ " + ZmxSessionLauncher.remotePaneClaimFragment(sessionName: sessionName)
      + joinLive
      + LostSessionGuard.paneFragment(
        zmxPath: "zmx", sessionName: sessionName, dial: dial, exitCode: 255)
    let nodeID = SurfaceRef.nodeID(fromZmxSessionName: sessionName)
    let resumeLaunch = resumeCommand(
      settings: settings, briefingPath: remoteBriefingPath(settings: settings),
      remoteSettingsPath: remotePresenceSettingsPath, isRemote: true)
    if let nodeID, let resumeLaunch {
      let idFile = PresenceHooks.remoteSessionIDExpression(forNodeID: nodeID)
      let witnessed =
        [
          "/bin/sh", "-c",
          #": >"$GRAPHCODE_RESUME_RAN"; "$@"; gc_rc=$?; case $gc_rc in 126|127) rm -f "$GRAPHCODE_RESUME_RAN";; esac; exit $gc_rc"#,
          "sh",
        ] + resumeLaunch
      script +=
        "\(ZmxSessionLauncher.remoteResumeIDVariable)=$(cat \(idFile) 2>/dev/null); "
        + "if [ -n \"$\(ZmxSessionLauncher.remoteResumeIDVariable)\" ]; then "
        + "export \(ZmxSessionLauncher.remoteResumeIDVariable); "
        + "gc_ran=\(PresenceHooks.remoteSessionsExpression)/\(nodeID.uuidString).ran; "
        + "export GRAPHCODE_RESUME_RAN=\"$gc_ran\"; "
        + "for gc_try in 1 2; do rm -f \"$gc_ran\"; \(log("resume"))\(ownerCheck)gc_t0=$(date +%s); "
        + ZmxSessionLauncher.quotedCommand(["zmx", "attach", sessionName] + witnessed)
        + "; gc_rc=$?; [ $(($(date +%s) - gc_t0)) -ge 5 ] && exit \"$gc_rc\"; "
        + "[ -e \"$gc_ran\" ] || { \(log("resume-not-started"))exit 255; }; done; "
        + log("resume-dead") + StartOverPrompt.fragment(endOfInputExit: 255) + joinLive
        + KeptConversation.recordFragment(
          idVariable: ZmxSessionLauncher.remoteResumeIDVariable,
          historyFile: PresenceHooks.remoteSessionHistoryExpression(forNodeID: nodeID))
        + "rm -f \(idFile) \"$gc_ran\"; fi; "
    }
    script +=
      promptExport + ownerCheck + freshPrefix + log("fresh") + handoff
      + "exec \(attachFresh); }; fi"
    return script
  }

  /// `agentCommand` for a session the remote machine's reboot killed: the same launch
  /// prefix (`launchPrefix` — executable, model, permissions), resuming the backend
  /// session whose ID the `SessionStart` hook banked in `~/.graphcode/sessions` instead
  /// of starting a fresh one. `nil` when the backend cannot resume
  /// (`CLISessionBackendKind.supportsResume`), which sends the restore to the fresh
  /// launch instead.
  ///
  /// The ID reaches the session as `"$GRAPHCODE_RESUME_ID"`, unexpanded inside this
  /// single-quoted script the same way the opening prompt does: the restore shell reads
  /// the file, exports the variable, and the session's shell — spawned by remote zmx
  /// under that very process — inherits it. No opening prompt and no briefing: a resumed
  /// conversation already had both. No `--name` for Copilot either — it is mutually
  /// exclusive with `--resume` (see `ZmxSessionLauncher.resumeArguments`).
  ///
  /// `hooksFile` is the local twin of `remoteSettingsPath` — the presence hooks this
  /// machine wrote. A resumed local session needs them for the same reason a fresh one
  /// does: without them the loop reports IDLE for as long as it runs.
  func resumeCommand(
    settings: GraphcodeSettings, briefingPath: String? = nil, hooksFile: URL? = nil,
    remoteSettingsPath: String?, isRemote: Bool = false
  ) -> [String]? {
    guard backend.supportsResume, var parts = launchPrefix(settings: settings, fresh: false)
    else {
      return nil
    }
    let resumeName: String?
    if isRemote {
      resumeName = sessionDisplayName
    } else if let title = loopTitle,
      let nodeID = SurfaceRef.nodeID(fromZmxSessionName: sessionName)
    {
      resumeName = SessionNaming.resumeDisplayName(
        forTitle: title, nodeID: nodeID, backend: backend, projectPath: projectPath)
    } else {
      resumeName = sessionDisplayName
    }
    let presence =
      (backend.presenceArguments(
        hooksFile: hooksFile, sessionName: nil,
        zmxPath: isRemote ? "zmx" : (ZmxLocator.isInstalled ? ZmxLocator.binaryURL.path : nil),
        sessionsDirectory: isRemote ? PresenceHooks.remoteSessionsExpression : nil
      ) + backend.nameArguments(displayName: resumeName, resuming: true))
      .map(PresenceHooks.singleQuoted)
      .joined(separator: " ")
    if !presence.isEmpty { parts.append(presence) }
    addRemotePresenceSettings(remoteSettingsPath, to: &parts)
    addBriefingEnvironment(briefingPath, to: &parts)
    parts += backend.resumeArguments(
      sessionID: "\"$\(ZmxSessionLauncher.remoteResumeIDVariable)\"")
    return Self.interactiveLoginShell(parts)
  }

  private var remotePresenceSettingsPath: String? {
    switch backend {
    case .claudeCode: return PresenceHooks.remotePathExpression
    case .openCode: return PresenceHooks.remoteOpenCodeConfigPath
    case .pi: return PresenceHooks.remotePiExtensionPath
    case .antigravity: return AntigravityPresenceHooks.remoteFolderPath
    case .copilotCLI, .codex, .nod: return nil
    }
  }

  /// The remote twin of `briefingFile`: the `~/`-relative path the briefing is
  /// delivered to on the remote host, under the same guards.
  func remoteBriefingPath(settings: GraphcodeSettings = GraphcodeSettingsStore.load()) -> String? {
    guard launchesClaudeCode, initialPrompt != nil, settings.briefsSessionsAboutTheGraph,
      remoteLocation != nil, let projectPath
    else { return nil }
    return RemoteGraphAccess.briefingPath(forProjectPath: projectPath)
  }
}

extension GhosttyTerminalView {
  var sessionDisplayName: String? {
    guard launchesClaudeCode, let loopTitle else { return nil }
    return SessionNaming.displayName(forTitle: loopTitle)
  }
}
