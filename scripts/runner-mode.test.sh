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
  "-g ps") echo "Now drawing from '"'"'$(cat "$W/power")'"'"'"
    [ ! -f "$W/pct" ] || printf " -InternalBattery-0 (id=1)\t%s%%; discharging; 3:00 remaining present: true\n" "$(cat "$W/pct")" ;;
  "-g") cat "$W/settings" 2>/dev/null ;;
  "-g ac") cat "$W/charger" 2>/dev/null ;;
  *) echo "pmset $*" >>"$CALLS" ;;
esac'
stub ioreg 'case "$*" in
  *AppleClamshellState*) echo "  |   \"AppleClamshellCausesSleep\" = $(cat "$W/lid-sleeps")"
    echo "  |   \"AppleClamshellState\" = $(cat "$W/lid")" ;;
  *DisplayAttributes*) cat "$W/displays" 2>/dev/null ;;
  *) echo "    | |     \"HIDIdleTime\" = $(( $(cat "$W/idle") * 1000000000 ))" ;;
esac'
stub route '[ -s "$W/gateway" ] && echo "    gateway: 192.168.0.1"'
stub arp 'echo "? (192.168.0.1) at $(cat "$W/gateway") on en0 ifscope [ethernet]"'
stub sudo 'echo "sudo $*" >>"$CALLS.sudo"; exit 1' # runner mode needs no root: any call is a failure
stub caffeinate 'echo "caffeinate $*" >>"$CALLS"'
stub colima 'case "$1" in
  list) echo "{\"name\":\"default\",\"status\":\"Running\",\"arch\":\"aarch64\",\"cpus\":2,\"memory\":4294967296}"
        [ -f "$W/vm" ] && echo "{\"name\":\"steps\",\"status\":\"Running\",\"arch\":\"aarch64\",\"cpus\":8,\"memory\":$(( $(cat "$W/vm") * 1073741824 ))}"
        [ -f "$W/other" ] && echo "{\"name\":\"bigstep\",\"status\":\"$(cat "$W/other-status" 2>/dev/null || echo Running)\",\"arch\":\"aarch64\",\"cpus\":4,\"memory\":$(( $(cat "$W/other") * 1073741824 ))}" ;;
  start) echo "colima $*" >>"$CALLS"; [ -f "$W/vm-fails" ] && exit 1
         while [ -f "$W/vm-slow" ]; do sleep 0.1; done
         echo "$*" | sed "s/.*--memory \([0-9]*\).*/\1/" >"$W/vm" ;;
  stop) echo "colima $*" >>"$CALLS"; rm -f "$W/vm" ;;
  ssh) echo "$*" >>"$CALLS.ssh"
       case "$*" in
         *"bash -s -- "*) cat >/dev/null; [ -f "$W/clock-dead" ] && { echo "no route"; exit 255; }; cat "$W/clock" 2>/dev/null || echo unchanged ;;
         *"bash -s"*) cat >/dev/null; [ -f "$W/stale-dns" ] && { rm -f "$W/stale-dns" "$W/no-dns"; echo changed; exit 0; }; echo unchanged ;;
         *getent*) [ ! -f "$W/no-dns" ] || exit 2 ;;
       esac ;;
esac
exit 0'
# $W/containers: one running container per line (its id and name). A factory-box-* idles unless $W/busy-<name> exists.
stub docker 'case "$3" in
  ps) while read -r c; do echo "$c $c"; done 2>/dev/null <"$W/containers" ;;
  top) [ ! -f "$W/top-dead" ] || exit 1
       echo "PID COMMAND"
       echo "11 /sbin/docker-init -- bun /factory/agent.js serve /w /factory/state /tmp/box.sock"
       echo "12 bun /factory/agent.js serve /w /factory/state /tmp/box.sock"
       [ ! -f "$W/busy-$4" ] || echo "13 sh -c make check" ;;
