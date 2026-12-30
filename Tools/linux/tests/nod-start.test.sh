#!/usr/bin/env bash
# usage: nod-start.test.sh DRIVER FILES OLD_FILES new|old
set -uo pipefail
[[ "$(uname -s)" == Linux && "${CI:-}" == true ]] || exit 2
driver="$(realpath "$1")" files="$(realpath "$2")" old="$(realpath "$3")" which="$4"
here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d /tmp/gcnod.XXXXXX)"; chmod 711 "$work"; mkdir "$work/skel"
install -m 755 "$here/nod-start-inner.py" "$work/inner.py"
sudo sed -i '/^XDG_/d' /etc/environment
ssh-keygen -q -t ed25519 -N '' -f "$work/key"; mkdir -p ~/.ssh
mkdir "$work/u"; tar -xzf "$files"/graphcode-linux-*.tar.gz -C "$work/u"; tar -xzf "$old"/graphcode-linux-*.tar.gz -C "$work/u" --one-top-level=old
new_zmx="$(ls "$work"/u/graphcode-linux-*/zmx)" old_zmx="$(ls "$work"/u/old/*/zmx)"
grep -c -- '-d --exec <path>' "$new_zmx" "$old_zmx"
direct=direct; [[ "$which" == new ]] || direct=shell

# The stand-in between Nod and GitHub goes into the archive, so that an update brings it too.
stand_in() { # FOLDER TAG
  local a name at="/opt/nodreal/$2"
  a="$(ls "$1"/graphcode-nod-linux-*.tar.gz)"; name="$(basename "$a" .tar.gz)"
  sudo mkdir -p "$at"; sudo tar -xzf "$a" -C "$at" --strip-components=1; sudo chmod -R a+rX "$at"
  mkdir "$work/n-$2"; tar -xzf "$a" -C "$work/n-$2"
  cat >"$work/n-$2/$name/copilot-runtime" <<PY
#!/usr/bin/python3
import json, os, sys
e = os.environ
home, api = os.path.expanduser("~"), f"http://127.0.0.1:{20000 + os.getuid()}"
with open(home + "/runtime-starts", "a") as f:
    f.write(json.dumps({"shell": e.get("FROM_SHELL"), "late": e.get("AFTER_SLOW"), "key": e.get("MY_API_KEY") == "zq7plainwordzq7", "given": sorted(n for n in e if n.startswith("NOD_VAR") or n == "NOD_DIRECT"), "session": e.get("ZMX_SESSION"), "path": e.get("PATH")}) + "\\n")
if os.path.exists(home + "/broken"): sys.exit("the program is broken")
e.update(COPILOT_GITHUB_TOKEN="gho_stand_in", COPILOT_API_URL=api, COPILOT_DEBUG_GITHUB_API_URL=api, COPILOT_AUTO_UPDATE="false", COPILOT_HOME=home + "/copilot")
os.execv("$at/copilot-runtime", ["$at/copilot-runtime"] + sys.argv[1:])
PY
  (cd "$work/n-$2/$name" && awk '{print $2}' SHA256SUMS >l && xargs sha256sum <l >s && mv s SHA256SUMS && rm l)
  tar -I 'gzip -1' -cf "$a" --owner=0 --group=0 -C "$work/n-$2" "$name"
  (cd "$1" && sha256sum "$name.tar.gz" >SHA256SUMS-nod)
}
[[ "$files" == "$old" ]] || stand_in "$old" old
stand_in "$files" "$which"

