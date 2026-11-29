#!/usr/bin/env bash
# factory-watchdog — the one auto-heal here (docs/ops-signals.md §The one auto-heal): a factory server that is alive but
# does not answer GET /health at all is SIGKILLed, and launchd starts it again. launchd acts only on an exit and a
# blocked event loop never fires the server's own watchdog, so the restart has to come from outside.
#
# Sourceable, no side effects on load, bash 3.2. Needs lib/launchd-restarts.sh sourced first and these globals:
#   STATE_DIR FACTORY_LABEL FACTORY_PROBE_FILE DATE_BIN LAUNCHCTL_BIN PGREP_BIN PS_BIN LSOF_BIN SYSCTL_BIN AWK_BIN
#
# A silent run counts only when nothing explains it: no deploy lock held, no fresh deliberate-restart mark, load at or
# under the deploy's gate (8 per core) and a checked server process. Two counted runs of the SAME pid restart it.
# Everything that cannot be read means no restart.
FACTORY_HOME_DIR="${DEVHOST_FACTORY_HOME:-$HOME/.software-factory}"
FACTORY_BIN="${DEVHOST_FACTORY_BIN:-$HOME/.local/bin/factory}"
FACTORY_LOAD_MAX="${DEVHOST_FACTORY_LOAD_MAX:-}"
# "In a row": the two runs are 300 s apart. The floor keeps a manual run beside a scheduled one from counting twice,
# the ceiling keeps a reading from before a sleep or a hung heartbeat from counting at all.
FACTORY_SILENT_MIN_SECS="${DEVHOST_FACTORY_SILENT_MIN_SECS:-240}"
FACTORY_SILENT_MAX_SECS=900
# After the n-th restart the next waits BASE * 2^(n-1), capped; this long answered resets n.
FACTORY_BACKOFF_BASE_SECS=900
FACTORY_BACKOFF_MAX_SECS=7200
FACTORY_BACKOFF_RESET_SECS=3600
FACTORY_SIGNAL_TITLE="The server did not answer and was restarted from outside"

# temp + mv, so a torn state file is never read.
_factory_put() { { printf '%s\n' "$2" > "$1.tmp"; } 2>/dev/null && /bin/mv -f "$1.tmp" "$1" 2>/dev/null; }