esac
exit 0'
# never the real collector: the body of each post is one line of $CALLS.posts
stub curl 'echo "curl $*" >>"$CALLS.curl"; cat >>"$CALLS.posts"; [ -f "$W/collector-dead" ] && exit 7; exit 0'
stub ntfy-mac 'echo "notify $*" >>"$CALLS"'
stub osascript 'echo "osascript $*" >>"$CALLS"'
stub sysctl '[ -f "$W/total-mem" ] && cat "$W/total-mem"; exit 0'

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
  rm -rf "$W" "$HOME"; mkdir -p "$W" "$HOME"; : >"$CALLS"; rm -f "$CALLS.posts" "$CALLS.curl" "$CALLS.ssh"
  echo "AC Power" >"$W/power"; echo No >"$W/lid"; echo Yes >"$W/lid-sleeps"; echo 5 >"$W/idle"
  echo "aa:bb:cc:dd:ee:1" >"$W/gateway"; echo 76 >"$W/pct"; printf ' powermode            0\n' >"$W/settings"
  echo 34359738368 >"$W/total-mem"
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
eq "the steps VM is started with its own profile" 1 "$(calls "colima start --profile steps --vm-type vz --vz-rosetta --cpus 10 --memory 10 --disk 100 --mount $HOME/.factory-steps:w --activate=false --ssh-config=false")"
eq "eligible" true "$(field .eligible)"
eq "serving" '"serving"' "$(field .state)"
eq "in use: 6 slots" '{"offered":6,"inUse":0,"why":"in-use"}' "$(field .slots)"
echo 601 >"$W/idle"; eq "idle 10 min, small VM: 6 slots" '{"offered":6,"inUse":0,"why":"idle"}' "$(field .slots)"
echo 18 >"$W/vm"; eq "idle 10 min, large VM: 8 slots" '{"offered":8,"inUse":0,"why":"idle"}' "$(field .slots)"
echo 5 >"$W/idle"; echo 10 >"$W/vm"; echo Yes >"$W/lid"; echo No >"$W/lid-sleeps"; eq "lid closed but typing (docked): 6 slots" 6 "$(field .slots.offered)"
echo 601 >"$W/idle"; echo 18 >"$W/vm"; eq "lid closed and idle: 8 slots" 8 "$(field .slots.offered)"
echo 5 >"$W/idle"; echo 10 >"$W/vm"
printf 'a1\nb2\n' >"$W/containers"; eq "inUse counts containers" 2 "$(field .slots.inUse)"
: >"$CALLS"; tick
eq "a second tick starts no second VM" 0 "$(calls '^colima start')"

echo "the HDMI dummy"
panel='"DisplayAttributes" = {"ProductAttributes"={"ManufacturerID"="00-10-fa","ProductID"=54100216591425}}'
dummy='"DisplayAttributes" = {"ProductAttributes"={"ManufacturerID"="UGR","SerialNumber"=538968592,"ProductName"="UGREEN"}}'
other='"DisplayAttributes" = {"ProductAttributes"={"ManufacturerID"="UGR","SerialNumber"=5389685921,"ProductName"="UGREEN"}}'
world; rm_ home set >/dev/null; echo "aa:bb:cc:dd:ee:2" >"$W/gateway"; printf '%s\n%s\n' "$panel" "$other" >"$W/displays"
eq "away, another display: off" '["off",["away"],false]' "$(field '[.state,.reasons,.dummy]')"
printf '%s\n%s\n' "$panel" "$dummy" >"$W/displays"; tick
eq "away with the dummy: caffeinate held" 1 "$(caff '^caffeinate -ims -w ')"
eq "away with the dummy: serving" '["serving",[],false,true,6]' "$(field '[.state,.reasons - ["factory-unseen"],.home,.dummy,.slots.offered]')"
echo Yes >"$W/lid"; echo No >"$W/lid-sleeps"; echo 259200 >"$W/idle"; echo 18 >"$W/vm"
eq "lid closed, three days without input: still serving 8" '["serving",8]' "$(field '[.state,.slots.offered]')"
echo "Battery Power" >"$W/power"; eq "the dummy on battery: serving" '["serving",["battery"]]' "$(field '[.state,.reasons - ["factory-unseen"]]')"
echo "AC Power" >"$W/power"; rm_ off >/dev/null; eq "off wins over the dummy" '"off"' "$(field .state)"
rm_ auto >/dev/null; echo 5 >"$W/idle"; rm -f "$W/displays"; eq "the dummy pulled away from home: off" '["off",["away"]]' "$(field '[.state,.reasons]')"

