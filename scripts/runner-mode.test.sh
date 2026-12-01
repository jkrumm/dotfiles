#!/bin/bash
# Hermetic suite for runner-mode.sh: pmset, ioreg, route, arp, sudo, caffeinate, colima, docker and the notifier are
# stubs on PATH that read their answers from files; HOME is a temp dir. Nothing is changed on the machine.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0
ok() { echo "  ok  $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL $1 ${2:-}"; fail=$((fail + 1)); }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "(expected [$2], got [$3])"; fi; }

STUB="$TMP/bin"; W="$TMP/world"; CALLS="$TMP/calls"
mkdir -p "$STUB" "$W"
stub() { printf '#!/bin/bash\nW=%q; CALLS=%q\n%s\n' "$W" "$CALLS" "$2" >"$STUB/$1"; chmod +x "$STUB/$1"; }
stub pmset 'case "$*" in
  "-g ps") echo "Now drawing from '"'"'$(cat "$W/power")'"'"'" ;;
  "-g") echo " SleepDisabled		$(cat "$W/disabled")" ;;
  *) echo "pmset $*" >>"$CALLS" ;;
esac'
stub ioreg 'case "$*" in
  *AppleClamshellState*) echo "  |   \"AppleClamshellState\" = $(cat "$W/lid")" ;;
  *) echo "    | |     \"HIDIdleTime\" = $(( $(cat "$W/idle") * 1000000000 ))" ;;
esac'
stub route '[ -s "$W/gateway" ] && echo "    gateway: 192.168.0.1"'
stub arp 'echo "? (192.168.0.1) at $(cat "$W/gateway") on en0 ifscope [ethernet]"'
stub sudo 'if [ "$2" = -ll ]; then
  [ -f "$W/rule" ] || exit 1
  printf "Sudoers entry:\n    Options: !authenticate\n"; exit 0
fi
echo "sudo $*" >>"$CALLS"
[ -f "$W/rule" ] || exit 1
echo "${@: -1}" >"$W/disabled"'
stub caffeinate 'echo "caffeinate $*" >>"$CALLS"'
stub colima 'case "$1" in
  list) echo "{\"name\":\"default\",\"status\":\"Running\",\"arch\":\"aarch64\",\"cpus\":2,\"memory\":4294967296}"
        [ -f "$W/vm" ] && echo "{\"name\":\"steps\",\"status\":\"Running\",\"arch\":\"aarch64\",\"cpus\":8,\"memory\":17179869184}" ;;
  start) echo "colima $*" >>"$CALLS"; [ -f "$W/vm-fails" ] && exit 1
         while [ -f "$W/vm-slow" ]; do sleep 0.1; done
         touch "$W/vm" ;;
  stop) echo "colima $*" >>"$CALLS"; rm -f "$W/vm" ;;
esac
exit 0'
stub docker 'cat "$W/containers" 2>/dev/null; exit 0'
stub ntfy-mac 'echo "notify $*" >>"$CALLS"'
stub osascript 'echo "osascript $*" >>"$CALLS"'

export HOME="$TMP/home"
unset SUDO_BIN
NOW=1000000
rm_() { PATH="$STUB:$PATH" RUNNER_MODE_NOW="$NOW" /bin/bash "$HERE/runner-mode.sh" "$@"; }
tick() { RUNNER_MODE_MAX_TICKS=1 rm_ watch >"$TMP/tick.log" 2>&1; settle; }
# the background colima stub has written its effect
settle() { local pid; pid=$(awk '{print $2}' "$HOME/.local/state/runner-mode/vm-job" 2>/dev/null); [ -z "$pid" ] || while kill -0 "$pid" 2>/dev/null; do sleep 0.05; done; sleep 0.1; }
st() { rm_ status --json; }
field() { st | jq -c "$1"; }
calls() { grep -c -- "$1" "$CALLS" 2>/dev/null | tr -d ' '; }

world() { # ac, lid open, active, at home, rule installed, VM down
  rm -rf "$W" "$HOME"; mkdir -p "$W" "$HOME"; : >"$CALLS"
  echo "AC Power" >"$W/power"; echo 0 >"$W/disabled"; echo No >"$W/lid"; echo 5 >"$W/idle"
  echo "aa:bb:cc:dd:ee:1" >"$W/gateway"; touch "$W/rule"
}

echo "mode and home"
world
eq "default mode is auto" '"auto"' "$(field .mode)"
eq "no home recorded: home null" null "$(field .home)"
eq "no home recorded: off" '"off"' "$(field .state)"
eq "reason home-unset" '["home-unset"]' "$(field .reasons)"
rm_ home set >/dev/null; eq "home set" true "$(field .home)"
rm_ off >/dev/null; eq "off stored" '"off"' "$(field .mode)"
eq "off: reason mode-off" '["mode-off"]' "$(field .reasons)"
rm_ home clear >/dev/null; eq "home clear" null "$(field .home)"
rm_ nonsense >/dev/null 2>&1; eq "an unknown verb fails" 1 "$?"

