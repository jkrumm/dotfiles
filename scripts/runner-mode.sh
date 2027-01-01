#!/bin/bash
# runner-mode — the MacBook as a software-factory test runner: stays awake and offers step slots when switched on, or at
# home (auto: unless no input for 48 h, reason `absent`), or anywhere with the HDMI dummy plugged in (auto: then without
# the 48 h). On battery only down to a floor (auto: the `battery` setting; on: ${BATTERY_FLOOR_ON} %). No root: the MDM empties /etc/sudoers.d, so a lid closed without a dock puts it to sleep.
# MacBook only; installed by `make runner-mode-setup`, run as the KeepAlive agent
# com.jkrumm.runner-mode (`watch`, one tick every 10 s). The model and the status contract: docs/macbook.md §Runner mode.
#
#   runner-mode on|off|auto|off forever  store the mode (default auto; off ends at 06:00 unless forever)
#   runner-mode battery <percent>|off   auto's floor on battery (default 50; off = auto serves on mains power only)
#   runner-mode home set|clear          remember / forget the home network (the default gateway's MAC)
#   runner-mode status [--json] [--probe]
#   runner-mode watch                   the agent's loop
#
# `status --json` is a contract (schema 2) read by software-factory, tinycast-extensions and mac-guest: adding a key is
# compatible, renaming or removing one bumps the schema.
#
# The agent's tick posts its gauges to host-agent's loopback receiver every REPORT_EVERY s (service.name=runner-mode,
# read by Argo's Machines page): runner.steps.running, runner.slots.offered, runner.state{state,reason}.
#
# Runs under /bin/bash 3.2. Test seams (tests only): RUNNER_MODE_NOW (epoch), RUNNER_MODE_INTERVAL,
# RUNNER_MODE_MAX_TICKS, RUNNER_MODE_BOUND, RUNNER_MODE_COLLECTOR; every tool is found on PATH first.
set -u

export PATH="${PATH:+$PATH:}$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

CONFIG="$HOME/.config/runner-mode"
STATE="$HOME/.local/state/runner-mode"
STEPS_DIR="$HOME/.factory-steps"
PROFILE=steps
VM_CPUS=10             # of the Mac's 12; the factory caps each step's cores, so the owner's work keeps its share
# Two sizes: Virtualization.framework returns no guest memory while a VM runs (lima-vm/lima issue 4220; its balloon is
# pull request 4828, open), so the size changes only with a restart (`resize_wanted`). 10 GiB is for 6 steps, 18 for 8.
VM_MEMORY_SMALL=10      # while the Mac is in use
VM_MEMORY_LARGE=18      # after GROW_IDLE without input, and only where large_room finds the memory
MEMORY_FREE_GIB=8       # the Mac's memory a large VM leaves for macOS and the owner's apps, beside the other Colima VMs
# Left to work (HDMI dummy in, lid closed) nobody opens an app: a middle size where 18 finds no room, and no half hour's wait.
VM_MEMORY_LEFT=14
MEMORY_FREE_LEFT_GIB=6
VM_DISK_GIB=100
SOCKET="unix://$HOME/.colima/$PROFILE/docker.sock"

IDLE_SECONDS_FULL=600   # input idle this long = nobody is using it
GROW_IDLE=1800          # input idle this long = worth a restart into the large VM
RESIZE_EVERY=3600       # one resize at most this often; a shrink is always allowed
RESIZE_DRAIN=300        # a resize waits this long at most for the running steps
ABSENT_AFTER=172800     # auto: input idle this long (48 h) = the owner is away, so the Mac may sleep
SLOTS_IDLE=8    # a cap: the factory's own memory and core checks of the steps VM decide how many fit
SLOTS_IN_USE=6  # also the idle offer until the VM is large
BATTERY_FLOOR=50       # auto, on battery: the default of `runner-mode battery`
BATTERY_FLOOR_ON=20    # mode on, on battery
BATTERY_RESUME=10      # auto serves again only this many points above its floor, so it does not flap
HOME_GRACE=60           # an unreadable gateway keeps the last home answer this long
LID_PROOF=120           # awake this long with the lid closed = the lid does not put it to sleep
TICK_GAP=60             # two ticks further apart than this: the Mac slept in between
DRAIN_MAX=1800          # the VM stops this long after becoming ineligible, containers or not
DRAIN_AWAY=300          # away from home: the factory gave those steps up within a minute, so the VM only costs battery
STOP_GRACE=120          # auto: an empty VM is kept this long, so a short loss of power or Wi-Fi costs no VM start
POWER_SETTLE=60         # auto: mains power must have held this long after a stretch on battery
WEAK_WATTS=60           # auto: a charger below this drops out under a step's load (20 W did, 2026-12-22)
VM_RETRY=300            # pause after a failed VM start
DNS_EVERY=60            # how often the steps VM's resolver is looked at
CLOCK_EVERY=60          # how often the clock rule is put on each running VM of CLOCK_PROFILES
CLOCK_PROFILES="steps bigstep" # the VMs that run tests; never the owner's default VM, whose NTP does not answer
BLOCKED_NOTIFY_AFTER=120
NOTIFY_EVERY=86400
FACTORY_UNSEEN_AFTER=900
VM_BOUND="${RUNNER_MODE_BOUND:-15}" # one colima or docker question
REPORT_EVERY=30
COLLECTOR="${RUNNER_MODE_COLLECTOR:-http://127.0.0.1:4417}" # host-agent (docs/host-agent.md)