echo "the clock rule"
clocked() { touch "$CALLS.ssh"; grep -c -- "^ssh -p $1 -- sudo bash -s -- [0-9]" "$CALLS.ssh" | tr -d ' '; }
world; rm_ home set >/dev/null; tick; echo 8 >"$W/other"; echo changed >"$W/clock"; NOW=$((NOW + 61)); tick
eq "put on the steps VM" 1 "$(clocked steps)"
eq "and on the bigstep VM" 1 "$(clocked bigstep)"
eq "never on the default VM" 0 "$(clocked default)"
eq "a change is logged for each" 2 "$(grep -c 'vm clock .*: changed' "$TMP/tick.log")"
NOW=$((NOW + 30)); tick; eq "not again within the minute" 1 "$(clocked steps)"
NOW=$((NOW + 31)); tick; eq "the same outcome is not logged twice" 0 "$(grep -c 'vm clock' "$TMP/tick.log")"
touch "$W/clock-dead"; NOW=$((NOW + 61)); tick
eq "a VM that does not answer is named" 1 "$(grep -c 'vm clock steps: failed: no route' "$TMP/tick.log")"
world; rm_ home set >/dev/null; echo 8 >"$W/other"; echo Stopped >"$W/other-status"; tick
eq "a stopped VM is not asked" 0 "$(clocked bigstep)"

echo "names in the steps VM"
world; rm_ home set >/dev/null; tick; tick
eq "a name resolves: serving" '["serving",6]' "$(field '[.state,.slots.offered]')"
eq "the resolver is asked in the steps VM alone" 0 "$(grep -vc -- '^ssh -p steps -- ' "$CALLS.ssh" | tr -d ' ')"
touch "$W/no-dns"; NOW=$((NOW + 61)); tick
eq "no name resolves: nothing offered" '["blocked",["vm-no-dns"],0]' "$(field '[.state,.reasons - ["factory-unseen"],.slots.offered]')"
touch "$W/stale-dns"; NOW=$((NOW + 30)); tick
eq "not asked again within the minute" 0 "$(field .slots.offered)"
NOW=$((NOW + 31)); tick
eq "a stale resolver is derived again" 1 "$(grep -c 'resolver was stale' "$TMP/tick.log")"
eq "and the slots are back" '["serving",[],6]' "$(field '[.state,.reasons - ["factory-unseen"],.slots.offered]')"
touch "$W/no-dns"; NOW=$((NOW + 61)); tick; rm_ off >/dev/null; NOW=$((NOW + 1)); tick; tick; rm_ auto >/dev/null; rm -f "$W/no-dns"; tick
eq "a VM started anew carries no old answer" '["serving",6]' "$(field '[.state,.slots.offered]')"
NOW=1000000

echo "contract keys"
eq "top level" '["at","batteryPct","dummy","eligible","factoryLastSeen","home","idleSeconds","lidClosed","mode","power","reasons","schema","slots","state","vm"]' "$(field keys)"
eq "vm" '["arch","cpus","docker","memoryGiB","profile","running"]' "$(field '.vm|keys')"
eq "slots" '["inUse","offered","why"]' "$(field '.slots|keys')"
eq "values" "[2,\"ac\",\"steps\",8,10,\"aarch64\",\"unix://$HOME/.colima/steps/docker.sock\"]" "$(field '[.schema,.power,.vm.profile,.vm.cpus,.vm.memoryGiB,.vm.arch,.vm.docker]')"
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