new_user() {
  sudo useradd -m -k "$work/skel" -s "$(command -v zsh)" "$1"
  sudo install -d -o "$1" -g "$1" -m 700 "/home/$1/.ssh"
  sudo install -o "$1" -g "$1" -m 600 "$work/key.pub" "/home/$1/.ssh/authorized_keys"
  printf 'Host %s.test\n  HostName 127.0.0.1\n  User %s\n  IdentityFile %s\n  StrictHostKeyChecking no\n  UserKnownHostsFile %s\n' "$1" "$1" "$work/key" "$work/known.$1" >>~/.ssh/config
  chmod 600 ~/.ssh/config
  sudo -u "$1" sh -c 'cd && mkdir -p tools proj && echo skip_global_compinit=1 >.zshenv && printf "%s\n" "export PATH=\$HOME/tools:\$PATH FROM_SHELL=yes MY_API_KEY=zq7plainwordzq7" "echo a talkative startup file" "[ ! -e ~/slow ] || sleep \$(cat ~/slow)" "export AFTER_SLOW=yes" >.zshrc && cd proj && git init -q .'
}
drive() { local user="$1"; shift; GRAPHCODE_SUPPORT_DIR="$work/mac-$user" ZMX_DIR="$work/z-$user" "$driver" "ssh://$user.test/home/$user/proj" "$@" 2>&1; }
begin() { # USER FILES VERSION
  mkdir -p "$work/mac-$1/nod" "$work/z-$1"; : >"$work/mac-$1/remote-daemons.on"; : >"$work/mac-$1/nod/ramp.on"
  drive "$1" delegate; put "$@"
}
put() {
  local id; id="$(drive "$1" install "$2" "$3" | sed -n 's/^id=//p')"
  drive "$1" start "$id"; drive "$1" nod "$2" "$id"
}
phase() { ssh -o BatchMode=yes "$1.test" "python3 $work/inner.py $2 $3"; }

normal() { sudo loginctl enable-linger gnormal; begin gnormal "$files" 1.0.0; phase gnormal normal $direct; }
detached() { sudo systemctl mask --quiet "user@$(id -u gdetached).service"; begin gdetached "$files" 1.0.0; phase gdetached normal $direct; }
hang() { begin ghang "$files" 1.0.0; phase ghang hanging $direct; }
hangnone() { begin ghangnone "$files" 1.0.0; phase ghangnone hanging_no_copy $direct; }
hangtimed() { begin ghangtimed "$files" 1.0.0; phase ghangtimed hanging_timed $direct; }
slowshell() { begin gslowshell "$files" 1.0.0; phase gslowshell slow_shell $direct; }
timing() { begin gtiming "$files" 1.0.0; phase gtiming timing $direct; }
broken() { begin gbroken "$files" 1.0.0; phase gbroken broken $direct; }
recovers() { begin grecovers "$files" 1.0.0; phase grecovers recovers $direct; }
lost() { begin glost "$files" 1.0.0; phase glost lost $direct; }
dying() { begin gdying "$files" 1.0.0; phase gdying dying $direct; }
question() { sudo rm /home/gquestion/.zshenv; sudo touch /home/gquestion/asks; begin gquestion "$files" 1.0.0; phase gquestion asking $direct; }
oldzmx() { sudo install -o goldzmx -m 755 "$old_zmx" /home/goldzmx/tools/zmx; begin goldzmx "$files" 1.0.0; phase goldzmx normal shell; }
replaced() { sudo install -o greplaced -m 755 "$old_zmx" /home/greplaced/tools/zmx; sudo install -o greplaced -m 755 "$new_zmx" /home/greplaced/new-zmx; begin greplaced "$files" 1.0.0; phase greplaced zmx_replaced shell; }
upgrade() {
  begin gupgrade "$old" 0.9.0; phase gupgrade upgraded_before shell
  drive gupgrade update "$files" 1.0.0; phase gupgrade upgraded_after shell
  drive gupgrade update "$files" 1.0.1; phase gupgrade upgraded_empty direct
}
names=(normal detached hang hangnone hangtimed slowshell question oldzmx replaced upgrade); [[ "$which" == new ]] || names=(normal detached hang hangnone hangtimed slowshell question)
[[ -z "${ONLY:-}" ]] || read -ra names <<<"$ONLY"
for n in "${names[@]}"; do new_user "g$n"; done
for n in "${names[@]}"; do "$n" >"$work/$n.log" 2>&1 & done; wait
bad=0
for n in "${names[@]}"; do sed "s/^/$n: /" "$work/$n.log"; done
echo "=== summary $which"
for n in "${names[@]}"; do p=$(grep -c '^PASS' "$work/$n.log"); f=$(grep -c '^FAIL' "$work/$n.log"); echo "$n: $p passed, $f failed"; grep '^FAIL' "$work/$n.log" | cut -c1-200 | sed "s/^/   $n: /"; bad=$((bad+f)); [[ $p -gt 0 ]] || bad=$((bad+1)); done
[[ $bad == 0 ]]