die() { echo "runner-mode: $*" >&2; exit 1; }
now() { echo "${RUNNER_MODE_NOW:-$(date +%s)}"; }
next_six() { # the next 06:00 local time: today's while it is still before 06:00, else tomorrow's
  local n today
  n=$(now)
  today=$(date -r "$n" -v6H -v0M -v0S +%s) || return 1
  if [ "$today" -gt "$n" ]; then echo "$today"; else date -r "$n" -v+1d -v6H -v0M -v0S +%s; fi
}
iso() { date -u +%Y-%m-%dT%H:%M:%SZ; }
log() { echo "$(iso) $*"; }
# bounded <seconds> <cmd...> — a hung VM or daemon must not stall the loop that releases caffeinate. The command's process group
# is SIGKILLed: colima and docker are Go binaries and ignore SIGALRM, so an alarm inherited across exec ends nothing.
bounded() {
  perl -e '
    my $s = shift; my $pid = fork; defined $pid or exit 125;
    if (!$pid) { setpgrp(0, 0); exec @ARGV; exit 127 }
    $SIG{ALRM} = sub { kill "KILL", -$pid; waitpid $pid, 0; exit 124 };
    alarm $s; waitpid $pid, 0; exit($? & 127 ? 128 + ($? & 127) : $? >> 8);
  ' "$@"
}
read_file() { [ -r "$1" ] && head -n 1 "$1" 2>/dev/null; }
write_file() { mkdir -p "$(dirname "$1")" && printf '%s\n' "$2" >"$1.tmp.$$" && mv "$1.tmp.$$" "$1"; }
age_of() { # <file holding an epoch> — seconds since, empty when there is none
  local t
  t=$(read_file "$1") || return 0
  [[ "$t" =~ ^[0-9]+$ ]] && echo $(($(now) - t))
}

# --- inputs ------------------------------------------------------------------

mode() {
  local m expiry
  m=$(read_file "$CONFIG/mode")
  case "$m" in
    on) echo on ;;
    off)
      expiry=$(read_file "$CONFIG/off-until")
      if [[ "$expiry" =~ ^[0-9]+$ ]] && [ "$(now)" -ge "$expiry" ]; then echo auto; else echo off; fi
      ;;
    *) echo auto ;;
  esac
}

power() {
  case "$(pmset -g ps 2>/dev/null | head -n 1)" in
    *"'AC Power'"*) echo ac ;;
    *) echo battery ;; # unreadable counts as battery: `auto` stays off
  esac
}

# The battery's charge in percent; empty when pmset names none, which counts as under the floor.
charge() {
  pmset -g ps 2>/dev/null | awk '/InternalBattery/ && match($0, /[0-9]+%/) { p = substr($0, RSTART, RLENGTH - 1) + 0; if (p <= 100) print p; exit }'
}

# Low Power Mode (`lowpowermode`, or `powermode 1` on a Mac that also has High Power). Unreadable settings count as on.
low_power() {
  local out
  out=$(pmset -g 2>/dev/null) && [ -n "$out" ] || return 0
  printf '%s\n' "$out" | grep -Eq '^ *(lowpowermode|powermode) +1( |$)'
}

# auto's floor: a percent, or `off`
battery_setting() {
  local f
  f=$(read_file "$CONFIG/battery") || f=""
  if [ "$f" = off ] || [[ "$f" =~ ^[0-9]+$ ]]; then echo "$f"; else echo "$BATTERY_FLOOR"; fi
}

# The floor of the mode in force; empty where none applies (mode off, or auto with the setting `off`).
mode_floor() {
  case "$MODE" in
    on) echo "$BATTERY_FLOOR_ON" ;;
    auto) [ "$FLOOR" = off ] || echo "$FLOOR" ;;
  esac
}

# Sets FLOOR, BATTERY_PCT and BATTERY_BLOCK: why the battery allows nothing (battery-low | low-power), else empty. A mode
# that went under its floor stays there (`$STATE/battery-low-<mode>`, the tick's): on until mains power is back, auto also
# once the charge is BATTERY_RESUME above the floor.
read_battery() {
  local floor
  FLOOR=$(battery_setting)
  BATTERY_PCT=$(charge)
  BATTERY_BLOCK=""
  [ "$POWER" = battery ] || return 0
  floor=$(mode_floor)
  [ -n "$floor" ] || return 0
  if [ -z "$BATTERY_PCT" ] || [ "$BATTERY_PCT" -lt "$floor" ] ||
    { [ -e "$STATE/battery-low-$MODE" ] && ! battery_recovered "$floor"; }; then
    BATTERY_BLOCK=battery-low
  elif [ "$MODE" = auto ] && low_power; then
    BATTERY_BLOCK=low-power
  fi
}

battery_recovered() { # <floor> — on battery: far enough above it to serve again
  local resume=$(($1 + BATTERY_RESUME))
  [ "$resume" -le 100 ] || resume=100
  [ "$MODE" = auto ] && [ -n "$BATTERY_PCT" ] && [ "$BATTERY_PCT" -ge "$resume" ]
}

# The charger's rated watts; empty when macOS names none.
charger_watts() { pmset -g ac 2>/dev/null | sed -n 's/^ *Wattage = \([0-9][0-9]*\)W.*/\1/p' | head -n 1; }

gateway_mac() {
  local gw mac
  gw=$(route -n get default 2>/dev/null | awk '$1 == "gateway:" { print $2; exit }')
  [ -n "$gw" ] || return 1
  mac=$(arp -n "$gw" 2>/dev/null | awk '{ for (i = 1; i < NF; i++) if ($i == "at") { print $(i + 1); exit } }')
  [[ "$mac" =~ ^[0-9a-fA-F]{1,2}(:[0-9a-fA-F]{1,2}){5}$ ]] || return 1
  echo "$mac" | tr 'A-F' 'a-f'
}

# true | false | null (no home network recorded)
at_home() {
  local want mac answer last age
  want=$(read_file "$CONFIG/home") || want=""
  [ -n "$want" ] || { echo null; return; }
  if mac=$(gateway_mac); then
    answer=false
    [ "$mac" = "$want" ] && answer=true
    write_file "$STATE/home-last" "$answer $(now)"
    echo "$answer"
    return
  fi
  read -r last age <<<"$(read_file "$STATE/home-last")"
  if [ "${last:-}" = true ] && [ $(($(now) - ${age:-0})) -le "$HOME_GRACE" ]; then echo true; else echo false; fi
}

