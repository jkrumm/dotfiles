#!/bin/bash
# runner-mode — the MacBook as a software-factory test runner: stays awake and offers step slots when switched on, or at
# home on mains power. MacBook only; installed by `make runner-mode-setup`, run as the KeepAlive agent
# com.jkrumm.runner-mode (`watch`, one tick every 10 s). The model and the status contract: docs/macbook.md §Runner mode.
#
#   runner-mode on|off|auto             store the mode (default auto)
#   runner-mode home set|clear          remember / forget the home network (the default gateway's MAC)
#   runner-mode status [--json] [--probe]
#   runner-mode watch                   the agent's loop
#
# `status --json` is a contract (schema 1) read by software-factory and tinycast-extensions: adding a key is
# compatible, renaming or removing one bumps the schema.
#
# Runs under /bin/bash 3.2. Test seams (tests only): RUNNER_MODE_NOW (epoch), RUNNER_MODE_INTERVAL,
# RUNNER_MODE_MAX_TICKS, RUNNER_MODE_BOUND, SUDO_BIN; every tool is found on PATH first.
set -u

export PATH="${PATH:+$PATH:}$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

SELF="${BASH_SOURCE[0]}"
while [ -L "$SELF" ]; do SELF="$(readlink "$SELF")"; done
HERE="$(cd "$(dirname "$SELF")" && pwd)"
SUDO_BIN="${SUDO_BIN:-$(command -v sudo)}"
# shellcheck source=lib/sudo-listed.sh
. "$HERE/lib/sudo-listed.sh"

CONFIG="$HOME/.config/runner-mode"
STATE="$HOME/.local/state/runner-mode"
STEPS_DIR="$HOME/.factory-steps"
PROFILE=steps
VM_CPUS=8
VM_MEMORY_GIB=16
VM_DISK_GIB=100
SOCKET="unix://$HOME/.colima/$PROFILE/docker.sock"
PMSET=/usr/bin/pmset

IDLE_SECONDS_FULL=600   # input idle this long = nobody is using it
SLOTS_IDLE=4
SLOTS_IN_USE=2
HOME_GRACE=60           # an unreadable gateway keeps the last home answer this long
DRAIN_MAX=1800          # the VM stops this long after becoming ineligible, containers or not
VM_RETRY=300            # pause after a failed VM start
BLOCKED_NOTIFY_AFTER=120
NOTIFY_EVERY=86400
FACTORY_UNSEEN_AFTER=900
SUDO_RECHECK=60
VM_BOUND="${RUNNER_MODE_BOUND:-15}" # one colima or docker question

die() { echo "runner-mode: $*" >&2; exit 1; }
now() { echo "${RUNNER_MODE_NOW:-$(date +%s)}"; }
iso() { date -u +%Y-%m-%dT%H:%M:%SZ; }
log() { echo "$(iso) $*"; }
# bounded <seconds> <cmd...> — a hung VM or daemon must not stall the loop that releases sleep. The command's process group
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
  local m
  m=$(read_file "$CONFIG/mode")
  case "$m" in on | off) echo "$m" ;; *) echo auto ;; esac
}

power() {
  case "$(pmset -g ps 2>/dev/null | head -n 1)" in
    *"'AC Power'"*) echo ac ;;
    *) echo battery ;; # unreadable counts as battery: sleep stays allowed
  esac
}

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

lid_closed() { ioreg -r -k AppleClamshellState -d 4 2>/dev/null | grep -q '"AppleClamshellState" = Yes' && echo true || echo false; }

idle_seconds() {
  local ns
  ns=$(ioreg -c IOHIDSystem -d 4 2>/dev/null | awk '/"HIDIdleTime"/ { print $NF; exit }')
  [[ "$ns" =~ ^[0-9]+$ ]] || ns=0 # unreadable counts as in use
  echo $((ns / 1000000000))
}

sleep_disabled() { [ "$(pmset -g 2>/dev/null | awk '$1 == "SleepDisabled" { print $2; exit }')" = 1 ] && echo true || echo false; }

sudo_rule() { sudo_listed "$PMSET" -a disablesleep 1 && echo true || echo false; }

# --- the steps VM --------------------------------------------------------------

vm_read() {
  local line
  VM_RUNNING=false
  VM_CPUS_NOW=$VM_CPUS
  VM_MEMORY_NOW=$VM_MEMORY_GIB
  VM_ARCH=$(uname -m)
  [ "$VM_ARCH" = arm64 ] && VM_ARCH=aarch64
  line=$(bounded "$VM_BOUND" colima list --json 2>/dev/null | jq -r --arg p "$PROFILE" \
    'select(.name == $p) | "\(.status) \(.cpus) \(.memory / 1073741824 | floor) \(.arch)"' 2>/dev/null | head -n 1)
  [ -n "$line" ] || return 0
  local status
  read -r status VM_CPUS_NOW VM_MEMORY_NOW VM_ARCH <<<"$line"
  [ "$status" = Running ] && VM_RUNNING=true
  return 0
}