# The server pid, checked as software-factory's scripts/gameday/kill-server.sh does: the child of the LaunchAgent's
# job, by exact command and by a release directory as its cwd.
_factory_server_pid() {
  local job pid
  # shellcheck disable=SC2016  # awk fields
  job=$("$LAUNCHCTL_BIN" print "gui/$(/usr/bin/id -u)/$FACTORY_LABEL" 2>/dev/null \
    | "$AWK_BIN" '$1 == "pid" && $2 == "=" { print $3; exit }') || return 1
  [[ "$job" =~ ^[0-9]+$ ]] || return 1
  pid=$("$PGREP_BIN" -P "$job" -f '^bun apps/server/src/main.ts' 2>/dev/null | /usr/bin/head -1) || return 1
  [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  [[ "$("$PS_BIN" -o command= -p "$pid" 2>/dev/null)" == "bun apps/server/src/main.ts" ]] || return 1
  "$LSOF_BIN" -a -p "$pid" -d cwd -Fn 2>/dev/null | /usr/bin/grep -q "^n$FACTORY_HOME_DIR/releases/" || return 1
  echo "$pid"
}

# The factory's deploy lock is a symlink to the deploying pid. Prints why it blocks a restart and returns 0; returns 1
# when there is no lock or its holder is dead. Anything else (not a link, not a pid) blocks: it fails closed.
_factory_deploy_blocks() {
  local lock="$FACTORY_HOME_DIR/data/deploy.lock" holder
  [[ -e "$lock" || -L "$lock" ]] || return 1
  holder=$(/usr/bin/readlink "$lock" 2>/dev/null) || holder=""
  [[ "$holder" =~ ^[0-9]+$ ]] || { echo "unreadable deploy lock"; return 0; }
  kill -0 "$holder" 2>/dev/null || return 1
  echo "deploy running (pid $holder)"
}

# Prints why the load blocks a restart and returns 0; returns 1 at or under the gate.
_factory_load_blocks() {
  local load max="$FACTORY_LOAD_MAX" cores
  if [[ -z "$max" ]]; then
    cores=$("$SYSCTL_BIN" -n hw.ncpu 2>/dev/null) || cores=""
    [[ "$cores" =~ ^[0-9]+$ ]] || { echo "core count unreadable"; return 0; }
    max=$(( cores * 8 ))
  fi
  # shellcheck disable=SC2016  # awk field
  load=$("$SYSCTL_BIN" -n vm.loadavg 2>/dev/null | "$AWK_BIN" '$2 ~ /^[0-9]/ { printf "%d", $2 }') || load=""
  [[ "$load" =~ ^[0-9]+$ ]] || { echo "load unreadable"; return 0; }
  (( load > max )) || return 1
  echo "load $load over $max"
}

_factory_silent() { # $1 now
  local now="$1" why="" pid prev="" prevpid="" age last="" count="" wait_s mark_dir stamp
  local seen="$STATE_DIR/factory-silent" restarts="$STATE_DIR/factory-restarts"
  rm -f "$STATE_DIR/factory-answered-since"

  if (( $(_deliberate_marks "$FACTORY_LABEL" "$now") > 0 )); then why="deliberate-restart mark"
  elif why=$(_factory_deploy_blocks); then :
  elif why=$(_factory_load_blocks); then :
  elif ! pid=$(_factory_server_pid); then why="no checked server process"
  else why=""
  fi
  if [[ -n "$why" ]]; then
    rm -f "$seen"
    echo "silent, no restart: $why"
    return 0
  fi

  read -r prev prevpid < "$seen" 2>/dev/null || true
  age=-1
  [[ ! "$prev" =~ ^[0-9]+$ || "$prevpid" != "$pid" ]] || age=$(( now - prev ))
  if (( age >= 0 && age < FACTORY_SILENT_MIN_SECS )); then
    echo "silent, no restart: counted ${age}s ago"
    return 0
  fi
  _factory_put "$seen" "$now $pid" || { echo "silent, no restart: cannot write $seen"; return 0; }
  if (( age < 0 || age > FACTORY_SILENT_MAX_SECS )); then
    echo "silent, no restart yet: first silent run of pid $pid"
    return 0
  fi

  read -r last count < "$restarts" 2>/dev/null || true
  if [[ "$last" =~ ^[0-9]+$ && "$count" =~ ^[1-9][0-9]?$ ]]; then
    wait_s=$(( FACTORY_BACKOFF_BASE_SECS << (count < 5 ? count - 1 : 4) ))
    (( wait_s <= FACTORY_BACKOFF_MAX_SECS )) || wait_s=$FACTORY_BACKOFF_MAX_SECS
    if (( now - last < wait_s )); then
      echo "silent, no restart: backoff, next in $(( wait_s - (now - last) ))s at the earliest"
      return 0
    fi
    (( count >= 9 )) || count=$(( count + 1 ))
  else
    count=1
  fi

  [[ "$(_factory_server_pid)" == "$pid" ]] || { echo "silent, no restart: the server pid changed"; return 0; }
  # Both writes come before the kill and either failing stops it: without them there is no backoff, and the launchd
  # check would page this restart as a crash. "kill" lets the mark excuse the 137 exit (lib/launchd-restarts.sh).
  _factory_put "$restarts" "$now $count" || { echo "silent, no restart: cannot write $restarts"; return 0; }
  mark_dir="$DELIBERATE_RESTART_DIR"
  { /bin/mkdir -p "$mark_dir" && echo "$now kill" >> "$mark_dir/$FACTORY_LABEL"; } 2>/dev/null \
    || { echo "silent, no restart: cannot write the restart mark"; return 0; }
  kill -KILL "$pid" 2>/dev/null || { echo "silent, kill of pid $pid failed"; return 0; }
  rm -f "$seen"
  stamp=$("$DATE_BIN" -u +%Y-%m-%dT%H:%M:%SZ)
  echo "$stamp" >> "$STATE_DIR/factory-restart-unreported" 2>/dev/null || true
  echo "RESTARTED: SIGKILL pid $pid after two silent runs (restart $count)"
}

_factory_answered() { # $1 now
  local now="$1" since="" file="$STATE_DIR/factory-answered-since" pending="$STATE_DIR/factory-restart-unreported"
  rm -f "$STATE_DIR/factory-silent"
  if [[ -f "$STATE_DIR/factory-restarts" ]]; then
    read -r since < "$file" 2>/dev/null || true
    if [[ ! "$since" =~ ^[0-9]+$ ]]; then
      _factory_put "$file" "$now" || true
    elif (( now - since >= FACTORY_BACKOFF_RESET_SECS )); then
      rm -f "$STATE_DIR/factory-restarts" "$file"
    fi
  fi
  if [[ ! -s "$pending" ]]; then echo "answered, no restart"; return 0; fi
  # Filed only now, because the factory has to be up to take it; kept for the next run when it refuses.
  if "$FACTORY_BIN" signal file --from agent:dotfiles --repo software-factory --title "$FACTORY_SIGNAL_TITLE" \
    --text "The mini's heartbeat (dotfiles scripts/lib/factory-watchdog.sh) sent SIGKILL to the server: GET /health did not answer on two runs in a row while the process lived. Restarted at (UTC): $(/usr/bin/tr '\n' ' ' < "$pending")" >/dev/null; then
    rm -f "$pending"
    echo "answered, restart reported to software-factory"
  else
    echo "answered, filing the restart signal failed (retried next run)"
  fi
}

# Acts on this run's probe record ("answered", "silent", or nothing) and prints one line saying what it did.
factory_watchdog() {
  local now probe=""
  now=$("$DATE_BIN" +%s)
  read -r probe < "$FACTORY_PROBE_FILE" 2>/dev/null || true
  case "$probe" in
    answered) _factory_answered "$now" ;;
    silent) _factory_silent "$now" ;;
    *)
      rm -f "$STATE_DIR/factory-silent"
      echo "no probe result, no restart"
      ;;
  esac
}