# The owner plugs in his HDMI dummy (a UGREEN plug with no screen behind it) to say: left here to work. It is known by the
# maker and serial number in its EDID; an unreadable answer is no dummy.
dummy_plugged() {
  ioreg -r -k DisplayAttributes -d 1 -w0 2>/dev/null | grep '"ManufacturerID"="UGR"' | grep -q '"SerialNumber"=538968592[,}]'
}

# LID: the lid is closed. LID_SLEEPS: and that puts the Mac to sleep (no dock); an unreadable answer counts as sleeping.
# ioreg answers CausesSleep = Yes even while the owner works on an external display (2026-12-22), so a Mac that kept ticking
# with its lid closed (track_lid) is awake by proof: a sleeping one leaves a gap between two ticks.
read_lid() {
  local out
  out=$(ioreg -r -k AppleClamshellState -d 4 2>/dev/null)
  LID=false
  LID_SLEEPS=false
  case "$out" in *'"AppleClamshellState" = Yes'*) LID=true ;; *) return 0 ;; esac
  case "$out" in *'"AppleClamshellCausesSleep" = No'*) return 0 ;; esac
  local shut last
  shut=$(age_of "$STATE/lid-closed-since")
  last=$(age_of "$STATE/last-tick")
  [ "${shut:-0}" -ge "$LID_PROOF" ] && [ "${last:-999}" -le "$TICK_GAP" ] || LID_SLEEPS=true
}

# The agent's tick only: since when the lid is closed without a gap in the ticks.
track_lid() {
  local last
  last=$(age_of "$STATE/last-tick")
  write_file "$STATE/last-tick" "$(now)"
  case "$(ioreg -r -k AppleClamshellState -d 4 2>/dev/null)" in
    *'"AppleClamshellState" = Yes'*) ;;
    *) rm -f "$STATE/lid-closed-since"; return 0 ;;
  esac
  if [ ! -e "$STATE/lid-closed-since" ] || [ "${last:-999}" -gt "$TICK_GAP" ]; then
    write_file "$STATE/lid-closed-since" "$(now)"
  fi
}

idle_seconds() {
  local ns
  ns=$(ioreg -c IOHIDSystem -d 4 2>/dev/null | awk '/"HIDIdleTime"/ { print $NF; exit }')
  # unreadable counts as in use, and returns 1: no resize starts on a guess
  [[ "$ns" =~ ^[0-9]+$ ]] || { echo 0; return 1; }
  echo $((ns / 1000000000))
}

# --- the steps VM --------------------------------------------------------------

vm_read() {
  local line list status
  VM_RUNNING=false
  VM_CPUS_NOW=$VM_CPUS
  VM_MEMORY_NOW=$VM_MEMORY_SMALL
  VM_ARCH=$(uname -m)
  [ "$VM_ARCH" = arm64 ] && VM_ARCH=aarch64
  list=$(bounded "$VM_BOUND" colima list --json 2>/dev/null)
  VM_OTHER_GIB=""
  [ -n "$list" ] && VM_OTHER_GIB=$(printf '%s\n' "$list" | jq -rs --arg p "$PROFILE" \
    '[.[] | select(.name != $p and .status == "Running") | .memory] | add // 0 | . / 1073741824 | floor' 2>/dev/null)
  line=$(printf '%s\n' "$list" | jq -r --arg p "$PROFILE" \
    'select(.name == $p) | "\(.status) \(.cpus) \(.memory / 1073741824 | floor) \(.arch)"' 2>/dev/null | head -n 1)
  if [ -n "$line" ]; then
    read -r status VM_CPUS_NOW VM_MEMORY_NOW VM_ARCH <<<"$line"
    [ "$status" = Running ] && VM_RUNNING=true
  fi
  VM_CLOCK=""
  [ -n "$list" ] && VM_CLOCK=$(printf '%s\n' "$list" | jq -r --arg names "$CLOCK_PROFILES" \
    'select(.status == "Running" and (.name as $n | $names | split(" ") | index($n))) | .name' 2>/dev/null)
  large_room
  return 0
}

# Sets VM_MEMORY_LARGE and GROW_IDLE too. LARGE_OK: the large size fits beside the Mac's other running Colima VMs and still leaves MEMORY_FREE_GIB. ROOM_KNOWN says the
# figures were read: an unreadable total or profile list starts nothing large and drains nothing on a guess.
large_room() {
  local total
  LARGE_OK=false
  ROOM_KNOWN=false
  VM_MEMORY_LARGE=18
  GROW_IDLE=1800
  total=$(sysctl -n hw.memsize 2>/dev/null) || return 0
  [[ "$total" =~ ^[0-9]+$ ]] || return 0
  [[ "${VM_OTHER_GIB:-}" =~ ^[0-9]+$ ]] || return 0
  ROOM_KNOWN=true
  local room=$((total / 1073741824 - VM_OTHER_GIB))
  [ $((room - VM_MEMORY_LARGE)) -ge "$MEMORY_FREE_GIB" ] && LARGE_OK=true
  [ "$DUMMY" = true ] && [ "$LID" = true ] || return 0
  GROW_IDLE=$IDLE_SECONDS_FULL
  if [ "$LARGE_OK" != true ] && [ $((room - VM_MEMORY_LEFT)) -ge "$MEMORY_FREE_LEFT_GIB" ]; then
    VM_MEMORY_LARGE=$VM_MEMORY_LEFT
    LARGE_OK=true
  fi
  return 0
}