echo "battery floor, auto"
pct() { echo "$1" >"$W/pct"; }
offer() { field '[.state,.slots.offered,.reasons - ["factory-unseen"]]'; }
unplugged() { world; rm_ home set >/dev/null; tick; echo "Battery Power" >"$W/power"; pct "$1"; : >"$CALLS"; NOW=$((NOW + 10)); tick; }
unplugged 76
eq "at 76 %: serving" '["serving",6,["battery"]]' "$(offer)"
eq "and batteryPct is told" 76 "$(field .batteryPct)"
pct 50; tick; eq "at the floor of 50 %: serving" 6 "$(field .slots.offered)"
: >"$CALLS"; pct 49; tick; eq "at 49 %: nothing" '["off",0,["battery","battery-low"]]' "$(offer)"
eq "and nothing keeps the Mac awake" 0 "$(caff '^caffeinate ')"
pct 55; tick; eq "at 55 % after a stop: still nothing" '["off",0,["battery","battery-low"]]' "$(offer)"
pct 60; eq "status at 60 %, before a tick: eligible" true "$(field .eligible)"
tick; NOW=$((NOW + 10)); tick; eq "at 60 %: serving" 6 "$(field .slots.offered)"
pct 55; tick; eq "and on at 55 % from there" 6 "$(field .slots.offered)"
pct 49; tick; echo "AC Power" >"$W/power"; tick; echo "Battery Power" >"$W/power"; pct 55; tick
eq "mains power ends the wait for 60 %" true "$(field .eligible)"
unplugged 76; rm "$W/pct"; tick
eq "an unreadable charge: nothing" '["off",0,["battery","battery-low"]]' "$(offer)"
eq "batteryPct null" null "$(field .batteryPct)"
unplugged 76; echo " powermode            1" >"$W/settings"; tick
eq "Low Power Mode: nothing" '["off",0,["battery","low-power"]]' "$(offer)"
echo " lowpowermode         1" >"$W/settings"; eq "also under its other name" 0 "$(field .slots.offered)"
: >"$W/settings"; eq "unreadable power settings count as Low Power Mode" 0 "$(field .slots.offered)"
echo "AC Power" >"$W/power"; echo " powermode            1" >"$W/settings"; NOW=$((NOW + 10)); tick; NOW=$((NOW + 60)); tick
eq "Low Power Mode on mains power: serving" '"serving"' "$(field .state)"
unplugged 76; echo 180000 >"$W/idle"; eq "absent on battery too" '["off",0,["absent","battery"]]' "$(offer)"
unplugged 76; rm_ battery 80 >/dev/null; eq "a floor of 80 %" '["off",0,["battery","battery-low"]]' "$(offer)"
rm_ battery off >/dev/null; eq "off: auto serves on mains power only" '["off",0,["battery"]]' "$(offer)"
rm_ battery 0 >/dev/null 2>&1; eq "0 is no floor" 1 "$?"
rm_ battery nope >/dev/null 2>&1; eq "nor is a word" 1 "$?"

echo "battery floor, mode on"
world; echo "Battery Power" >"$W/power"; pct 25; rm_ on >/dev/null; tick
eq "at 25 %: serving" '"serving"' "$(field .state)"
echo " powermode            1" >"$W/settings"; eq "Low Power Mode does not stop mode on" '"serving"' "$(field .state)"
: >"$CALLS"; pct 19; tick; eq "at 19 %: nothing" '["off",0,["battery","battery-low"]]' "$(offer)"
eq "nothing keeps the Mac awake" 0 "$(caff '^caffeinate ')"
pct 45; tick; eq "nothing until mains power is back" 0 "$(field .slots.offered)"
echo "AC Power" >"$W/power"; tick; NOW=$((NOW + 10)); tick; eq "mains power: serving" '"serving"' "$(field .state)"

echo "battery: the VM is not grown"
world; echo "Battery Power" >"$W/power"; rm_ on >/dev/null; echo 1800 >"$W/idle"; tick
eq "a start on battery is small" 10 "$(cat "$W/vm")"
: >"$CALLS"; NOW=$((NOW + 10)); tick; eq "and no grow" 0 "$(calls '^colima')"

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
  *DisplayAttributes*) cat "$W/displays" 2>/dev/null ;;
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
world; rm_ home set >/dev/null; rm_ battery off >/dev/null; tick
echo a1 >"$W/containers"; echo "Battery Power" >"$W/power"; : >"$CALLS"; tick
NOW=$((NOW + 1790)); tick; eq "the step gets its 30 min" 0 "$(calls '^colima stop')"
NOW=$((NOW + 11)); tick; eq "then the VM stops" 1 "$(calls '^colima stop --profile steps$')"

echo "a power blip"
world; rm_ home set >/dev/null; rm_ battery off >/dev/null; tick
echo "Battery Power" >"$W/power"; : >"$CALLS"; tick
eq "battery: 0 slots" '["battery"]' "$(field .reasons)"
echo "AC Power" >"$W/power"; NOW=$((NOW + 10)); tick
eq "back on power: not yet" '["blocked",0,"power-settling"]' "$(field '[.state,.slots.offered,.reasons[0]]')"
NOW=$((NOW + 60)); tick
eq "serving after a minute of power" '["serving",6]' "$(field '[.state,.slots.offered]')"
eq "the VM never stopped" 0 "$(calls '^colima stop')"

