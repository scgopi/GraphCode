import Foundation
import GraphcodeKit

/// The pane of a loop whose project another machine's own daemon runs. It installs nothing
/// there and launches nothing: it joins the loop's session, and while there is none it asks
/// that daemon for one, through that machine's own `graphcode`.
extension GhosttyTerminalView {
  /// `project` is the project's name on the host. Every dial asks again, so this also works
  /// after the host was away or restarted, and nothing here has to keep track.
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
    let get = ZmxSessionLauncher.quotedCommand(["zmx", "get", sessionName]) + " >/dev/null 2>&1"
    let join = { (dial: String) in
      log(dial, "attach-live") + RemoteBootMarker.writeFragment(forSessionName: self.sessionName)
        + "; " + self.joinLiveFragment
    }
    let find = { (dial: String) in
      self.clearHuskFragment + "\(get); gc_rc=$?; if [ \"$gc_rc\" -eq 0 ]; then \(join(dial)); fi; "
        + "[ \"$gc_rc\" -ne 1 ] && exit 255; "
    }
    // The app takes a pane that ends for a loop that finished, so one that cannot open its
    // loop says why and stays.
    let stay = { (words: String) in
      "printf '\\033[1;33m── %s ──\\033[0m\\r\\nPress Enter to try again, or close this pane.\\r\\n' "
        + words + "; IFS= read -r gc_line; exit 255"
    }
    let command = ZmxSessionLauncher.quotedCommand(
      ["node", "open", project, nodeID.uuidString])
    let update = "Update graphcode on \(location.host) to open this loop here."
    let ask = { (dial: String) in
      log(dial, "ask-open")
        + "gc_said=$(\"$HOME/.graphcode/bin/graphcode\" \(command) 2>&1 </dev/null); gc_rc=$?; "
        + "case \"$gc_rc\" in 0) ;; "
        + "\(GraphcodeCommand.openRefusedExitCode)) \(log(dial, "open-refused"))"
        + "\(stay("\"${gc_said#graphcode: }\"")) ;; "
        + "126|127) \(log(dial, "open-too-old"))\(stay(quoted(update))) ;; "
        + "*) case \"$gc_said\" in *\"unknown command\"*|*\"runs from the Mac\"*) "
        + "\(log(dial, "open-too-old"))\(stay(quoted(update))) ;; esac; "
        + "printf '%s\\r\\n' \"$gc_said\"; exit 255 ;; esac; "
        + "for gc_try in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do "
        + "if \(get); then \(join(dial)); fi; sleep 1; done; "
        + #"printf '\033[1;33m── Waiting for graphcode on this machine to start the loop. "#
        + #"──\033[0m\r\n'; exit 255"#
    }
    let marker = RemoteBootMarker.markerExpression(forSessionName: sessionName)
    // Joined in this boot and gone now: it ended while nobody was looking.
    let ended =
      "\(RemoteBootMarker.captureFragment); gc_last=$(cat \(marker) 2>/dev/null); "
      + "if [ -n \"$gc_boot\" ] && [ \"$gc_boot\" = \"$gc_last\" ]; then "
      + log("reconnect", "session-ended")
      + #"printf '\033[2m── Remote session ended while disconnected. ──\033[0m\r\n'; exit 0; fi; "#
    return (find("connect") + ask("connect"), find("reconnect") + ended + ask("reconnect"))
  }
}