# A warm box that only waits for a run (software-factory, apps/server/src/adapters/remote/boxes.ts): nothing in it but its
# docker-init and the agent. <`docker top -eo pid,args` output>; one that lists no process is not known to be idle.
box_idle() {
  printf '%s\n' "$1" | awk 'NR == 1 { next }
    { n++; sub(/^ *[0-9]+ +/, ""); sub(/^\/sbin\/docker-init -- /, ""); if (index($0, "bun /factory/agent.js serve ") != 1) busy = 1 }
    END { exit !(n && !busy) }'
}

# The containers in the steps VM that do work: every running one but an idle warm box, which holds no resize, stop or
# caffeinate. Empty (and false) when docker does not answer for all of them.
vm_containers() {
  local out id name procs count=0
  out=$(bounded "$VM_BOUND" docker -H "$SOCKET" ps --format '{{.ID}} {{.Names}}' 2>/dev/null) || return 1
  while read -r id name; do
    [ -n "$id" ] || continue
    if [[ "$name" == factory-box-* ]]; then
      procs=$(bounded "$VM_BOUND" docker -H "$SOCKET" top "$id" -eo pid,args 2>/dev/null) || return 1
      box_idle "$procs" && continue
    fi
    count=$((count + 1))
  done <<<"$out"
  echo "$count"
}

# start | stop while a background colima call of ours is alive, else nothing
vm_job() {
  local kind pid
  read -r kind pid _ <<<"$(read_file "$STATE/vm-job")"
  [[ "${pid:-}" =~ ^[0-9]+$ ]] || return 0
  case "$(ps -o command= -p "$pid" 2>/dev/null)" in
    *colima*"--profile $PROFILE"*) echo "$kind" ;; # never the owner's own colima, even on a reused pid
  esac
}

vm_run() { # <start|stop> <colima args...> — in the background: a start takes minutes and a tick must not wait
  local kind="$1" out="$HOME/Library/Logs/runner-mode-colima.log"
  shift
  mkdir -p "$HOME/Library/Logs" "$STATE"
  colima "$@" >"$out" 2>&1 </dev/null &
  write_file "$STATE/vm-job" "$kind $! $(now)"
  log "vm $kind (colima log: $out)"
}

# The size a start gets: large only on mains power, after a long idle and where large_room finds the memory, and small after a failed start,
# so a large one that does not fit leaves a VM all the same.
start_memory() {
  if [ "$POWER" = ac ] && [ "$IDLE" -ge "$GROW_IDLE" ] && [ "$LARGE_OK" = true ] && [ ! -e "$STATE/vm-start-failed" ]; then
    echo "$VM_MEMORY_LARGE"
  else
    echo "$VM_MEMORY_SMALL"
  fi
}

# A step that installs or pulls needs a name to resolve in the VM. The resolver colima wrote there goes stale when Lima gives the
# VMs other addresses, as a second profile's start does (2026-12-23: for an evening every install failed and came back to the
# mini), so it is derived again, and while no name resolves nothing is offered (`vm-no-dns`). The agent's tick only.
check_dns() {
  local age here out
  if [ "$VM_RUNNING" != true ] || [ -n "$JOB" ]; then
    rm -f "$STATE/dns-at" "$STATE/vm-no-dns"
    return 0
  fi
  age=$(age_of "$STATE/dns-at")
  [ -n "$age" ] && [ "$age" -lt "$DNS_EVERY" ] && return 0
  write_file "$STATE/dns-at" "$(now)"
  here=$(perl -MCwd=realpath -MFile::Basename -e 'print dirname(realpath(shift))' "$0")/../colima
  # DOCKER_BIN: vm-dns.sh would name the containers of the owner's own docker context
  out=$(COLIMA_BIN=colima COLIMA_PROFILE="$PROFILE" DOCKER_BIN=true bounded "$VM_BOUND" "$here/vm-dns.sh" apply 2>/dev/null)
  [ "$out" = changed ] && log "vm resolver was stale: derived again"
  if COLIMA_BIN=colima COLIMA_PROFILE="$PROFILE" bounded "$VM_BOUND" "$here/vm-dns.sh" check >/dev/null 2>&1; then
    rm -f "$STATE/vm-no-dns"
  else
    write_file "$STATE/vm-no-dns" "$(now)"
  fi
}

# Lima's guest agent steps a VM's clock backwards under load (lima-vm/lima issue 5543), which fails any test that compares
# timestamps: colima/vm-clock-guest.sh leaves the clock to the guest's NTP client, and sets it forward after a host sleep.
# Every running VM of CLOCK_PROFILES, so a recreated one gets the rule too. A changed outcome is logged once. The tick only.
check_clock() {
  local age here out p
  age=$(age_of "$STATE/clock-at")
  [ -n "$age" ] && [ "$age" -lt "$CLOCK_EVERY" ] && return 0
  write_file "$STATE/clock-at" "$(now)"
  here=$(perl -MCwd=realpath -MFile::Basename -e 'print dirname(realpath(shift))' "$0")/../colima
  for p in $VM_CLOCK; do
    [ "$p" = "$PROFILE" ] && [ -n "$JOB" ] && continue
    out=$(bounded "$VM_BOUND" colima ssh -p "$p" -- sudo bash -s -- "$(date +%s)" <"$here/vm-clock-guest.sh" 2>&1) \
      || out="failed: $(printf '%s' "$out" | tail -n 1)"
    [ "$out" = unchanged ] && continue
    [ "$out" = "$(read_file "$STATE/clock-$p")" ] || log "vm clock $p: $out"
    write_file "$STATE/clock-$p" "$out"
  done
}

vm_start() {
  mkdir -p "$STEPS_DIR"
  # --activate=false and --ssh-config=false: the owner's docker context and ~/.ssh/config stay as they are.
  vm_run start start --profile "$PROFILE" --vm-type vz --vz-rosetta --cpus "$VM_CPUS" --memory "$(start_memory)" \
    --disk "$VM_DISK_GIB" --mount "$STEPS_DIR:w" --activate=false --ssh-config=false
}

