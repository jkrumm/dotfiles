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
  "-g ac") cat "$W/charger" 2>/dev/null ;;
  *) echo "pmset $*" >>"$CALLS" ;;
esac'
stub ioreg 'case "$*" in
  *AppleClamshellState*) echo "  |   \"AppleClamshellCausesSleep\" = $(cat "$W/lid-sleeps")"
    echo "  |   \"AppleClamshellState\" = $(cat "$W/lid")" ;;
  *) echo "    | |     \"HIDIdleTime\" = $(( $(cat "$W/idle") * 1000000000 ))" ;;
esac'
stub route '[ -s "$W/gateway" ] && echo "    gateway: 192.168.0.1"'
stub arp 'echo "? (192.168.0.1) at $(cat "$W/gateway") on en0 ifscope [ethernet]"'
stub sudo 'echo "sudo $*" >>"$CALLS.sudo"; exit 1' # runner mode needs no root: any call is a failure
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
export TZ=UTC # the expiry is 06:00 local time; the epochs below are UTC
NOW=1000000
rm_() { PATH="$STUB:$PATH" RUNNER_MODE_NOW="$NOW" /bin/bash "$HERE/runner-mode.sh" "$@"; }
tick() { RUNNER_MODE_MAX_TICKS=1 rm_ watch >"$TMP/tick.log" 2>&1; settle; }
# the background colima stub has written its effect
settle() { local pid; pid=$(awk '{print $2}' "$HOME/.local/state/runner-mode/vm-job" 2>/dev/null); [ -z "$pid" ] || while kill -0 "$pid" 2>/dev/null; do sleep 0.05; done; sleep 0.1; }
st() { rm_ status --json; }
field() { st | jq -c "$1"; }
calls() { grep -c -- "$1" "$CALLS" 2>/dev/null | tr -d ' '; }
# caffeinate is a background child that records itself a moment after the tick exits: wait up to 1 s for a record
caff() { for _ in $(seq 20); do grep -q '^caffeinate ' "$CALLS" 2>/dev/null && break; sleep 0.05; done; calls "$1"; }