echo "plugged in after hours of sleep on battery"
world; rm_ home set >/dev/null; tick
echo "Battery Power" >"$W/power"; tick
echo "AC Power" >"$W/power"; NOW=$((NOW + 7200))
eq "a status before the first tick: not yet" 0 "$(field .slots.offered)"
tick; eq "the first tick: not yet" '["blocked","power-settling"]' "$(field '[.state,.reasons[0]]')"
NOW=$((NOW + 60)); tick; eq "a minute later: serving" 6 "$(field .slots.offered)"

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

echo "warm boxes"
boxes() { for i in $(seq 17); do echo "factory-box-$i"; done >"$W/containers"; }
world; rm_ on >/dev/null; tick; boxes
eq "17 idle boxes: none in use" 0 "$(field .slots.inUse)"
rm_ off >/dev/null; : >"$CALLS"; tick
eq "17 idle boxes and no run: the VM stops on the next tick" 1 "$(calls '^colima stop --profile steps$')"
eq "and nothing keeps the Mac awake" 0 "$(caff '^caffeinate ')"
world; rm_ on >/dev/null; tick; boxes; touch "$W/busy-factory-box-9"; rm_ off >/dev/null; : >"$CALLS"; tick
eq "one box with a run holds the VM" '[0,1]' "[$(calls '^colima stop'),$(field .slots.inUse)]"
eq "and the Mac awake" 1 "$(caff '^caffeinate ')"
world; rm_ on >/dev/null; tick; echo factory-box-1-install >"$W/containers"; echo x >"$W/busy-factory-box-1-install"
eq "a box's install container is work" 1 "$(field .slots.inUse)"
world; rm_ on >/dev/null; tick; boxes; touch "$W/top-dead"; rm_ off >/dev/null; : >"$CALLS"; tick
eq "boxes that cannot be read hold the VM" 0 "$(calls '^colima stop')"
eq "and are unknown, not 0" null "$(field .slots.inUse)"
world; rm_ home set >/dev/null; tick; boxes; echo 1800 >"$W/idle"; : >"$CALLS"; tick
eq "idle boxes hold no resize" 1 "$(calls '^colima stop --profile steps$')"
world; rm_ on >/dev/null; tick; cp "$STUB/docker" "$TMP/docker.ok"; stub docker 'exit 1'; rm_ off >/dev/null; : >"$CALLS"; tick
eq "an unreadable docker holds the VM" '[0,null]' "[$(calls '^colima stop'),$(field .slots.inUse)]"
cp "$TMP/docker.ok" "$STUB/docker"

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
eq "status answers anyway, in use unknown" null "$got"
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

vm() { cat "$W/vm" 2>/dev/null; }
# a serving Mac with the small VM, then idle for <seconds>
idle_for() { world; rm_ home set >/dev/null; tick; echo "$1" >"$W/idle"; : >"$CALLS"; tick; }

echo "resize: 10 minutes idle"
idle_for 600
eq "no restart" 0 "$(calls '^colima')"
eq "the small VM offers 6" '["serving",6]' "$(field '[.state,.slots.offered]')"

echo "resize: 30 minutes idle, no container"
idle_for 1800
eq "the VM stops to grow" 1 "$(calls '^colima stop --profile steps$')"
eq "reason vm-resizing" '["blocked",0,true]' "$(field '[.state,.slots.offered,(.reasons|index("vm-resizing") != null)]')"
NOW=$((NOW + 10)); tick
eq "and starts large" 1 "$(calls '^colima start .*--memory 18 ')"
NOW=$((NOW + 10)); tick
eq "large: 8 slots, no reason" '["serving",8,18]' "$(field '[.state,.slots.offered,.vm.memoryGiB]')"
eq "no resizing left" no "$([ -e "$HOME/.local/state/runner-mode/resizing" ] && echo yes || echo no)"

echo "resize: input back, no container"
echo 5 >"$W/idle"; : >"$CALLS"
eq "status offers nothing at once" 0 "$(field .slots.offered)"
tick; eq "a shrink needs no hour: stops at once" 1 "$(calls '^colima stop --profile steps$')"
NOW=$((NOW + 10)); tick; NOW=$((NOW + 10)); tick
eq "restarted small" 10 "$(vm)"
eq "serving 6" '["serving",6]' "$(field '[.state,.slots.offered]')"