# Sets RESIZE: grow | shrink | empty. `$STATE/resizing` ("<kind> <since>", written by the tick) holds a resize from the
# drain to the VM's return at the new size; a grow that input overtakes before the VM stopped is dropped.
resize_wanted() {
  local kind last
  RESIZE=""
  [ "$ELIGIBLE" = true ] || return 0
  read -r kind _ <<<"$(read_file "$STATE/resizing")"
  case "${kind:-}" in
    shrink)
      if [ "$VM_RUNNING" = true ] && [ "$LARGE_OK" = true ] && [ "$VM_MEMORY_NOW" -eq "$VM_MEMORY_LARGE" ] && [ "$IDLE" -ge "$GROW_IDLE" ]; then
        : # came back at a size that fits now
      elif [ "$VM_RUNNING" != true ] || [ "$VM_MEMORY_NOW" -gt "$VM_MEMORY_SMALL" ]; then
        RESIZE=shrink
        return 0
      fi
      ;;
    grow)
      if [ "$VM_RUNNING" = true ] && [ "$VM_MEMORY_NOW" -ge "$VM_MEMORY_LARGE" ]; then
        : # done; input that returned meanwhile is judged below
      elif [ "$POWER" = ac ] && [ "$LARGE_OK" = true ] && { [ "$VM_RUNNING" != true ] || [ -n "$JOB" ] || [ "$IDLE" -ge "$GROW_IDLE" ]; }; then
        RESIZE=grow
        return 0
      fi
      ;;
  esac
  [ "$VM_RUNNING" = true ] && [ -z "$JOB" ] || return 0
  # another profile took the room beside a large VM: it drains and restarts small, whatever the input
  if [ "$VM_MEMORY_NOW" -gt "$VM_MEMORY_SMALL" ] && [ "$ROOM_KNOWN" = true ] &&
    { [ "$LARGE_OK" != true ] || [ "$VM_MEMORY_NOW" -gt "$VM_MEMORY_LARGE" ]; }; then
    RESIZE=shrink
    return 0
  fi
  [ "$IDLE_KNOWN" = true ] || return 0
  if [ "$IDLE" -lt "$IDLE_SECONDS_FULL" ]; then
    [ "$VM_MEMORY_NOW" -le "$VM_MEMORY_SMALL" ] || RESIZE=shrink
  elif [ "$POWER" = ac ] && [ "$IDLE" -ge "$GROW_IDLE" ] && [ "$VM_MEMORY_NOW" -lt "$VM_MEMORY_LARGE" ] && [ "$LARGE_OK" = true ]; then
    last=$(age_of "$STATE/resized-at")
    [ -n "$last" ] && [ "$last" -lt "$RESIZE_EVERY" ] || RESIZE=grow
  fi
}

# --- evaluation ------------------------------------------------------------------

# Sets MODE POWER HOME_STATE DUMMY BATTERY_* FLOOR ELIGIBLE VM_* JOB RESIZE STATE_NOW REASONS SLOTS SLOTS_WHY LID LID_SLEEPS IDLE POWER_BLOCK
evaluate() {
  MODE=$(mode)
  POWER=$(power)
  HOME_STATE=$(at_home)
  DUMMY=false
  dummy_plugged && DUMMY=true
  IDLE_KNOWN=true
  IDLE=$(idle_seconds) || IDLE_KNOWN=false
  read_battery
  ELIGIBLE=false
  case "$MODE" in
    on) [ -n "$BATTERY_BLOCK" ] || ELIGIBLE=true ;;
    auto)
      if [ -n "$BATTERY_BLOCK" ] || { [ "$POWER" = battery ] && [ "$FLOOR" = off ]; }; then
        :
      elif [ "$DUMMY" = true ]; then
        ELIGIBLE=true
      elif [ "$HOME_STATE" = true ] && [ "$IDLE" -lt "$ABSENT_AFTER" ]; then
        ELIGIBLE=true
      fi
      ;;
  esac
}

# POWER_BLOCK: why `auto` offers nothing although it is on mains power. `on` is the owner's word and asks for neither.
read_power_block() {
  local watts since
  POWER_BLOCK=""
  [ "$MODE" = auto ] && [ "$POWER" = ac ] || return 0
  watts=$(charger_watts)
  since=$(read_file "$STATE/mains-since") || since=""
  if [ -n "$watts" ] && [ "$watts" -lt "$WEAK_WATTS" ]; then
    POWER_BLOCK=weak-charger
  elif [ "$since" = battery ] || { [ -n "$since" ] && [ $(($(now) - since)) -lt "$POWER_SETTLE" ]; }; then
    POWER_BLOCK=power-settling
  fi
}