world() { # ac, lid open (closing it would sleep), active, at home, VM down
  rm -rf "$W" "$HOME"; mkdir -p "$W" "$HOME"; : >"$CALLS"
  echo "AC Power" >"$W/power"; echo No >"$W/lid"; echo Yes >"$W/lid-sleeps"; echo 5 >"$W/idle"
  echo "aa:bb:cc:dd:ee:1" >"$W/gateway"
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

echo "off until 06:00, off forever"
world; rm_ off >/dev/null
eq "off until 06:00: the expiry is the next 06:00" 1058400 "$(cat "$HOME/.config/runner-mode/off-until")"
eq "off until 06:00: still off during the day" '"off"' "$(field .mode)"
NOW=1058400; eq "off until 06:00: auto at 06:00 the next morning" '"auto"' "$(field .mode)"; NOW=1000000
world; NOW=1044000; rm_ off >/dev/null; eq "off at 02:00: the expiry is 06:00 that morning" 1058400 "$(cat "$HOME/.config/runner-mode/off-until")"; NOW=1000000
world; rm_ off forever >/dev/null; NOW=$((1058400 + 864000)); eq "off forever: still off ten days on" '"off"' "$(field .mode)"; NOW=1000000
world; rm_ off >/dev/null; rm_ on >/dev/null; eq "on clears the expiry" no "$([ -e "$HOME/.config/runner-mode/off-until" ] && echo yes || echo no)"
rm_ off nope >/dev/null 2>&1; eq "off takes only forever" 1 "$?"

echo "auto, home, ac"
world; rm_ home set >/dev/null; tick
eq "caffeinate held" 1 "$(caff '^caffeinate -ims -w ')"
eq "the steps VM is started with its own profile" 1 "$(calls "colima start --profile steps --vm-type vz --vz-rosetta --cpus 10 --memory 16 --disk 100 --mount $HOME/.factory-steps:w --activate=false --ssh-config=false")"
eq "eligible" true "$(field .eligible)"
eq "serving" '"serving"' "$(field .state)"
eq "in use: 4 slots" '{"offered":4,"inUse":0,"why":"in-use"}' "$(field .slots)"
echo 601 >"$W/idle"; eq "idle 10 min: 8 slots" '{"offered":8,"inUse":0,"why":"idle"}' "$(field .slots)"
echo 5 >"$W/idle"; echo Yes >"$W/lid"; echo No >"$W/lid-sleeps"; eq "lid closed but typing (docked): 4 slots" 4 "$(field .slots.offered)"
echo 601 >"$W/idle"; eq "lid closed and idle: 8 slots" 8 "$(field .slots.offered)"
echo 5 >"$W/idle"
printf 'a1\nb2\n' >"$W/containers"; eq "inUse counts containers" 2 "$(field .slots.inUse)"
: >"$CALLS"; tick
eq "a second tick starts no second VM" 0 "$(calls '^colima start')"

echo "contract keys"
eq "top level" '["at","eligible","factoryLastSeen","home","idleSeconds","lidClosed","mode","power","reasons","schema","slots","state","vm"]' "$(field keys)"
eq "vm" '["arch","cpus","docker","memoryGiB","profile","running"]' "$(field '.vm|keys')"
eq "slots" '["inUse","offered","why"]' "$(field '.slots|keys')"
eq "values" "[2,\"ac\",\"steps\",8,16,\"aarch64\",\"unix://$HOME/.colima/steps/docker.sock\"]" "$(field '[.schema,.power,.vm.profile,.vm.cpus,.vm.memoryGiB,.vm.arch,.vm.docker]')"
eq "never probed" null "$(field .factoryLastSeen)"
eq "factory-unseen listed" true "$(field '.reasons|index("factory-unseen") != null')"
rm_ status --json --probe >/dev/null
eq "--probe records the factory" true "$(field '.factoryLastSeen|type == "string"')"
eq "and clears factory-unseen" '[]' "$(field .reasons)"

echo "battery in mode on"
world; echo "Battery Power" >"$W/power"; rm_ on >/dev/null; tick
eq "serving on battery with the lid open" '["serving",true]' "$(field '[.state,.eligible]')"
eq "reason battery" true "$(field '.reasons|index("battery") != null')"
eq "caffeinate held" 1 "$(caff '^caffeinate ')"

echo "a lid closed without a dock"
world; rm_ on >/dev/null; tick
echo Yes >"$W/lid"; : >"$CALLS"; NOW=$((NOW + 121)); tick; NOW=$((NOW + 121)); tick
eq "blocked" '"blocked"' "$(field .state)"
eq "reason lid-closed" true "$(field '.reasons|index("lid-closed") != null')"
eq "no slots" 0 "$(field .slots.offered)"
eq "the VM stays for the reopen" 0 "$(calls '^colima stop')"
eq "no notification" 0 "$(calls '^notify')"
for _ in 1 2 3; do NOW=$((NOW + 50)); tick; done
eq "awake for 2 min with the lid closed: serving" '"serving"' "$(field .state)"
NOW=$((NOW + 61)); eq "no tick for a minute: blocked again" 0 "$(field .slots.offered)"
tick; eq "a gap in the ticks starts the proof anew" '"blocked"' "$(field .state)"
echo No >"$W/lid"; eq "serving again once opened" '"serving"' "$(field .state)"
echo Yes >"$W/lid"; stub ioreg 'case "$*" in *AppleClamshellState*) echo "\"AppleClamshellState\" = Yes" ;; esac'
eq "an unreadable lid answer counts as sleeping" 0 "$(field .slots.offered)"
stub ioreg 'case "$*" in
  *AppleClamshellState*) echo "  |   \"AppleClamshellCausesSleep\" = $(cat "$W/lid-sleeps")"
    echo "  |   \"AppleClamshellState\" = $(cat "$W/lid")" ;;
  *) echo "    | |     \"HIDIdleTime\" = $(( $(cat "$W/idle") * 1000000000 ))" ;;
esac'

