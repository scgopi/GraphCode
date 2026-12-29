#!/usr/bin/env bash
# Sets up, upgrades, restarts and removes a graphcoded over a real sshd, and checks that no
# session ever loses its process. Needs a disposable Linux machine with sudo and systemd: it
# creates accounts. Never run it on a machine somebody uses.
#
# usage: host-setup.test.sh --driver PATH --artifacts FOLDER --nod FOLDER --source PATH
set -uo pipefail

driver="" artifacts="" nod="" source_file=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --driver) driver="$(realpath "$2")"; shift 2 ;;
    --artifacts) artifacts="$(realpath "$2")"; shift 2 ;;
    --nod) nod="$(realpath "$2")"; shift 2 ;;
    --source) source_file="$(realpath "$2")"; shift 2 ;;
    *) echo "host-setup: unknown argument: $1" >&2; exit 2 ;;
  esac
done
[[ -x "$driver" && -d "$artifacts" && -d "$nod" && -f "$source_file" ]] || { echo "host-setup: missing argument" >&2; exit 2; }
if [[ "$(uname -s)" != Linux || "${CI:-}" != true ]]; then
  echo "host-setup: runs only on a disposable Linux CI machine" >&2
  exit 2
fi

archive="$(basename "$(ls "$artifacts"/graphcode-linux-*.tar.gz)")"
folder="${archive%.tar.gz}"
work="$(mktemp -d /tmp/gchost.XXXXXX)"
export GRAPHCODE_SUPPORT_DIR="$work/mac" ZMX_DIR="$work/zmx"
mkdir -p "$GRAPHCODE_SUPPORT_DIR" "$ZMX_DIR" "$work/mac-flag-off"
chmod 711 "$work"
: >"$GRAPHCODE_SUPPORT_DIR/remote-daemons.on"