# Running containers in the steps VM; empty (and false) when docker does not answer.
vm_containers() {
  local out
  out=$(bounded "$VM_BOUND" docker -H "$SOCKET" ps -q 2>/dev/null) || return 1
  if [ -z "$out" ]; then echo 0; else printf '%s\n' "$out" | wc -l | tr -d ' '; fi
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

vm_start() {
  mkdir -p "$STEPS_DIR"
  # --activate=false and --ssh-config=false: the owner's docker context and ~/.ssh/config stay as they are.
  vm_run start start --profile "$PROFILE" --vm-type vz --vz-rosetta --cpus "$VM_CPUS" --memory "$VM_MEMORY_GIB" \
    --disk "$VM_DISK_GIB" --mount "$STEPS_DIR:w" --activate=false --ssh-config=false
}

# --- evaluation ------------------------------------------------------------------

# Sets MODE POWER HOME_STATE ELIGIBLE SUDO_RULE VM_* JOB STATE_NOW REASONS SLOTS SLOTS_WHY LID IDLE
evaluate() {
  MODE=$(mode)
  POWER=$(power)
  HOME_STATE=$(at_home)
  ELIGIBLE=false
  case "$MODE" in
    on) ELIGIBLE=true ;;
    auto) [ "$HOME_STATE" = true ] && [ "$POWER" = ac ] && ELIGIBLE=true ;;
  esac
}

observe() { # what status and the blocked check read, after evaluate
  LID=$(lid_closed)
  IDLE=$(idle_seconds)
  vm_read
  JOB=$(vm_job)
  [ "$ELIGIBLE" = true ] && [ "$JOB" = stop ] && VM_RUNNING=false # going down: nothing to offer until it is back

  local reasons=() needs_rule=false seen
  case "$MODE" in
    off) reasons+=(mode-off) ;;
    auto)
      [ "$HOME_STATE" = null ] && reasons+=(home-unset)
      [ "$HOME_STATE" = false ] && reasons+=(away)
      ;;
  esac
  [ "$MODE" != off ] && [ "$POWER" = battery ] && reasons+=(battery)
  if [ "$ELIGIBLE" = true ]; then
    [ "$POWER" = ac ] && [ "$SUDO_RULE" != true ] && { needs_rule=true; reasons+=(sudo-rule-missing); }
    if [ "$VM_RUNNING" != true ]; then
      if [ -n "$JOB" ]; then reasons+=(vm-starting); else reasons+=(vm-down); fi
    fi
    seen=$(age_of "$STATE/factory-seen-epoch")
    if [ -z "$seen" ] || [ "$seen" -gt "$FACTORY_UNSEEN_AFTER" ]; then reasons+=(factory-unseen); fi
  fi
  REASONS="${reasons[*]-}"

  if [ "$ELIGIBLE" != true ]; then
    STATE_NOW=off
  elif [ "$VM_RUNNING" = true ] && [ "$needs_rule" = false ]; then
    STATE_NOW=serving
  else
    STATE_NOW=blocked
  fi

  SLOTS=0
  SLOTS_WHY=off
  if [ "$STATE_NOW" = serving ]; then
    # Input decides, not the lid: docked with the lid shut the owner is still typing.
    if [ "$IDLE" -ge "$IDLE_SECONDS_FULL" ]; then
      SLOTS=$SLOTS_IDLE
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
  SUDO_RULE=$(sudo_rule)
  observe
  [ "$VM_RUNNING" = true ] && { in_use=$(vm_containers) || in_use=0; }
  seen=$(read_file "$STATE/factory-seen") || seen=""

  if [ "$json" = false ]; then
    echo "mode $MODE · state $STATE_NOW · slots $SLOTS ($SLOTS_WHY, $in_use in use)"
    echo "home $HOME_STATE · power $POWER · vm $([ "$VM_RUNNING" = true ] && echo running || echo stopped) · sudo rule $SUDO_RULE"
    [ -z "$REASONS" ] || echo "reasons: $REASONS"
    return 0
  fi
  jq -cn --arg at "$(iso)" --arg mode "$MODE" --arg state "$STATE_NOW" --argjson eligible "$ELIGIBLE" \
    --arg reasons "$REASONS" --argjson home "$HOME_STATE" --arg power "$POWER" --argjson lid "$LID" \
    --argjson idle "$IDLE" --argjson sleepDisabled "$(sleep_disabled)" --argjson sudoRule "$SUDO_RULE" \
    --arg profile "$PROFILE" --argjson running "$VM_RUNNING" --argjson cpus "$VM_CPUS_NOW" \
    --argjson memory "$VM_MEMORY_NOW" --arg docker "$SOCKET" --arg arch "$VM_ARCH" \
    --argjson offered "$SLOTS" --argjson inUse "$in_use" --arg why "$SLOTS_WHY" --arg seen "$seen" '{
      schema: 1, at: $at, mode: $mode, state: $state, eligible: $eligible,
      reasons: ($reasons | split(" ") | map(select(. != ""))), home: $home, power: $power,
      lidClosed: $lid, idleSeconds: $idle, sleepDisabled: $sleepDisabled, sudoRule: $sudoRule,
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
SUDO_CACHE=""
SUDO_CACHE_AT=0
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