echo "auto, away"
world; rm_ home set >/dev/null; tick
echo "11:22:33:44:55:66" >"$W/gateway"; : >"$CALLS"; NOW=$((NOW + 10)); tick
eq "away: off" '["off",false]' "$(field '[.state,.eligible]')"
eq "reason away" '["away"]' "$(field .reasons)"
eq "0 slots" 0 "$(field .slots.offered)"
eq "the empty VM outlives a short loss" 0 "$(calls '^colima stop')"
NOW=$((NOW + 121)); tick
eq "and stops after 2 min" 1 "$(calls '^colima stop --profile steps$')"
eq "default profile never touched" 0 "$(grep colima "$CALLS" | grep -vc -- '--profile steps' | tr -d ' ')"

echo "taken away while a step runs"
world; rm_ home set >/dev/null; tick
echo a1 >"$W/containers"; echo "Battery Power" >"$W/power"; echo "11:22:33:44:55:66" >"$W/gateway"; : >"$CALLS"; tick
eq "0 slots at once" 0 "$(field .slots.offered)"
eq "caffeinate released at once" 0 "$(caff '^caffeinate ')"
NOW=$((NOW + 290)); tick; eq "the VM runs for the steps' last minutes" 0 "$(calls '^colima stop')"
NOW=$((NOW + 11)); tick; eq "stopped after 5 min, containers or not" 1 "$(calls '^colima stop --profile steps$')"

echo "on battery at home while a step runs"
world; rm_ home set >/dev/null; tick
echo a1 >"$W/containers"; echo "Battery Power" >"$W/power"; : >"$CALLS"; tick
NOW=$((NOW + 1790)); tick; eq "the step gets its 30 min" 0 "$(calls '^colima stop')"
NOW=$((NOW + 11)); tick; eq "then the VM stops" 1 "$(calls '^colima stop --profile steps$')"

echo "a power blip"
world; rm_ home set >/dev/null; tick
echo "Battery Power" >"$W/power"; : >"$CALLS"; tick
eq "battery: 0 slots" '["battery"]' "$(field .reasons)"
echo "AC Power" >"$W/power"; NOW=$((NOW + 10)); tick
eq "back on power: not yet" '["blocked",0,"power-settling"]' "$(field '[.state,.slots.offered,.reasons[0]]')"
NOW=$((NOW + 60)); tick
eq "serving after a minute of power" '["serving",4]' "$(field '[.state,.slots.offered]')"
eq "the VM never stopped" 0 "$(calls '^colima stop')"

echo "plugged in after hours of sleep on battery"
world; rm_ home set >/dev/null; tick
echo "Battery Power" >"$W/power"; tick
echo "AC Power" >"$W/power"; NOW=$((NOW + 7200))
eq "a status before the first tick: not yet" 0 "$(field .slots.offered)"
tick; eq "the first tick: not yet" '["blocked","power-settling"]' "$(field '[.state,.reasons[0]]')"
NOW=$((NOW + 60)); tick; eq "a minute later: serving" 4 "$(field .slots.offered)"

echo "a weak charger"
world; rm_ home set >/dev/null; tick
printf ' Wattage = 20W\n Current = 1650mA\n' >"$W/charger"; tick
eq "20 W: blocked" '["blocked",0,"weak-charger"]' "$(field '[.state,.slots.offered,.reasons[0]]')"
NOW=$((NOW + 121)); tick; eq "20 W: notified" 1 "$(calls 'notify .*gives 20 W')"
eq "20 W: the VM stays" 0 "$(calls '^colima stop')"
rm_ on >/dev/null; eq "mode on serves anyway" '"serving"' "$(field .state)"; rm_ auto >/dev/null
printf ' Wattage = 86W\n' >"$W/charger"; eq "86 W: serving" '"serving"' "$(field .state)"
echo "No adapter attached." >"$W/charger"; eq "no figure: serving" '"serving"' "$(field .state)"

echo "a Wi-Fi blip"
world; rm_ home set >/dev/null; tick
: >"$W/gateway"; NOW=$((NOW + 30)); eq "unreadable gateway keeps home" true "$(field .home)"
NOW=$((NOW + 60)); eq "but not for long" false "$(field .home)"