failures=0
ok() { echo "host-setup: ok   $case_name: $1"; }
bad() { echo "host-setup: FAIL $case_name: $1"; failures=$((failures + 1)); [[ -z "${2:-}" ]] || sed 's/^/    /' <<<"$2"; }
expect() { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1" "expected: $3"$'\n'"got:      $2"; fi; }
has() { if grep -qE -- "$3" <<<"$2"; then ok "$1"; else bad "$1" "wanted $3 in:"$'\n'"$2"; fi; }

# Makes the files of another version out of the real ones.
make_version() { # NAME [COMMANDS run inside the unpacked folder]
  local at="$work/files-$1"
  mkdir -p "$at/u"
  tar -xzf "$artifacts/$archive" -C "$at/u"
  (cd "$at/u/$folder" && echo "test version $1" >>COMPATIBILITY.txt && eval "${2:-}" \
    && sha256sum graphcoded graphcode zmx >SHA256SUMS)
  tar -I 'gzip -1' -cf "$at/$archive" -C "$at/u" "$folder"
  (cd "$at" && sha256sum "$archive" >SHA256SUMS)
}
# Side by side: each unpacks and packs a whole build.
making=()
make_version 1.0.0 & making+=("$!")
make_version 1.0.1 & making+=("$!")
make_version 1.1.0 & making+=("$!")
make_version 1.0.2 'printf "#!/bin/sh\necho broken build >&2\nexit 3\n" >graphcoded' & making+=("$!")
# Passes the trial in a private directory, then fails as the host's daemon. It says why only
# the first time, so the reason must outlive the starts that follow.
make_version 1.0.3 'mv graphcoded graphcoded.real
  printf "%s\n" "#!/bin/sh" "[ -z \"\${GRAPHCODE_SUPPORT_DIR:-}\" ] || exec \"\${0%/*}/graphcoded.real\"" \
    "[ -e \"\$HOME/.graphcode/said-why\" ] || echo cannot start here >&2" \
    ": >\"\$HOME/.graphcode/said-why\"" "exit 4" >graphcoded; chmod +x graphcoded' & making+=("$!")
# Fails as the host's daemon and comes back however often it is killed.
make_version 1.0.4 'mv graphcoded graphcoded.real; cp "$(command -v sleep)" graphcoded.sleeper
  printf "%s\n" "#!/bin/sh" "[ -z \"\${GRAPHCODE_SUPPORT_DIR:-}\" ] || exec \"\${0%/*}/graphcoded.real\"" \
    "trap \"\" TERM; while :; do \"\${0%/*}/graphcoded.sleeper\" 1000 & echo \$! >\"\$HOME/.graphcode/graphcoded.lock\"; wait; done" \
    >graphcoded; chmod +x graphcoded' & making+=("$!")
for pid in "${making[@]}"; do
  wait "$pid" || { echo "host-setup: a version could not be made" >&2; exit 1; }
done

# A small Nod whose program keeps running, in good and bad archives.
nod_folder="graphcode-nod-${folder#graphcode-}"
nod_rg=ripgrep/bin/linux-x64/rg other_rg=ripgrep/bin/linux-arm64/rg
[ "$(uname -m)" = x86_64 ] || { nod_rg=$other_rg other_rg=ripgrep/bin/linux-x64/rg; }
make_nod() { # NAME [COMMANDS run inside the unpacked folder]
  local at="$work/nod-$1"
  mkdir -p "$at/u/$nod_folder"
  (cd "$at/u/$nod_folder" && cp "$(command -v sleep)" graphcode-nod && echo "$1" >copilot-runtime \
    && echo runtime >runtime.node && echo terms >LICENSE-copilot.txt && echo terms >LICENSE-bun.md && mkdir -p "${nod_rg%/*}" && echo rg >"$nod_rg" \
    && sha256sum graphcode-nod copilot-runtime runtime.node "$nod_rg" LICENSE-copilot.txt LICENSE-bun.md >SHA256SUMS && eval "${2:-}")
  tar -czf "$at/$nod_folder.tar.gz" -C "$at/u" "$nod_folder"
  (cd "$at" && sha256sum "$nod_folder.tar.gz" >SHA256SUMS-nod)
}
make_nod good
make_nod other
make_nod link 'ln -sf /etc/hostname runtime.node'
make_nod extra 'echo more >graphcoded'
make_nod searchless 'rm -r ripgrep'
make_nod wrong-search 'mkdir -p "${other_rg%/*}"; mv "$nod_rg" "$other_rg"; rmdir "${nod_rg%/*}"'
make_nod unlicensed 'rm LICENSE-copilot.txt'
make_nod bun-unlicensed 'rm LICENSE-bun.md'
make_nod changed 'echo something else >copilot-runtime'
make_nod broken 'printf "#!/bin/sh\necho no such library >&2\nexit 3\n" >graphcode-nod
  sha256sum graphcode-nod copilot-runtime runtime.node "$nod_rg" LICENSE-copilot.txt LICENSE-bun.md >SHA256SUMS'
nod_sum() { cut -d' ' -f1 "$work/nod-$1/SHA256SUMS-nod"; }

sed -n '/#"""$/,/"""#$/p' "$source_file" | sed '1d;$d;s/^    //' >"$work/host.sh"
chmod 644 "$work/host.sh"
if command -v shellcheck >/dev/null; then
  case_name=script
  if out="$(shellcheck -s dash -S warning -e SC2015,SC2034,SC3043 "$work/host.sh")"; then ok shellcheck; else bad shellcheck "$out"; fi
fi

# The runner image gives every account the runner's own directories.
sudo sed -i '/^XDG_/d' /etc/environment

ssh-keygen -q -t ed25519 -N '' -f "$work/key"
mkdir -p ~/.ssh
# The runner image's /etc/skel holds whole toolchains, which take most of a minute to copy.
mkdir "$work/skeleton"
new_user() { # NAME: an account like a real host's, with zmx, an agent and a Mac's Python client
  sudo useradd -m -k "$work/skeleton" -s "$(command -v zsh)" "$1"
  sudo install -d -o "$1" -g "$1" -m 700 "/home/$1/.ssh"
  sudo install -o "$1" -g "$1" -m 600 "$work/key.pub" "/home/$1/.ssh/authorized_keys"
  cat >>~/.ssh/config <<CONFIG
Host $1.test
  HostName 127.0.0.1
  User $1
  IdentityFile $work/key
  StrictHostKeyChecking no
  UserKnownHostsFile $work/known
CONFIG
  chmod 600 ~/.ssh/config
  sudo -u "$1" sh -c 'cd && mkdir -p tools proj .graphcode/bin && chmod 700 .graphcode &&
    echo "export PATH=\$HOME/tools:\$PATH; echo a talkative startup file" >.zshrc &&
    printf "#!/bin/sh\nexec sleep 100000\n" >tools/claude &&
    printf "#!/usr/bin/env python3\n# client from a Mac\n" >.graphcode/bin/graphcode &&
    echo stamp >.graphcode/bin/.shim-stamp && chmod 755 tools/claude .graphcode/bin/graphcode'
  user="$1"
}
on_host() { ssh -o BatchMode=yes "$user.test" "$1"; }
login() { ssh -o BatchMode=yes "$user.test" "exec zsh -l -i -c $(printf %q "$1")" 2>/dev/null | grep -v 'talkative startup'; }
drive() { "$driver" "ssh://$user.test/home/$user/proj" "$@" 2>&1; }
drive_flag_off() { GRAPHCODE_SUPPORT_DIR="$work/mac-flag-off" drive "$@"; }
as_script() { sudo -u "$user" env -i HOME="/home/$user" PATH=/usr/bin:/bin sh "$work/host.sh" "$@"; }
value() { sed -n "s/^$1=//p" <<<"$2"; }
install_version() { value id "$(drive install "$work/files-$1" "$1")"; }
sessions() { login 'zmx ls | cat' | tr '\t' '\n' | sed 's/^[^a-z]*//' | awk '/^name=/{n=$0} /^pid=/{print n, $0}' | sort; }
new_session() { login "zmx run graphcode-$1 -d sleep 100000" >/dev/null; }
mac_may() { # what the check at the head of a Mac's launch script answers on the host
  if [[ "$(login "$(drive mac-check)echo own=\$gc_own")" == *own=1* ]]; then echo yes; else echo no; fi
}
daemon_pid() { value daemon_pid "$(drive status)"; }
host_state() { sudo find "/home/$user" -not -path '*/.graphcode/host-setup*' -not -path '*/.graphcode/versions*' \
  -not -path '*/.local/state/zmx/logs/*' -not -name '.zcompdump*' -not -path '*/.cache*' -printf '%P %m %s %l\n' | sort; }

kept_through() { # WHAT BEFORE: every session of BEFORE is still there with its process
  local missing
  missing="$(comm -23 <(echo "$2") <(sessions))"
  if [[ -n "$2" && -z "$missing" ]]; then ok "$1 keeps $(wc -l <<<"$2") sessions and their process ids"; else bad "$1 keeps the sessions" "$missing"; fi
}

left_messages() { # What a removed daemon had saved for the Mac. Leaves two files put aside.
  local file sha out
  file="/home/$user/.graphcode/relay/outbox-$(printf 'the Mac' | sha256sum | cut -d' ' -f1).log"
  sudo rm -f "$file"
  has "no messages are left" "$(as_script outbox)" '^gc:outbox=none$'
  has "so none can be put aside" "$(as_script outbox-taken "$(printf '%064d' 0)")" '^gc:error=no-outbox$'
  sudo -u "$user" sh -c 'mkdir -p "${1%/*}" && printf "one\ntwo\n" >"$1"' sh "$file"
  sha="$(sudo cat "$file" | sha256sum | cut -d' ' -f1)"
  out="$(as_script outbox)"
  expect "left messages arrive whole" "$(sed -n 's/^gcdata://p' <<<"$out" | base64 -d)" $'one\ntwo'
  has "with their checksum" "$out" "^gc:outbox=$sha\$"
  echo three | sudo tee -a "$file" >/dev/null
  has "a file that has changed is not put aside" "$(as_script outbox-taken "$sha")" '^gc:error=changed$'
  sha="$(sudo cat "$file" | sha256sum | cut -d' ' -f1)"
  has "one that was read is" "$(as_script outbox-taken "$sha")" '^gc:done=yes$'
  has "and again after a lost answer" "$(as_script outbox-taken "$sha")" '^gc:done=yes$'
  has "then none are left" "$(as_script outbox)" '^gc:outbox=none$'
  sudo -u "$user" sh -c 'echo four >"$1"' sh "$file"
  as_script outbox-taken "$(echo four | sha256sum | cut -d' ' -f1)" >/dev/null
  expect "a second removal keeps the first file" "$(sudo ls "${file%/*}" | grep -c '\.log\.taken-')" 2
  sudo -u "$user" ln -s /etc/hostname "$file"
  has "a link is not followed" "$(as_script outbox)" '^gc:error=bad-outbox$'
  sudo rm -f "$file"
}

with_nod_on() { # COMMAND…: as a Mac on which Nod is on
  mkdir -p "$GRAPHCODE_SUPPORT_DIR/nod" && : >"$GRAPHCODE_SUPPORT_DIR/nod/ramp.on"
  "$@"
  rm -f "$GRAPHCODE_SUPPORT_DIR/nod/ramp.on"
}
nod_there() { sudo ls -A "/home/$user/.graphcode/versions/$1/nod" 2>/dev/null | xargs; }

nod_beside() { # ID of the running version. Leaves a Nod running from its folder.
  local id="$1" name out before
  before="$(daemon_pid)"
  drive delegate
  drive nod "$work/nod-good" "$id" >/dev/null
  expect "with Nod off nothing of it is sent" "$(nod_there "$id")" ""
  has "a host without Nod says so" "$(drive status)" '^done=yes$'
  expect "by leaving it out" "$(value nod "$(drive status)")" ""
  for name in link extra searchless wrong-search unlicensed bun-unlicensed changed; do
    has "an archive with something else in it is refused ($name)" \
      "$(with_nod_on drive nod "$work/nod-$name" "$id")" '^code=bad-archive$'
  done
  out="$(with_nod_on drive nod "$work/nod-broken" "$id")"
  has "so is a Nod that does not run" "$out" '^code=nod-does-not-run$'
  has "with its reason" "$out" 'no such library'
  has "and a cut one" "$(as_script receive-nod "$id" 999999 "$(nod_sum good)" update <<<short)" '^gc:error=transfer-cut$'
  has "and one with too little space" "$(as_script receive-nod "$id" 999999999 "$(nod_sum good)" update </dev/null)" \
    "$([[ "$(df -Pk /home | awk 'NR==2 { print $4 }')" -gt 4882810 ]] && echo '^gc:error=transfer-cut$' || echo '^gc:error=nod-disk-full$')"
  has "and one for a version that is not there" "$(as_script receive-nod 9.9.9-aaaaaaaa 5 "$(nod_sum good)" update <<<nope)" '^gc:error=not-installed$'
  expect "all of which leaves nothing" "$(nod_there "$id")$(sudo ls -A "/home/$user/.graphcode/versions" | grep incoming)" ""
  has "a good one is taken" "$(with_nod_on drive nod "$work/nod-good" "$id")" '^added=yes$'
  expect "and named" "$(value nod "$(drive status)")" "$(nod_sum good)"
  has "again it is there already" "$(as_script receive-nod "$id" "$(stat -c %s "$work/nod-good/$nod_folder.tar.gz")" \
    "$(nod_sum good)" update <"$work/nod-good/$nod_folder.tar.gz")" '^gc:received=already$'
  with_nod_on drive nod "$work/nod-other" "$id" >/dev/null
  expect "another takes its place" "$(value nod "$(drive status)")" "$(nod_sum other)"
  has "the installed version is still whole" "$(drive install "$work/files-1.0.0" 1.0.0)" "^id=$id\$"
  expect "and the daemon never noticed" "$(daemon_pid)" "$before"
  on_host "setsid .graphcode/current/nod/graphcode-nod 100000 >/dev/null 2>&1 </dev/null &"
}

whole_life() { # systemd|detached
  local service="$1" first second out before after clean
  sudo install -m 755 "$work/files-1.0.0/u/$folder/zmx" /usr/local/bin/zmx
  new_session 00000000-0000-0000-0000-000000000001
  before="$(sessions)"
  if [[ -z "$before" ]]; then
    bad "a session runs before setup" "$(on_host 'exec zsh -l -i -c "type zmx; env | grep -E \"ZMX|XDG|TMP|HOME\"; zmx ls; echo rc=\$?; ls -la /run/user ~/.local ~/.local/state; zmx run probe -d sleep 5; echo rc=\$?"' 2>&1)"
    return
  fi
  clean="$(host_state)"

  out="$(drive check)"
  has "check accepts the host" "$out" '^refusal=$'
  has "check counts the session" "$out" '^sessions=1$'
  has "without the flag it is not set up" "$(drive_flag_off install "$work/files-1.0.0" 1.0.0)" '^error=.*not turned on'
  has "nor updated before it is in the list" "$(drive_flag_off update "$work/files-1.0.0" 1.0.0)" '^error=.*does not update the host'
  drive_flag_off delegate
  has "nor when it has no daemon to update" "$(drive_flag_off update "$work/files-1.0.0" 1.0.0)" '^error=.*not installed on the host'
  has "nor by a caller that did not look first" "$(as_script receive 1.0.0-aaaaaaaa \
    "$(stat -c %s "$work/files-1.0.0/$archive")" "$(cut -d' ' -f1 "$work/files-1.0.0/SHA256SUMS")" update <"$work/files-1.0.0/$archive")" '^gc:error=nothing-to-update$'
  has "nor started by one" "$(as_script start 1.0.0-aaaaaaaa update </dev/null)" '^gc:error=nothing-to-update$'
  expect "and all of that wrote nothing" "$(sudo ls -d "/home/$user/.graphcode/host-setup" "/home/$user/.graphcode/versions" 2>/dev/null; comm -3 <(echo "$clean") <(host_state))" ""
  first="$(install_version 1.0.0)"
  has "install tests the files" "$first" '^1\.0\.0-[0-9a-f]{8}$'
  if [[ -z "$first" ]]; then drive install "$work/files-1.0.0" 1.0.0; return; fi
  expect "installing changes nothing but its own folders" "$(comm -3 <(echo "$clean") <(host_state))" ""
  expect "installing starts nothing" "$(daemon_pid)" ""
  expect "installing again is accepted" "$(install_version 1.0.0)" "$first"
  has "installed but never started is no daemon to update" "$(drive_flag_off update "$work/files-1.0.1" 1.0.1)" '^error=.*not installed on the host'
  expect "and nothing is copied" "$(sudo ls -A "/home/$user/.graphcode/versions")" "$first"
  out="$(as_script receive cut-1 999999 "$(printf '0%.0s' {1..64})" <<<"short")"
  has "a cut transfer is refused" "$out" '^gc:error=transfer-cut$'
  expect "and leaves nothing behind" "$(sudo ls -A "/home/$user/.graphcode/versions")" "$first"

  out="$(drive start "$first")"
  has "start succeeds" "$out" "^running=$first\$"
  expect "the service is $service" "$(value service "$out")" "$service"
  kept_through "starting" "$before"
  has "the host is marked" "$(drive status)" '^marked=yes$'
  expect "the flag was written" "$(sudo ls "/home/$user/.graphcode/remote-daemons.on")" "/home/$user/.graphcode/remote-daemons.on"
  has "the client is replaced by the real one" "$(on_host 'cat .graphcode/bin/graphcode; .graphcode/bin/graphcode projects >/dev/null && echo works')" '^works$'
  out="$(on_host 'python3 -c "open(\".graphcode/bin/graphcode\", \"wb\")" 2>&1; head -c 9 .graphcode/bin/graphcode')"
  has "a released Mac cannot overwrite it" "$out" 'PermissionError'

  nod_beside "$first"

  # A handover brings the project first: a host opens no folder that it does not know.
  sudo -u "$user" sh -c "echo '[\"/home/$user/proj\"]' >/home/$user/.graphcode/open-projects.json"
  out="$(on_host "GRAPHCODE_SUPPORT_DIR= .graphcode/bin/graphcode node create /home/$user/proj --title OnHost --type goal --goal x --backend claudeCode" 2>&1)"
  for _ in $(seq 30); do [[ "$(sessions | wc -l)" -ge 2 ]] && break; sleep 1; done
  before="$(sessions)"
  expect "the daemon's own loop runs beside the older one" "$(wc -l <<<"$before")" 2
  [[ "$(wc -l <<<"$before")" == 2 ]] || echo "$out"

  second="$(install_version 1.0.1)"
  out="$(drive start "$second")"
  has "the upgrade succeeds" "$out" "^running=$second\$"
  expect "the upgrade reports no lost session" "$(value sessions_lost "$out")" ""
  kept_through "the upgrade" "$before"
  has "the old version is kept" "$(drive status)" "^previous=$first\$"

  out="$(drive install "$work/files-1.0.2" 1.0.2)"
  has "a version that does not run is refused" "$out" '^code=does-not-run$'
  has "with its reason" "$out" 'broken build'
  out="$(drive start "$(install_version 1.0.3)")"
  has "a version that fails later goes back" "$out" '^code=went-back$'
  has "with its reason" "$out" 'cannot start here'
  has "to the version before" "$(drive status)" "^healthy=$second\$"
  has "which answers" "$(on_host '.graphcode/bin/graphcode projects && echo works')" '^works$'
  kept_through "a failed upgrade" "$before"

  after="$(daemon_pid)"
  has "restart succeeds" "$(drive restart)" "^running=$second\$"
  if [[ "$(daemon_pid)" != "$after" && -n "$(daemon_pid)" ]]; then ok "restart replaces the daemon"; else bad "restart replaces the daemon"; fi
  kept_through "restarting" "$before"

  sudo kill -9 "$(daemon_pid)"
  for _ in $(seq 20); do sleep 1; [[ -n "$(daemon_pid)" ]] && break; done
  has "a killed daemon comes back" "$(daemon_pid)" '^[0-9]+$'
  kept_through "a crash" "$before"

  has "without the flag a version is not started" "$(drive_flag_off start "$second")" '^error=.*not turned on'
  out="$(as_script start "$second" update 0.9.9-aaaaaaaa </dev/null)"
  has "nor over another version than the caller saw" "$out" '^gc:error=version-changed$'
  has "which it names" "$out" "^gc:detail=$second\$"
  out="$(drive_flag_off update "$work/files-1.1.0" 1.1.0)"
  has "but the host is updated" "$out" '^running=1\.1\.0-[0-9a-f]{8}$'
  expect "which reports no lost session" "$(value sessions_lost "$out")" ""
  kept_through "an update without the flag" "$before"
  has "the version before it is kept" "$(drive status)" "^previous=$second\$"
  has "and so is an older one from which Nod still runs" "$(nod_there "$first")" 'graphcode-nod'
  sudo pkill -u "$user" graphcode-nod
  cp "$work/nod-good/$nod_folder.tar.gz" "$work/nod-good/SHA256SUMS-nod" "$work/files-1.0.1/"
  second="$(value running "$(with_nod_on drive update "$work/files-1.0.1" 1.0.1)")"
  has "an update with Nod on brings both" "$(nod_there "$second")" 'graphcode-nod'
  expect "and the older one goes once its Nod has ended" "$(sudo ls -d "/home/$user/.graphcode/versions/$first" 2>/dev/null)" ""
  has "an update without Nod's files goes on" "$(with_nod_on drive update "$work/files-1.1.0" 1.1.0)" '^running=1\.1\.0-'

  after="$(daemon_pid)"
  for socket in "$GRAPHCODE_SUPPORT_DIR"/ssh/*; do [[ ! -S "$socket" ]] || ssh -O exit -o ControlPath="$socket" x 2>/dev/null; done
  sleep 15
  expect "the daemon outlives every login" "$(daemon_pid)" "$after"
  kept_through "logging out" "$before"

  local record one two
  one="$(uuidgen | tr a-f A-F)" two="$(uuidgen | tr a-f A-F)"
  has "a project nobody handed over has no record" "$(drive owner)" '^record=none$'
  expect "and a Mac may launch it" "$(mac_may)" yes
  expect "and is told so when it asks" "$(drive ask)" may=true
  has "a handover that stops early leaves a record" "$(drive own mac 0 "$one")" '^record=mac 1$'
  has "and says which attempt wrote it" "$(drive owner)" "^by=$one\$"
  has "raising cannot hand it over" "$(drive_flag_off raise host 1 "$two")" '^code=owner-changed$'
  has "nor can the flag be left off for a handover" "$(drive_flag_off own host 1 "$two")" 'error='
  has "the Mac still owns it, with the same number" "$(drive owner)" '^record=mac 1$'
  has "another attempt may not remove it" "$(drive unrecord "$two")" '^code=owner-changed$'
  has "the attempt that made it may" "$(drive unrecord "$one")" '^record=none$'
  has "and may ask again" "$(drive unrecord "$one")" '^record=none$'
  expect "the host is as it was" "$(sudo ls "/home/$user/.graphcode/ownership" 2>/dev/null; mac_may)" yes
  has "the host takes the project" "$(drive own host 0 "$one")" '^record=host 1$'
  has "the same attempt again is accepted" "$(drive own host 0 "$one")" '^record=host 1$'
  has "another attempt with the old number is not" "$(drive own host 0 "$two")" '^code=owner-changed$'
  has "nor is taking it back with the old number" "$(drive own mac 0 "$two")" '^code=owner-changed$'
  expect "no Mac may launch it now" "$(mac_may)" no
  expect "and a Mac that asks is told so" "$(drive ask)" may=false
  has "raising cannot take it back" "$(drive_flag_off raise mac 1 "$two")" '^code=owner-changed$'
  has "a record of the host stays" "$(drive unrecord "$one")" '^code=owner-changed$'
  has "removal is refused while the host owns a project" "$(drive remove)" '^code=still-owns$'
  record="$(sudo -u "$user" sh -c "ls /home/$user/.graphcode/ownership/*.json")"
  sudo -u "$user" cp "$record" "/home/$user/record-aside"
  sudo -u "$user" sh -c "echo damaged >$record"
  has "a damaged record is not removed" "$(drive unrecord "$one")" '^code=damaged-record$'
  has "a damaged record is reported" "$(drive owner)" '^code=damaged-record$'
  has "and not overwritten" "$(drive own mac 1 "$two")" '^code=damaged-record$'
  expect "and no Mac may launch the project" "$(mac_may)" no
  expect "nor change it" "$(drive ask)" may=false
  has "and while a record is damaged" "$(drive remove)" '^code=still-owns$'
  expect "a refused removal stops nothing" "$(daemon_pid)" "$after"
  sudo -u "$user" cp "/home/$user/record-aside" "$record"
  has "the Mac takes the project back" "$(drive own mac 1 "$two")" '^record=mac 2$'
  has "a raised record stays" "$(drive unrecord "$two")" '^code=owner-changed$'
  has "the number of the Mac's own project rises, flag off" "$(drive_flag_off raise mac 2 "$one")" '^record=mac 3$'
  has "the same attempt again is accepted" "$(drive_flag_off raise mac 2 "$one")" '^record=mac 3$'
  has "a request with the old number then fails" "$(drive own host 2 "$two")" '^code=owner-changed$'
  expect "a Mac with an old copy may not launch it" "$(mac_may)" no
  expect "nor change it, by the host's answer" "$(drive ask)" may=false
  drive seen 3
  expect "the Mac that took it back may" "$(mac_may)" yes
  expect "and is told so" "$(drive ask)" may=true
  local number writer won="" refused=""
  for number in 3 4 5 6 7; do
    local writers=()
    for writer in 1 2 3 4 5 6; do
      drive own mac "$number" "$(uuidgen | tr a-f A-F)" >"$work/writer-$writer" &
      writers+=($!)
    done
    wait "${writers[@]}"
    won+="$(cat "$work"/writer-? | grep -c "^record=mac $((number + 1))\$") "
    refused+="$(cat "$work"/writer-? | grep -c '^code=owner-changed$') "
  done
  expect "of six Macs writing at once, one wins each time" "$won" "1 1 1 1 1 "
  expect "and the others are told the owner changed" "$refused" "5 5 5 5 5 "
  has "and the number rose once each time" "$(drive owner)" '^record=mac 8$'
  local program began took
  program="$(sudo readlink -f "/home/$user/.graphcode/current/graphcoded")"
  sudo chmod -x "$program"
  sudo kill -9 "$after"
  began=$SECONDS
  has "without a daemon that comes back it cannot take the project" "$(drive own host 8 "$one")" '^code=not-running$'
  took=$((SECONDS - began))
  if ((took >= 19 && took <= 45)); then ok "which it says after about 20 seconds"; else bad "which it says after about 20 seconds" "$took"; fi
  has "and the Mac still owns it" "$(drive owner)" '^record=mac 8$'
  sudo chmod +x "$program"
  for ((took = 0; took < 20; took++)); do [[ -z "$(daemon_pid)" ]] || break; sleep 1; done
  after="$(daemon_pid)"
  sudo kill -9 "$after"
  has "the host takes it again while its dead daemon is brought back" "$(drive own host 8 "$one")" '^record=host 9$'
  after="$(daemon_pid)"
  has "the number of the host's own project rises, flag off" "$(drive_flag_off raise host 9 "$two")" '^record=host 10$'
  has "and the Mac takes it back, flag off" "$(drive_flag_off own mac 10 "$one")" '^record=mac 11$'
  has "a running daemon sends its messages itself" "$(as_script outbox)" '^gc:error=daemon-runs$'
  sudo kill -9 "$(daemon_pid)"
  has "and so does one that is being brought back" "$(as_script outbox)" '^gc:error=daemon-runs$'
  has "nothing of it is put aside" "$(as_script outbox-taken "$(printf '%064d' 0)")" '^gc:error=daemon-runs$'
  for ((took = 0; took < 20; took++)); do [[ -z "$(daemon_pid)" ]] || break; sleep 1; done
  after="$(daemon_pid)"
  # It cannot answer a polite request to stop, so removal has to kill it.
  sudo kill -STOP "$after"
  has "removal succeeds" "$(drive remove)" '^removed=yes$'
  sleep 5
  expect "nothing keeps trying to start a daemon" "$(sudo pgrep -u "$user" -af 'host-setup/run|graphcoded')" ""
  kept_through "removal" "$before"
  if sudo kill -0 "$after" 2>/dev/null; then bad "the daemon is gone"; else ok "the daemon is gone"; fi
  after="$(sudo ls -A "/home/$user/.graphcode")"
  if grep -qE '^(host-setup|versions|current|host-daemon.on|remote-daemons.on)$' <<<"$after"; then bad "nothing of setup is left" "$after"; else ok "nothing of setup is left"; fi
  has "the Mac's client is back" "$(on_host 'cat .graphcode/bin/graphcode .graphcode/bin/.shim-stamp')" 'client from a Mac'
  has "a removed host is not set up again by an update" "$(drive_flag_off update "$work/files-1.1.0" 1.1.0)" '^error=.*not installed on the host'
  has "nor by a caller that did not look first" "$(as_script receive 1.1.0-aaaaaaaa 1 aa update </dev/null)" '^gc:error=nothing-to-update$'
  left_messages
  expect "and nothing is written" "$(sudo ls -d "/home/$user/.graphcode/host-setup" "/home/$user/.graphcode/versions" 2>/dev/null)" ""
  expect "no service is left" "$(sudo ls "/home/$user/.config/systemd/user/graphcoded.service" 2>/dev/null)" ""
}

case_name=systemd
new_user gcsystemd
sudo loginctl enable-linger gcsystemd
sleep 3
whole_life systemd
expect "lingering set by the owner stays" "$(loginctl show-user gcsystemd -p Linger --value)" yes

case_name=detached
new_user gcdetached
# Hides the user's service manager, as in a container.
sudo systemctl mask --quiet "user@$(id -u gcdetached).service"
whole_life detached

case_name="no zmx"
sudo mv /usr/local/bin/zmx "$work/zmx-aside"
new_user gcnozmx
out="$(drive start "$(install_version 1.0.0)")"
has "start brings its own zmx" "$out" '^running='
on_host "test -x .graphcode/bin/zmx" && ok "in GraphCode's own folder" || bad "in GraphCode's own folder"
has "removal succeeds" "$(drive remove)" '^removed=yes$'
on_host "test ! -e .graphcode/bin/zmx" && ok "and takes it away again" || bad "and takes it away again"

case_name="real Nod"
new_user gcnod
first="$(install_version 1.0.0)"
drive start "$first" >/dev/null
drive delegate
has "the archive of this build is taken" "$(with_nod_on drive nod "$nod" "$first")" '^added=yes$'
has "and runs for this account" "$(on_host '.graphcode/current/nod/graphcode-nod --help')" '^graphcode-nod --node'
has "removal takes it away" "$(drive remove)" '^removed=yes$'
expect "wholly" "$(sudo ls -d /home/gcnod/.graphcode/versions 2>/dev/null)" ""

case_name="first start fails"
sudo mv "$work/zmx-aside" /usr/local/bin/zmx
new_user gcfails
new_session 00000000-0000-0000-0000-000000000002
before="$(sessions)"
out="$(drive start "$(install_version 1.0.3)")"
has "it says so" "$out" '^code=did-not-start$'
has "the host is not marked" "$(drive status)" '^marked=no$'
has "the Mac's client is back" "$(on_host 'cat .graphcode/bin/graphcode')" 'client from a Mac'
kept_through "a failed first start" "$before"

case_name="first start cannot be undone"
new_user gcstuck
sudo systemctl mask --quiet "user@$(id -u gcstuck).service"
out="$(drive start "$(install_version 1.0.4)")"
has "it does not claim to be back to none" "$out" '^code=undo-failed$'
has "the state says so too" "$(drive status)" '^phase=down$'
sudo pkill -KILL -u gcstuck -f graphcoded
has "and removal cleans up later" "$(drive remove)" '^removed=yes$'

case_name="somebody else's daemon"
new_user gcforeign
sudo cp "$work/files-1.0.0/u/$folder/graphcoded" /usr/local/bin/graphcoded
sudo -u gcforeign sh -c "HOME=/home/gcforeign setsid /usr/local/bin/graphcoded >/dev/null 2>&1 </dev/null &"
sleep 3
has "is refused before any change" "$(drive install "$work/files-1.0.0" 1.0.0)" 'GraphCode did not install'
sudo test -e /home/gcforeign/.graphcode/versions && bad "nothing was written" || ok "nothing was written"
sudo pgrep -u gcforeign graphcoded >/dev/null && ok "and it still runs" || bad "and it still runs"
has "left messages wait for it to go" "$(as_script outbox)" '^gc:error=foreign-daemon$'

if [[ $failures -gt 0 ]]; then
  echo "host-setup: $failures FAILED"
  for name in gcsystemd gcdetached gcnozmx gcfails; do
    echo "--- $name"
    sudo sh -c "cat /home/$name/.graphcode/host-setup/state /home/$name/.graphcode/host-setup/start.log; tail -n 15 /home/$name/.graphcode/graphcoded.log" 2>/dev/null
  done
  sudo journalctl -n 40 --no-pager _SYSTEMD_USER_UNIT=graphcoded.service
  exit 1
fi
echo "host-setup: PASS"