observe() { # what status and the blocked check read, after evaluate
  read_lid
  read_power_block
  vm_read
  JOB=$(vm_job)
  [ "$ELIGIBLE" = true ] && [ "$JOB" = stop ] && VM_RUNNING=false # going down: nothing to offer until it is back
  resize_wanted

  local reasons=() seen no_dns=false
  case "$MODE" in
    off) reasons+=(mode-off) ;;
    auto)
      if [ "$DUMMY" != true ]; then
        [ "$HOME_STATE" = null ] && reasons+=(home-unset)
        [ "$HOME_STATE" = false ] && reasons+=(away)
        [ "$HOME_STATE" = true ] && { [ "$POWER" = ac ] || [ "$FLOOR" != off ]; } && [ "$IDLE" -ge "$ABSENT_AFTER" ] && reasons+=(absent)
      fi
      ;;
  esac
  [ "$MODE" != off ] && [ "$POWER" = battery ] && reasons+=(battery)
  [ -n "$BATTERY_BLOCK" ] && reasons+=("$BATTERY_BLOCK")
  if [ "$ELIGIBLE" = true ]; then
    [ "$LID_SLEEPS" = true ] && reasons+=(lid-closed)
    [ -n "$POWER_BLOCK" ] && reasons+=("$POWER_BLOCK")
    if [ -n "$RESIZE" ]; then
      reasons+=(vm-resizing)
    elif [ "$VM_RUNNING" != true ]; then
      if [ -n "$JOB" ]; then reasons+=(vm-starting); else reasons+=(vm-down); fi
    elif [ -e "$STATE/vm-no-dns" ]; then
      reasons+=(vm-no-dns)
      no_dns=true
    fi
    # small only because other Colima VMs take the room, after a long idle
    [ "$IDLE" -ge "$GROW_IDLE" ] && [ "$ROOM_KNOWN" = true ] && [ "$LARGE_OK" != true ] && [ "$VM_MEMORY_NOW" -lt "$VM_MEMORY_LARGE" ] && reasons+=(memory-shared)
    seen=$(age_of "$STATE/factory-seen-epoch")
    if [ -z "$seen" ] || [ "$seen" -gt "$FACTORY_UNSEEN_AFTER" ]; then reasons+=(factory-unseen); fi
  fi
  REASONS="${reasons[*]-}"

  if [ "$ELIGIBLE" != true ]; then
    STATE_NOW=off
  elif [ "$VM_RUNNING" = true ] && [ "$LID_SLEEPS" = false ] && [ "$no_dns" = false ] && [ -z "$POWER_BLOCK$RESIZE" ]; then
    STATE_NOW=serving
  else
    STATE_NOW=blocked
  fi

  SLOTS=0
  SLOTS_WHY=off
  if [ "$STATE_NOW" = serving ]; then
    # Input decides, not the lid: docked with the lid shut the owner is still typing.
    if [ "$IDLE" -ge "$IDLE_SECONDS_FULL" ]; then
      SLOTS=$SLOTS_IN_USE
      [ "$VM_MEMORY_NOW" -le "$VM_MEMORY_SMALL" ] || SLOTS=$SLOTS_IDLE
      SLOTS_WHY=idle
    else
      SLOTS=$SLOTS_IN_USE
      SLOTS_WHY=in-use
    fi
  elif [ "$ELIGIBLE" != true ] && [ "$VM_RUNNING" = true ]; then
    SLOTS_WHY=draining
  fi
}

# --- verbs -------------------------------------------------------------------

status() {
  local json=false probe=false arg in_use=0 seen
  for arg in "$@"; do
    case "$arg" in
      --json) json=true ;;
      --probe) probe=true ;;
      *) die "usage: runner-mode status [--json] [--probe]" ;;
    esac
  done
  if [ "$probe" = true ]; then
    write_file "$STATE/factory-seen-epoch" "$(now)"
    write_file "$STATE/factory-seen" "$(iso)"
  fi
  evaluate
  observe
  [ "$VM_RUNNING" = true ] && { in_use=$(vm_containers) || in_use=null; }
  seen=$(read_file "$STATE/factory-seen") || seen=""

  if [ "$json" = false ]; then
    echo "mode $MODE · state $STATE_NOW · slots $SLOTS ($SLOTS_WHY, ${in_use/null/?} in use)"
    echo "home $HOME_STATE · dummy $DUMMY · power $POWER · battery ${BATTERY_PCT:-?} % (floor $FLOOR) · vm $([ "$VM_RUNNING" = true ] && echo running || echo stopped)"
    [ -z "$REASONS" ] || echo "reasons: $REASONS"
    return 0
  fi
  jq -cn --arg at "$(iso)" --arg mode "$MODE" --arg state "$STATE_NOW" --argjson eligible "$ELIGIBLE" \
    --arg reasons "$REASONS" --argjson home "$HOME_STATE" --argjson dummy "$DUMMY" --arg power "$POWER" --argjson lid "$LID" \
    --argjson idle "$IDLE" --argjson battery "${BATTERY_PCT:-null}" \
    --arg profile "$PROFILE" --argjson running "$VM_RUNNING" --argjson cpus "$VM_CPUS_NOW" \
    --argjson memory "$VM_MEMORY_NOW" --arg docker "$SOCKET" --arg arch "$VM_ARCH" \
    --argjson offered "$SLOTS" --argjson inUse "$in_use" --arg why "$SLOTS_WHY" --arg seen "$seen" '{
      schema: 2, at: $at, mode: $mode, state: $state, eligible: $eligible,
      reasons: ($reasons | split(" ") | map(select(. != ""))), home: $home, dummy: $dummy, power: $power,
      batteryPct: $battery, lidClosed: $lid, idleSeconds: $idle,
      vm: {profile: $profile, running: $running, cpus: $cpus, memoryGiB: $memory, docker: $docker, arch: $arch},
      slots: {offered: $offered, inUse: $inUse, why: $why},
      factoryLastSeen: (if $seen == "" then null else $seen end)}'
}

notify() { # <title> <message>
  bounded 15 ntfy-mac notify --title "$1" --message "$2" --priority 4 >/dev/null 2>&1 \
    || osascript -e "display notification \"$2\" with title \"$1\"" >/dev/null 2>&1 || true
}

notify_once() { # <cause> <message> — at most once per 24 h per cause
  local age
  age=$(age_of "$STATE/notified-$1")
  [ -n "$age" ] && [ "$age" -lt "$NOTIFY_EVERY" ] && return 0
  write_file "$STATE/notified-$1" "$(now)"
  log "notify $1"
  notify "Runner mode blocked" "$2"
}

# --- the loop ------------------------------------------------------------------

CAFF_PID=""
LAST_SUMMARY=""

caffeinate_on() {
  [ -n "$CAFF_PID" ] && kill -0 "$CAFF_PID" 2>/dev/null && return 0
  caffeinate -ims -w $$ >/dev/null 2>&1 </dev/null &
  CAFF_PID=$!
}