echo "auto, home, ac"
world; rm_ home set >/dev/null; tick
eq "disablesleep set to 1" 1 "$(cat "$W/disabled")"
eq "caffeinate held" 1 "$(calls '^caffeinate -ims -w ')"
eq "the steps VM is started with its own profile" 1 "$(calls "colima start --profile steps --vm-type vz --vz-rosetta --cpus 8 --memory 16 --disk 100 --mount $HOME/.factory-steps:w --activate=false --ssh-config=false")"
eq "eligible" true "$(field .eligible)"
eq "serving" '"serving"' "$(field .state)"
eq "in use: 2 slots" '{"offered":2,"inUse":0,"why":"in-use"}' "$(field .slots)"
echo 601 >"$W/idle"; eq "idle 10 min: 4 slots" '{"offered":4,"inUse":0,"why":"idle"}' "$(field .slots)"
echo 5 >"$W/idle"; echo Yes >"$W/lid"; eq "lid closed but typing (docked): 2 slots" 2 "$(field .slots.offered)"
echo 601 >"$W/idle"; eq "lid closed and idle: 4 slots" 4 "$(field .slots.offered)"
echo 5 >"$W/idle"
printf 'a1\nb2\n' >"$W/containers"; eq "inUse counts containers" 2 "$(field .slots.inUse)"
: >"$CALLS"; tick
eq "a second tick changes nothing" 0 "$(calls '^sudo ')"
eq "and starts no second VM" 0 "$(calls '^colima start')"

echo "contract keys"
eq "top level" '["at","eligible","factoryLastSeen","home","idleSeconds","lidClosed","mode","power","reasons","schema","sleepDisabled","slots","state","sudoRule","vm"]' "$(field keys)"
eq "vm" '["arch","cpus","docker","memoryGiB","profile","running"]' "$(field '.vm|keys')"
eq "slots" '["inUse","offered","why"]' "$(field '.slots|keys')"
eq "values" "[1,\"ac\",\"steps\",8,16,\"aarch64\",\"unix://$HOME/.colima/steps/docker.sock\"]" "$(field '[.schema,.power,.vm.profile,.vm.cpus,.vm.memoryGiB,.vm.arch,.vm.docker]')"
eq "never probed" null "$(field .factoryLastSeen)"
eq "factory-unseen listed" true "$(field '.reasons|index("factory-unseen") != null')"
rm_ status --json --probe >/dev/null
eq "--probe records the factory" true "$(field '.factoryLastSeen|type == "string"')"
eq "and clears factory-unseen" '[]' "$(field .reasons)"

echo "battery in mode on"
world; rm_ on >/dev/null; tick; : >"$CALLS"
echo "Battery Power" >"$W/power"; tick
eq "disablesleep back to 0 within one tick" 0 "$(cat "$W/disabled")"
eq "through sudo" 1 "$(calls '^sudo -n /usr/bin/pmset -a disablesleep 0')"
eq "lid open: no sleepnow" 0 "$(calls 'pmset sleepnow')"
eq "still eligible and serving" '["serving",true]' "$(field '[.state,.eligible]')"
eq "reason battery" true "$(field '.reasons|index("battery") != null')"
echo "AC Power" >"$W/power"; tick
echo "Battery Power" >"$W/power"; echo Yes >"$W/lid"; : >"$CALLS"; tick
eq "unplugged with the lid shut: sleepnow" 1 "$(calls 'pmset sleepnow')"

echo "auto, away"
world; rm_ home set >/dev/null; tick
echo "11:22:33:44:55:66" >"$W/gateway"; : >"$CALLS"; NOW=$((NOW + 10)); tick
eq "away: off" '["off",false]' "$(field '[.state,.eligible]')"
eq "reason away" '["away"]' "$(field .reasons)"
eq "0 slots" 0 "$(field .slots.offered)"
eq "disablesleep 0" 0 "$(cat "$W/disabled")"
eq "idle VM stopped" 1 "$(calls '^colima stop --profile steps$')"
eq "default profile never touched" 0 "$(grep colima "$CALLS" | grep -vc -- '--profile steps' | tr -d ' ')"

echo "a Wi-Fi blip"
world; rm_ home set >/dev/null; tick
: >"$W/gateway"; NOW=$((NOW + 30)); eq "unreadable gateway keeps home" true "$(field .home)"
NOW=$((NOW + 60)); eq "but not for long" false "$(field .home)"