echo "resize: one an hour"
echo 1800 >"$W/idle"; : >"$CALLS"; NOW=$((NOW + 60)); tick
eq "no grow within the hour" 0 "$(calls '^colima')"
eq "the small VM keeps offering 6" 6 "$(field .slots.offered)"
NOW=$((NOW + 3600)); tick
eq "grows after the hour" 1 "$(calls '^colima stop')"

echo "resize: input back with a step running"
idle_for 1800; NOW=$((NOW + 10)); tick
echo a1 >"$W/containers"; echo 5 >"$W/idle"; : >"$CALLS"; NOW=$((NOW + 10)); tick
eq "waits for the step, offers nothing" '["blocked",0,1]' "$(field '[.state,.slots.offered,.slots.inUse]')"
NOW=$((NOW + 200)); tick; eq "still waiting" 0 "$(calls '^colima stop')"
rm "$W/containers"; NOW=$((NOW + 10)); tick
eq "stops once the step is done" 1 "$(calls '^colima stop --profile steps$')"

echo "resize: the 5 minute limit"
idle_for 1800; NOW=$((NOW + 10)); tick
echo a1 >"$W/containers"; echo 5 >"$W/idle"; : >"$CALLS"; NOW=$((NOW + 10)); tick
NOW=$((NOW + 299)); tick; eq "not before 5 min" 0 "$(calls '^colima stop')"
NOW=$((NOW + 1)); tick; eq "after 5 min, step or not" 1 "$(calls '^colima stop --profile steps$')"

echo "resize: a grow waits for the steps, and input drops it"
world; rm_ home set >/dev/null; tick
echo a1 >"$W/containers"; echo 1800 >"$W/idle"; : >"$CALLS"; tick
eq "a grow waits too" '[0,0]' "[$(calls '^colima'),$(field .slots.offered)]"
echo 5 >"$W/idle"; NOW=$((NOW + 10)); tick
eq "input back: the grow is dropped" '["serving",6]' "$(field '[.state,.slots.offered]')"
rm "$W/containers"; echo 1800 >"$W/idle"; NOW=$((NOW + 10)); tick
eq "and it cost no hour" 1 "$(calls '^colima stop')"

echo "resize: left to work (dummy in, lid closed) beside another VM"
left() { world; NOW=1000000; echo "$dummy" >"$W/displays"; echo Yes >"$W/lid"; echo No >"$W/lid-sleeps"; echo 8 >"$W/other"; echo 10 >"$W/vm"; echo 700 >"$W/idle"; }
left; tick; eq "after 10 min it drains the small VM" 1 "$(calls '^colima stop --profile steps$')"
NOW=$((NOW + 10)); tick; tick
eq "and starts at 14 GiB" 1 "$(calls '^colima start .*--memory 14 ')"
eq "14 GiB: 8 slots" '["serving",8,14]' "$(field '[.state,.slots.offered,.vm.memoryGiB]')"
NOW=$((NOW + 4000)); : >"$CALLS"; tick; eq "14 GiB stays while the room does" 0 "$(calls '^colima')"
echo No >"$W/lid"; echo 5 >"$W/idle"; NOW=$((NOW + 10)); tick; tick; eq "he opens it: back to 10 GiB" 1 "$(calls '^colima start .*--memory 10 ')"
left; echo 18 >"$W/vm"; tick; NOW=$((NOW + 10)); tick; tick; NOW=$((NOW + 10)); tick
eq "18 GiB without its room restarts once, at 14" '[1,14]' "[$(calls '^colima start'),$(cat "$W/vm")]"
left; echo No >"$W/lid"; tick; eq "lid open: small, 18 has no room" 0 "$(calls '^colima stop')"
NOW=1000000

echo "resize: a large start that fails"
idle_for 1800; touch "$W/vm-fails"; NOW=$((NOW + 10)); tick
eq "tried large" 1 "$(calls '^colima start .*--memory 18 ')"
NOW=$((NOW + 10)); tick
eq "reason vm-down" true "$(field '.reasons|index("vm-down") != null and index("vm-resizing") == null')"
rm "$W/vm-fails"; : >"$CALLS"; NOW=$((NOW + 301)); tick
eq "the retry is small" 1 "$(calls '^colima start .*--memory 10 ')"
NOW=$((NOW + 10)); tick; eq "serving 6 on it" '["serving",6]' "$(field '[.state,.slots.offered]')"