caffeinate_off() {
  [ -n "$CAFF_PID" ] || return 0
  kill "$CAFF_PID" 2>/dev/null
  wait "$CAFF_PID" 2>/dev/null
  CAFF_PID=""
}

# A Mac that stays where it is, at home on mains power (`off`, absent), is kept awake while the steps drain: the VM runs with
# containers left (or unknown), DRAIN_MAX at most. Battery or away means he is taking it: released at once.
# <containers> <ineligible-since>
hold_for_drain() {
  [ "$POWER" = ac ] && [ "$HOME_STATE" != false ] || return 1
  [ "$VM_RUNNING" = true ] && [ "$1" != 0 ] && [ $(($(now) - $2)) -lt "$DRAIN_MAX" ]
}

# How long an ineligible VM is kept: <containers> decides between the empty VM's grace and the drain.
stop_after() {
  case "$1 $MODE $REASONS" in
    "0 auto "*absent*) echo 0 ;;
    "0 auto "*) echo "$STOP_GRACE" ;;
    "0 "*) echo 0 ;;
    *" auto "*away*) echo "$DRAIN_AWAY" ;;
    *) echo "$DRAIN_MAX" ;;
  esac
}

# The agent's tick only. What the Mac is used for now: serving (steps run), off (mode off, or nothing offered), away
# (`auto`, not at home), in_use (no steps, owner at the keyboard), idle. A dead or hung collector costs 2 s at most.
report() {
  local age steps="" state now_s
  now_s=$(now)
  age=$((now_s - ${REPORTED_AT:-0}))
  [ "$age" -ge "$REPORT_EVERY" ] || return 0
  REPORTED_AT=$now_s
  if [ "$VM_RUNNING" = true ]; then steps=$(vm_containers) || steps=""; else steps=0; fi
  if [ "${steps:-0}" -gt 0 ]; then
    state=serving
  elif [ "$MODE" = auto ] && [ "$HOME_STATE" = false ] && [ "$DUMMY" != true ]; then
    state=away
  elif [ "$ELIGIBLE" != true ]; then
    state=off
  elif [ "$IDLE_KNOWN" != true ] || [ "$IDLE" -lt "$IDLE_SECONDS_FULL" ]; then
    state=in_use
  else
    state=idle
  fi
  jq -cn --arg t "${now_s}000000000" --arg state "$state" --arg reason "${REASONS// /,}" \
    --arg steps "$steps" --arg offered "$SLOTS" '
    def attr(k; v): {key: k, value: {stringValue: v}};
    def gauge(n; v; a): {name: n, gauge: {dataPoints: [{timeUnixNano: $t, asInt: v, attributes: a}]}};
    {resourceMetrics: [{resource: {attributes: [attr("service.name"; "runner-mode")]},
      scopeMetrics: [{scope: {name: "runner-mode"}, metrics: (
        [gauge("runner.state"; "1"; [attr("state"; $state), attr("reason"; $reason)]),
         gauge("runner.slots.offered"; $offered; [])]
        + (if $steps == "" then [] else [gauge("runner.steps.running"; $steps; [])] end))}]}]}' |
    curl -s -m 2 -o /dev/null -X POST -H 'Content-Type: application/json' --data-binary @- "$COLLECTOR/v1/metrics" \
      >/dev/null 2>&1 || true
}

# The agent's tick only, on a running VM: offer nothing until no container works (RESIZE_DRAIN at most), then stop it; the
# next tick starts it at the new size. A step cut off goes back to the factory's line by itself.
resize_tick() {
  local since count kind at
  [ -z "$JOB" ] || return 0
  read -r kind since <<<"$(read_file "$STATE/resizing")"
  if [ "${kind:-}" != "$RESIZE" ]; then
    since=$(now)
    write_file "$STATE/resizing" "$RESIZE $since"
    log "vm $RESIZE: waiting for the running steps"
  fi
  read -r kind _ at <<<"$(read_file "$STATE/vm-job")"
  [ "${kind:-}" = stop ] && [ $(($(now) - ${at:-0})) -lt "$VM_RETRY" ] && return 0
  count=$(vm_containers) || count=unknown
  [ "$count" = 0 ] || [ $(($(now) - since)) -ge "$RESIZE_DRAIN" ] || return 0
  write_file "$STATE/resized-at" "$(now)"
  vm_run stop stop --profile "$PROFILE"
}

# The agent's tick only: "battery", then the time mains power came back. Counted from the return, not from the last tick on
# battery: a Mac that slept on battery and is plugged in hours later settles too.
track_power() {
  if [ "$POWER" = battery ]; then
    write_file "$STATE/mains-since" battery
  elif [ "$(read_file "$STATE/mains-since")" = battery ]; then
    write_file "$STATE/mains-since" "$(now)"
  fi
}

# The agent's tick only: which mode went under its floor, for read_battery.
track_battery() {
  local floor
  if [ "$POWER" = ac ]; then
    rm -f "$STATE/battery-low-auto" "$STATE/battery-low-on"
    return 0
  fi
  floor=$(mode_floor)
  [ -n "$floor" ] && [ -n "$BATTERY_PCT" ] || return 0
  if [ "$BATTERY_PCT" -lt "$floor" ]; then
    write_file "$STATE/battery-low-$MODE" "$(now)"
  elif battery_recovered "$floor"; then
    rm -f "$STATE/battery-low-$MODE"
  fi
}