# Cached for a minute: every sudo call on the managed MacBook is logged.
cached_sudo_rule() {
  if [ -z "$SUDO_CACHE" ] || [ $(($(now) - SUDO_CACHE_AT)) -ge "$SUDO_RECHECK" ]; then
    SUDO_CACHE=$(sudo_rule)
    SUDO_CACHE_AT=$(now)
  fi
  SUDO_RULE=$SUDO_CACHE
}

set_sleep() { # <0|1> — only when the value differs; true when it was changed
  local current=0
  [ "$(sleep_disabled)" = true ] && current=1
  [ "$current" != "$1" ] || return 1
  [ "$SUDO_RULE" = true ] || return 1
  "$SUDO_BIN" -n "$PMSET" -a disablesleep "$1" >/dev/null 2>&1 || return 1
  log "disablesleep $1"
}

tick() {
  local want=0 count since age kind pid at
  evaluate
  # Asked only where the answer is used: an idle, sleeping-allowed Mac logs no sudo call.
  if [ "$ELIGIBLE" = true ] || [ "$(sleep_disabled)" = true ]; then cached_sudo_rule; else SUDO_RULE=false; fi

  # Power first: on battery sleep is allowed again within this tick, whatever the VM does.
  [ "$ELIGIBLE" = true ] && [ "$POWER" = ac ] && want=1
  if set_sleep "$want"; then
    # Released on battery with the lid already shut (unplugged into a bag): sleep now, the close event is past.
    if [ "$want" = 0 ] && [ "$POWER" = battery ] && [ "$(lid_closed)" = true ]; then
      log "lid closed on battery: sleeping"
      pmset sleepnow >/dev/null 2>&1
    fi
  elif [ "$want" = 0 ] && [ "$(sleep_disabled)" = true ]; then
    notify_once sleep-stuck "This Mac cannot sleep: the sudo rule is gone. Get admin in Self Service, then run: sudo pmset -a disablesleep 0"
  fi
  if [ "$ELIGIBLE" = true ]; then caffeinate_on; else caffeinate_off; fi

  observe
  if [ "$ELIGIBLE" = true ]; then
    rm -f "$STATE/ineligible-since"
    if [ "$VM_RUNNING" = true ]; then
      rm -f "$STATE/vm-start-failed"
      [ -n "$JOB" ] || rm -f "$STATE/vm-job"
    elif [ -z "$JOB" ]; then
      # A start we launched is gone and the VM is not running: it failed. Wait before the next one.
      case "$(read_file "$STATE/vm-job")" in
        start\ *)
          write_file "$STATE/vm-start-failed" "$(now)"
          rm -f "$STATE/vm-job"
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
    rm -f "$STATE/vm-start-failed"
    since=$(read_file "$STATE/ineligible-since") || since=""
    [ -n "$since" ] || { since=$(now); write_file "$STATE/ineligible-since" "$since"; }
    if [ "$VM_RUNNING" = true ] && [ -z "$JOB" ]; then
      read -r kind pid at <<<"$(read_file "$STATE/vm-job")"
      count=$(vm_containers) || count=unknown
      # A stop that just failed is not repeated every tick.
      if [ "${kind:-}" = stop ] && [ $(($(now) - ${at:-0})) -lt "$VM_RETRY" ]; then
        :
      elif [ "$count" = 0 ] || [ $(($(now) - since)) -ge "$DRAIN_MAX" ]; then
        vm_run stop stop --profile "$PROFILE"
      fi
    fi
  fi

  if [ "$STATE_NOW" = blocked ]; then
    since=$(read_file "$STATE/blocked-since") || since=""
    [ -n "$since" ] || { since=$(now); write_file "$STATE/blocked-since" "$since"; }
    if [ $(($(now) - since)) -ge "$BLOCKED_NOTIFY_AFTER" ]; then
      case " $REASONS " in
        *" sudo-rule-missing "*)
          notify_once sudo-rule-missing "The sudo rule is missing. Open Self Service, get admin, then run: make -C ~/SourceRoot/dotfiles runner-sudoers-install"
          ;;
      esac
      case " $REASONS " in
        *" vm-down "*)
          notify_once vm-down "The steps VM does not start. See ~/Library/Logs/runner-mode-colima.log"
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
}

# Stopped (agent unload or reload): nothing holds the Mac awake afterwards. The VM is left alone.
release() {
  trap - TERM INT HUP
  [ -n "${SLEEPER:-}" ] && kill "$SLEEPER" 2>/dev/null
  caffeinate_off
  SUDO_CACHE=""
  cached_sudo_rule
  set_sleep 0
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
  caffeinate_off
}

case "${1:-}" in
  on | off | auto)
    [ $# -eq 1 ] || die "usage: runner-mode on|off|auto"
    write_file "$CONFIG/mode" "$1"
    echo "runner-mode: $1"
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
  *) die "usage: runner-mode on|off|auto | home set|clear | status [--json] [--probe] | watch" ;;
esac