echo "resize: a small start that fails after a shrink"
idle_for 1800; NOW=$((NOW + 10)); tick
echo 5 >"$W/idle"; NOW=$((NOW + 10)); tick; touch "$W/vm-fails"; NOW=$((NOW + 10)); tick; NOW=$((NOW + 10)); tick
eq "reason vm-down" true "$(field '.reasons|index("vm-down") != null')"
rm "$W/vm-fails"; NOW=$((NOW + 301)); tick; NOW=$((NOW + 10)); tick
eq "back, small" '[10,"serving"]' "[$(vm),$(field .state)]"

echo "resize: an unreadable idle time"
idle_for 1800; NOW=$((NOW + 10)); tick
stub ioreg 'case "$*" in
  *AppleClamshellState*) echo "\"AppleClamshellState\" = No" ;;
esac'
: >"$CALLS"; NOW=$((NOW + 10)); tick
eq "no shrink on a guess" 0 "$(calls '^colima')"
stub ioreg 'case "$*" in
  *AppleClamshellState*) echo "  |   \"AppleClamshellCausesSleep\" = $(cat "$W/lid-sleeps")"
    echo "  |   \"AppleClamshellState\" = $(cat "$W/lid")" ;;
  *DisplayAttributes*) cat "$W/displays" 2>/dev/null ;;
  *) echo "    | |     \"HIDIdleTime\" = $(( $(cat "$W/idle") * 1000000000 ))" ;;
esac'

echo "a first start after long idle is large"
world; rm_ on >/dev/null; echo 1800 >"$W/idle"; tick
eq "18 GiB" 18 "$(vm)"

echo "other Colima VMs and the large size"
world; rm_ on >/dev/null; echo 8 >"$W/other"; echo 1800 >"$W/idle"; tick
eq "an 8 GiB profile beside the default 4: the first start is small" 10 "$(vm)"
: >"$CALLS"; NOW=$((NOW + 10)); tick
eq "idle 30 min, no room: no grow" 0 "$(calls '^colima stop')"
eq "small, and the reason: 6 slots, memory-shared" '["serving",6,true]' "$(field '[.state,.slots.offered,(.reasons|index("memory-shared") != null)]')"
world; rm_ on >/dev/null; echo 8 >"$W/other"; echo Stopped >"$W/other-status"; echo 1800 >"$W/idle"; tick
eq "a stopped profile is not counted: large" 18 "$(vm)"
world; rm "$W/total-mem"; rm_ on >/dev/null; echo 1800 >"$W/idle"; tick
eq "no readable Mac memory: no large start" 10 "$(vm)"
world; rm_ on >/dev/null; echo 1800 >"$W/idle"; tick
rm "$W/total-mem"; : >"$CALLS"; tick
eq "no readable Mac memory does not drain a running large VM" 0 "$(calls '^colima stop')"
eq "and names no memory-shared" false "$(field '.reasons|index("memory-shared") != null')"
world; rm_ on >/dev/null; echo 1800 >"$W/idle"; tick
eq "alone, after 30 min: large" 18 "$(vm)"
echo 8 >"$W/other"; : >"$CALLS"; tick
eq "a profile starts beside the large VM: it drains and stops" 1 "$(calls '^colima stop --profile steps$')"
eq "reason vm-resizing" true "$(field '.reasons|index("vm-resizing") != null')"
NOW=$((NOW + 10)); tick
eq "and restarts small" 1 "$(calls '^colima start .*--memory 10 ')"
eq "10 GiB" 10 "$(vm)"
rm "$W/other"; NOW=$((NOW + 3600)); : >"$CALLS"; tick
eq "the other profile gone, idle 30 min: the steps VM drains to grow" 1 "$(calls '^colima stop --profile steps$')"
NOW=$((NOW + 10)); tick
eq "and starts large again" 1 "$(calls '^colima start .*--memory 18 ')"
eq "18 GiB" 18 "$(vm)"

