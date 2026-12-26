import Foundation
import GraphcodeKit

/// The pane of a loop whose project another machine's own daemon runs. It installs nothing
/// there and launches nothing: it joins the loop's session, and while there is none it asks
/// that daemon for one, through that machine's own `graphcode`.
extension GhosttyTerminalView {
  /// `project` is the project's name on the host. Every dial asks again, so this also works
  /// after the host was away or restarted, and nothing here has to keep track.
  ///
  /// The app takes a pane that ends with 0 for a loop that finished, and the daemon counts
  /// that even for one that was stopped or failed. So the pane ends only when a person
  /// detached or ended the session of a loop the daemon still counts as open.
  func hostScripts(
    project: String, at location: RemoteProjectLocation
  ) -> (connect: String, reconnect: String) {
    let quoted = RemoteProjectLocation.shellQuoted
    let attach = ZmxSessionLauncher.quotedCommand(["zmx", "attach", sessionName])
    guard launchesClaudeCode, let nodeID = SurfaceRef.nodeID(fromZmxSessionName: sessionName) else {
      let shell = "cd \(quoted(project)) && \(attach)"
      return (shell, shell)
    }
    let log = { (dial: String, event: String) in
      DialLog.fragment(session: self.sessionName, dial: dial, event: event) + "; "
    }
    // There once this pane was in the session: from then on, one that is gone may be over.
    // Not the boot marker, by which the Mac tells a reboot from a loop that ended.
    let joined = "\"$HOME/.graphcode/boots/\(sessionName).joined\""
    let stay = { (words: String) in
      "printf '\\033[1;33m── %s ──\\033[0m\\r\\nPress Enter to try again, or close this pane.\\r\\n' "
        + words + "; IFS= read -r gc_line; rm -f \(joined); exit 255"
    }
    let command = ZmxSessionLauncher.quotedCommand(
      ["node", "open", project, nodeID.uuidString])
    let request = { (options: String) in
      "gc_said=$(\"$HOME/.graphcode/bin/graphcode\" \(command)\(options) 2>&1 </dev/null); "
        + "gc_rc=$?; "
    }
    let refused = { (dial: String) in
      "\(GraphcodeCommand.openRefusedExitCode)) \(log(dial, "open-refused"))"
        + "\(stay("\"${gc_said#graphcode: }\"")) ;; "
    }

    // The session this pane was in is still there: a person detached. Another one: the daemon
    // replaced it. None: the daemon may be about to for an unattended loop, and for an
    // attended one it was stopped, or the person in it ended it.
    let gone =
      loopType.runsUnattended
      ? ""
      : "if [ -z \"$gc_new\" ]; then \(request(" --check"))case \"$gc_rc\" in 0) exit 0 ;; "
        + "\(refused("ended"))esac; fi; "
    let join = { (dial: String) in
      log(dial, "attach-live") + RemoteBootMarker.writeFragment(forSessionName: self.sessionName)
        + "; touch \(joined) 2>/dev/null; gc_pid=\(self.sessionPIDExpression); \(attach); gc_end=$?; sleep 3; "
        + "gc_new=\(self.sessionPIDExpression); "
        + "[ -n \"$gc_new\" ] && [ \"$gc_new\" = \"$gc_pid\" ] && exit \"$gc_end\"; "
        + gone + "exit 255"
    }
    let get = ZmxSessionLauncher.quotedCommand(["zmx", "get", sessionName]) + " >/dev/null 2>&1"
    let find = { (dial: String) in
      self.clearHuskFragment + "\(get); gc_rc=$?; if [ \"$gc_rc\" -eq 0 ]; then \(join(dial)); fi; "
        + "[ \"$gc_rc\" -ne 1 ] && exit 255; "
    }
    let update = "Update graphcode on \(location.host) to open this loop here."
    let ask = { (dial: String, options: String) in
      log(dial, "ask-open") + request(options)
        + "case \"$gc_rc\" in 0) ;; \(refused(dial))"
        + "126|127) \(log(dial, "open-too-old"))\(stay(quoted(update))) ;; "
        + "*) case \"$gc_said\" in *\"unknown command\"*|*\"runs from the Mac\"*) "
        + "\(log(dial, "open-too-old"))\(stay(quoted(update))) ;; esac; "
        + "printf '%s\\r\\n' \"$gc_said\"; exit 255 ;; esac; "
        + "for gc_try in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do "
        + "if \(get); then \(join(dial)); fi; sleep 1; done; "
        + #"printf '\033[1;33m── Waiting for graphcode on this machine to start the loop. "#
        + #"──\033[0m\r\n'; exit 255"#
    }
    return (
      "rm -f \(joined); " + find("connect") + ask("connect", ""),
      find("reconnect") + "gc_opt=; [ -e \(joined) ] && gc_opt=--unless-finished; "
        + ask("reconnect", " $gc_opt")
    )
  }
}