tick() {
  local count since age kind pid at
  track_lid
  evaluate
  track_power
  track_battery
  observe
  check_dns
  check_clock
  # Idle sleep only: no root, so nothing here holds a closed, undocked lid.
  if [ "$ELIGIBLE" = true ]; then
    caffeinate_on
    rm -f "$STATE/ineligible-since"
    [ -n "$RESIZE" ] || rm -f "$STATE/resizing"
    if [ "$VM_RUNNING" = true ]; then
      rm -f "$STATE/vm-start-failed"
      # A finished start is forgotten; a stop that failed is kept, so it is not repeated every tick.
      case "$JOB $(read_file "$STATE/vm-job")" in " start "*) rm -f "$STATE/vm-job" ;; esac
      [ -z "$RESIZE" ] || resize_tick
    elif [ -z "$JOB" ]; then
      # A start we launched is gone and the VM is not running: it failed. Wait before the next one.
      case "$(read_file "$STATE/vm-job")" in
        start\ *)
          write_file "$STATE/vm-start-failed" "$(now)"
          rm -f "$STATE/vm-job" "$STATE/resizing"
          log "vm start failed (see runner-mode-colima.log)"
          ;;
      esac
      age=$(age_of "$STATE/vm-start-failed")
      if [ -z "$age" ] || [ "$age" -ge "$VM_RETRY" ]; then
        vm_start
        JOB=start
      fi
    fi
  else
    rm -f "$STATE/vm-start-failed" "$STATE/resizing"
    since=$(read_file "$STATE/ineligible-since") || since=""
    [ -n "$since" ] || { since=$(now); write_file "$STATE/ineligible-since" "$since"; }
    count=0
    [ "$VM_RUNNING" = true ] && { count=$(vm_containers) || count=unknown; }
    if [ "$VM_RUNNING" = true ] && [ -z "$JOB" ]; then
      read -r kind pid at <<<"$(read_file "$STATE/vm-job")"
      # A stop that just failed is not repeated every tick.
      if [ "${kind:-}" = stop ] && [ $(($(now) - ${at:-0})) -lt "$VM_RETRY" ]; then
        :
      elif [ $(($(now) - since)) -ge "$(stop_after "$count")" ]; then
        vm_run stop stop --profile "$PROFILE"
      fi
    fi
    if hold_for_drain "$count" "$since"; then caffeinate_on; else caffeinate_off; fi
  fi

  if [ "$STATE_NOW" = blocked ]; then
    since=$(read_file "$STATE/blocked-since") || since=""
    [ -n "$since" ] || { since=$(now); write_file "$STATE/blocked-since" "$since"; }
    if [ $(($(now) - since)) -ge "$BLOCKED_NOTIFY_AFTER" ]; then
      case " $REASONS " in
        *" vm-down "*)
          notify_once vm-down "The steps VM does not start. See ~/Library/Logs/runner-mode-colima.log"
          ;;
        *" weak-charger "*)
          notify_once weak-charger "This charger gives $(charger_watts) W; steps need $WEAK_WATTS W or more"
          ;;
      esac
    fi
  else
    rm -f "$STATE/blocked-since"
  fi

  local summary="mode=$MODE state=$STATE_NOW slots=$SLOTS reasons=${REASONS// /,}"
  summary="${summary/factory-unseen/}"
  [ "$summary" = "$LAST_SUMMARY" ] || log "$summary"
  LAST_SUMMARY=$summary
  report
}

# Stopped (agent unload or reload): nothing holds the Mac awake afterwards. The VM is left alone.
release() {
  trap - TERM INT HUP
  [ -n "${SLEEPER:-}" ] && kill "$SLEEPER" 2>/dev/null
  caffeinate_off
  log "stopped"
  exit 0
}

watch() {
  local ticks=0 interval="${RUNNER_MODE_INTERVAL:-10}" max="${RUNNER_MODE_MAX_TICKS:-0}"
  mkdir -p "$STATE"
  trap release TERM INT HUP
  while :; do
    tick
    ticks=$((ticks + 1))
    [ "$max" -gt 0 ] && [ "$ticks" -ge "$max" ] && break
    sleep "$interval" &
    SLEEPER=$!
    wait "$SLEEPER"
  done
  # No kill here: caffeinate -w $$ ends with this process, and a kill raced a caffeinate still starting (the test seam).
}

case "${1:-}" in
  on | auto)
    [ $# -eq 1 ] || die "usage: runner-mode $1"
    rm -f "$CONFIG/off-until"
    write_file "$CONFIG/mode" "$1"
    echo "runner-mode: $1"
    ;;
  off)
    if [ $# -eq 1 ]; then
      expiry=$(next_six) || die "cannot compute the 06:00 expiry"
      write_file "$CONFIG/off-until" "$expiry"
      write_file "$CONFIG/mode" off
      echo "runner-mode: off until $(date -r "$expiry" '+%Y-%m-%d %H:%M')"
    elif [ $# -eq 2 ] && [ "$2" = forever ]; then
      rm -f "$CONFIG/off-until"
      write_file "$CONFIG/mode" off
      echo "runner-mode: off (forever)"
    else
      die "usage: runner-mode on|off|auto|off forever"
    fi
    ;;
  battery)
    [ $# -eq 2 ] && { [ "$2" = off ] || { [[ "$2" =~ ^[1-9][0-9]?$|^100$ ]]; }; } || die "usage: runner-mode battery <percent 1-100>|off"
    write_file "$CONFIG/battery" "$2"
    rm -f "$STATE/battery-low-auto"
    if [ "$2" = off ]; then echo "runner-mode: auto serves on mains power only"; else echo "runner-mode: auto serves on battery down to $2 %"; fi
    ;;
  home)
    case "${2:-}" in
      set)
        mac=$(gateway_mac) || die "cannot read the default gateway's MAC address (no network?)"
        write_file "$CONFIG/home" "$mac"
        echo "runner-mode: this network is home"
        ;;
      clear)
        rm -f "$CONFIG/home" "$STATE/home-last"
        echo "runner-mode: no home network"
        ;;
      *) die "usage: runner-mode home set|clear" ;;
    esac
    ;;
  status) shift; status "$@" ;;
  watch) watch ;;
  *) die "usage: runner-mode on|off|auto|off forever | battery <percent>|off | home set|clear | status [--json] [--probe] | watch" ;;
esac