echo "the post to host-agent"
# the newest post: <jq filter over {state, reason, steps, offered}>
post() { tail -n 1 "$CALLS.posts" | jq -c '.resourceMetrics[0].scopeMetrics[0].metrics
  | (map({(.name): .gauge.dataPoints[0]}) | add) as $m
  | {state: ($m["runner.state"].attributes[0].value.stringValue), reason: ($m["runner.state"].attributes[1].value.stringValue),
     steps: $m["runner.steps.running"].asInt, offered: $m["runner.slots.offered"].asInt}'" | $1"; }
world; rm_ home set >/dev/null; tick; NOW=$((NOW + 30)); : >"$CALLS.curl"; tick
eq "posted to the loopback collector within 2 s" 1 "$(grep -c -- '-m 2 .*http://127.0.0.1:4417/v1/metrics$' "$CALLS.curl")"
eq "as service runner-mode" '"runner-mode"' "$(tail -n 1 "$CALLS.posts" | jq -c '.resourceMetrics[0].resource.attributes[0].value.stringValue')"
eq "in use" '["in_use","0","6"]' "$(post '[.state,.steps,.offered]')"
echo 601 >"$W/idle"; tick; eq "idle" '"idle"' "$(post .state)"
echo a1 >"$W/containers"; tick; eq "serving while a step runs" '["serving","1"]' "$(post '[.state,.steps]')"
rm "$W/containers"; echo "11:22:33:44:55:66" >"$W/gateway"; NOW=$((NOW + 90)); tick
eq "away" '["away","away","0"]' "$(post '[.state,.reason,.offered]')"
rm_ off >/dev/null; tick; eq "off" '["off","mode-off"]' "$(post '[.state,.reason]')"
world; rm_ on >/dev/null
stub ioreg 'case "$*" in *AppleClamshellState*) echo "\"AppleClamshellState\" = No" ;; esac'
tick; eq "an unreadable idle time reads as in use" '"in_use"' "$(post .state)"
stub ioreg 'case "$*" in
  *AppleClamshellState*) echo "  |   \"AppleClamshellCausesSleep\" = $(cat "$W/lid-sleeps")"
    echo "  |   \"AppleClamshellState\" = $(cat "$W/lid")" ;;
  *DisplayAttributes*) cat "$W/displays" 2>/dev/null ;;
  *) echo "    | |     \"HIDIdleTime\" = $(( $(cat "$W/idle") * 1000000000 ))" ;;
esac'
world; rm_ on >/dev/null
RUNNER_MODE_MAX_TICKS=3 RUNNER_MODE_INTERVAL=0 rm_ watch >"$TMP/tick.log" 2>&1; settle
eq "one post in 30 s, however many ticks" 1 "$(wc -l <"$CALLS.posts" | tr -d ' ')"
world; touch "$W/collector-dead"; rm_ on >/dev/null; : >"$CALLS"; tick
eq "a dead collector: the tick goes on" 1 "$(calls '^colima start')"
# a collector that accepts and never answers, asked by the real curl
mv "$STUB/curl" "$TMP/curl.stub"
perl -MIO::Socket::INET -e '$| = 1; my $s = IO::Socket::INET->new(LocalAddr => "127.0.0.1", Listen => 5) or die; print $s->sockport, "\n"; my @c; while (my $c = $s->accept) { push @c, $c }' >"$TMP/port" &
hung=$!
for _ in $(seq 50); do [ -s "$TMP/port" ] && break; sleep 0.1; done
world; rm_ on >/dev/null
began=$(perl -MTime::HiRes=time -e 'printf "%d", time * 1000')
RUNNER_MODE_COLLECTOR="http://127.0.0.1:$(cat "$TMP/port")" RUNNER_MODE_MAX_TICKS=1 rm_ watch >"$TMP/tick.log" 2>&1
took=$(($(perl -MTime::HiRes=time -e 'printf "%d", time * 1000') - began))
kill "$hung"; wait "$hung" 2>/dev/null; settle
[ "$took" -ge 1500 ] && [ "$took" -lt 10000 ] && ok "a hung collector: the tick ends in under 10 s" || bad "a hung collector: the tick ends in under 10 s" "($took ms)"
eq "and the VM start happened" 10 "$(cat "$W/vm" 2>/dev/null)"
mv "$TMP/curl.stub" "$STUB/curl"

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