echo "draining"
world; rm_ on >/dev/null; tick
echo a1 >"$W/containers"; rm_ off >/dev/null; : >"$CALLS"; tick
eq "a running container keeps the VM" 0 "$(calls '^colima stop')"
eq "draining" '{"offered":0,"inUse":1,"why":"draining"}' "$(field .slots)"
NOW=$((NOW + 1801)); tick
eq "stopped after 30 min anyway" 1 "$(calls '^colima stop --profile steps$')"

echo "missing sudo rule"
world; rm "$W/rule"; rm_ on >/dev/null; tick
eq "blocked" '"blocked"' "$(field .state)"
eq "reason sudo-rule-missing" true "$(field '.reasons|index("sudo-rule-missing") != null')"
eq "sudoRule false" false "$(field .sudoRule)"
eq "no slots while blocked" 0 "$(field .slots.offered)"
eq "sudo is not run without the rule" 0 "$(calls '^sudo ')"
eq "no notification before 2 min" 0 "$(calls '^notify')"
NOW=$((NOW + 121)); tick
eq "notified after 2 min" 1 "$(calls 'notify .*runner-sudoers-install')"
NOW=$((NOW + 3600)); tick
eq "once per 24 h" 1 "$(calls '^notify')"
NOW=$((NOW + 86400)); tick
eq "again the next day" 2 "$(calls '^notify')"

echo "the rule vanishes while sleep is disabled"
world; rm_ on >/dev/null; tick; rm "$W/rule"; rm_ off >/dev/null; : >"$CALLS"; NOW=$((NOW + 61)); tick
eq "says that the Mac cannot sleep" 1 "$(calls 'notify .*cannot sleep')"

echo "a VM that does not start"
world; touch "$W/vm-fails"; rm_ on >/dev/null; tick
eq "reason vm-down once the start failed" true "$(field '.reasons|index("vm-down") != null')"
: >"$CALLS"; NOW=$((NOW + 121)); tick
eq "no retry before 5 min" 0 "$(calls '^colima start')"
eq "notified" 1 "$(calls 'notify .*does not start')"
NOW=$((NOW + 301)); tick
eq "retried after 5 min" 1 "$(calls '^colima start')"

echo "a VM that takes minutes"
world; touch "$W/vm-slow"; rm_ on >/dev/null
RUNNER_MODE_MAX_TICKS=1 rm_ watch >"$TMP/tick.log" 2>&1
eq "vm-starting while the start runs" true "$(field '.reasons|index("vm-starting") != null')"
eq "not vm-down" false "$(field '.reasons|index("vm-down") != null')"
RUNNER_MODE_MAX_TICKS=1 rm_ watch >"$TMP/tick.log" 2>&1
eq "no second start meanwhile" 1 "$(calls '^colima start')"
rm "$W/vm-slow"; settle
eq "serving once it is up" '"serving"' "$(field .state)"

echo "a hung docker"
world; rm_ on >/dev/null; tick
cp "$STUB/docker" "$TMP/docker.ok"
stub docker "trap '' ALRM; sleep 30" # a Go binary: the alarm does not end it
began=$(date +%s)
got=$(RUNNER_MODE_BOUND=1 rm_ status --json | jq -c .slots.inUse)
eq "status answers anyway" 0 "$got"
[ $(($(date +%s) - began)) -lt 15 ] && ok "within the time limit" || bad "within the time limit"
cp "$TMP/docker.ok" "$STUB/docker"

echo "stopping the agent"
world; rm_ on >/dev/null
PATH="$STUB:$PATH" RUNNER_MODE_NOW="$NOW" RUNNER_MODE_INTERVAL=30 /bin/bash "$HERE/runner-mode.sh" watch >"$TMP/watch.log" 2>&1 &
pid=$!
for _ in $(seq 100); do grep -q 'state=' "$TMP/watch.log" && break; sleep 0.1; done
kill "$pid"; wait "$pid" 2>/dev/null
eq "TERM releases disablesleep" 0 "$(cat "$W/disabled")"

echo "sudoers rule"
bash "$HERE/sudoers.sh" lint "$HERE/sudoers.d/runner-mode"; eq "passes the lint" 0 "$?"
eq "exactly the two lines" '__USER__ ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 1
__USER__ ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0' "$(grep -v '^#' "$HERE/sudoers.d/runner-mode" | grep -v '^$')"
if [ -x /usr/sbin/visudo ]; then
  sed 's/__USER__/jane.doe/' "$HERE/sudoers.d/runner-mode" >"$TMP/rule"
  /usr/sbin/visudo -cf "$TMP/rule" >/dev/null; eq "visudo accepts it" 0 "$?"
fi

echo
echo "runner-mode: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