echo "draining"
world; rm_ on >/dev/null; tick
echo a1 >"$W/containers"; rm_ off >/dev/null; : >"$CALLS"; tick
eq "a running container keeps the VM" 0 "$(calls '^colima stop')"
eq "and keeps the Mac awake on mains power" 1 "$(caff '^caffeinate ')"
echo "Battery Power" >"$W/power"; : >"$CALLS"; tick; eq "not on battery" 0 "$(caff '^caffeinate ')"; echo "AC Power" >"$W/power"
eq "draining" '{"offered":0,"inUse":1,"why":"draining"}' "$(field .slots)"
NOW=$((NOW + 1801)); tick
eq "stopped after 30 min anyway" 1 "$(calls '^colima stop --profile steps$')"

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

echo "auto, absent: no input for 48 h"
world; rm_ home set >/dev/null; echo 180000 >"$W/idle"; : >"$CALLS"; tick
eq "absent: off" '["off",false]' "$(field '[.state,.eligible]')"
eq "reason absent" '["absent"]' "$(field .reasons)"
eq "0 slots" 0 "$(field .slots.offered)"
eq "no VM started" 0 "$(calls '^colima start')"
eq "no caffeinate" 0 "$(caff '^caffeinate ')"

echo "auto, 47 h without input"
world; rm_ home set >/dev/null; echo 169200 >"$W/idle"; tick
eq "serving as before" '["serving",true]' "$(field '[.state,.eligible]')"
eq "no absent reason" false "$(field '.reasons|index("absent") != null')"

echo "on, 50 h without input"
world; rm_ on >/dev/null; echo 180000 >"$W/idle"; tick
eq "on ignores absence" '["serving",true]' "$(field '[.state,.eligible]')"

echo "absent while the steps drain"
world; rm_ home set >/dev/null; tick
printf 'a1\n' >"$W/containers"; echo 180000 >"$W/idle"; : >"$CALLS"; tick
eq "absent: off, a container still runs" '["off",1]' "$(field '[.state,.slots.inUse]')"
eq "caffeinate held while the steps drain" 1 "$(caff '^caffeinate -ims -w ')"
eq "the VM stays while a container runs" 0 "$(calls '^colima stop')"
eq "draining" '{"offered":0,"inUse":1,"why":"draining"}' "$(field .slots)"
NOW=$((NOW + 1801)); : >"$CALLS"; tick
eq "DRAIN_MAX passed: caffeinate released" 0 "$(caff '^caffeinate ')"
eq "and the VM stopped" 1 "$(calls '^colima stop --profile steps$')"

echo "absent with no container"
world; rm_ home set >/dev/null; tick
echo 180000 >"$W/idle"; : >"$CALLS"; tick
eq "0 containers: caffeinate released" 0 "$(caff '^caffeinate ')"
eq "and the VM stopped" 1 "$(calls '^colima stop --profile steps$')"

echo "absent, then input again"
world; rm_ home set >/dev/null; tick
printf 'a1\n' >"$W/containers"; echo 180000 >"$W/idle"; tick
echo 5 >"$W/idle"; NOW=$((NOW + 10)); tick
eq "the next input serves again" '["serving",true]' "$(field '[.state,.eligible]')"
eq "no absent reason" false "$(field '.reasons|index("absent") != null')"

echo "stopping the agent"
world; rm_ on >/dev/null
PATH="$STUB:$PATH" RUNNER_MODE_NOW="$NOW" RUNNER_MODE_INTERVAL=30 /bin/bash "$HERE/runner-mode.sh" watch >"$TMP/watch.log" 2>&1 &
pid=$!
for _ in $(seq 100); do grep -q 'state=' "$TMP/watch.log" && break; sleep 0.1; done
kill "$pid"; wait "$pid" 2>/dev/null
eq "TERM ends the loop" 1 "$(grep -c ' stopped$' "$TMP/watch.log")"
[ -e "$CALLS.sudo" ] && bad "no run ever called sudo" "($(head -n 1 "$CALLS.sudo"))" || ok "no run ever called sudo"

echo
echo "runner-mode: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
