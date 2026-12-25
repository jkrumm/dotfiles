#!/usr/bin/env bash
# claude-pretrust.sh <path>... — accept Claude Code's "do you trust this folder?" dialog for each path in
# every registered account's .claude.json (config/claude-accounts.json): .projects[<path>]
# .hasTrustDialogAccepted = true, written by atomic replace (a running session rewrites the same file).
#
# Why: a fresh config dir shows the dialog on first start in a path, and it blocks
# the start of `claude` in it. `make claude-accounts-setup` runs this for $HOME so a bare
# `claude` in a fresh hc terminal starts; `rd work` runs it for each new terminal's path.
# An account whose .claude.json does not exist yet (never logged in) is skipped — re-run after /login.
# Idempotent; exits 1 if any account file could not be updated.
#
# Progress: a caller may SIGKILL this script at a timeout (no trap runs) and throws its stdout away, so
# each run appends its steps (elapsed ms, step, temporary copy) to ~/.local/state/claude-pretrust/run.<pid>.
# A run that ends in under 2 s with exit 0 deletes that file; any other run appends it to claude-pretrust.log
# there. Each run first folds the file of a dead pid into that log and removes the temporary copy it names.
set -u
(( $# )) || { echo "usage: claude-pretrust.sh <path>..." >&2; exit 2; }

state="$HOME/.local/state/claude-pretrust"
log="$state/claude-pretrust.log"
run="$state/run.$$"
now_ms() { perl -MTime::HiRes=time -e 'printf "%d\n", time * 1000' 2>/dev/null || echo 0; }
t0=$(now_ms)
note() { # <step> [<temporary copy>|-]: one line per step, so a killed run still names where it stopped
  2>/dev/null printf '%s\t%s\t%s\n' "$(( $(now_ms) - t0 ))" "$1" "${2:--}" >>"$run"
}

alive() { # this script still runs under that pid (a reused pid runs something else)
  kill -0 "$1" 2>/dev/null && ps -o command= -p "$1" 2>/dev/null | grep -q claude-pretrust
}

fold_dead_runs() { # files of dead pids: appended to the log, their temporary copies removed
  local f pid tmp
  for f in "$state"/run.*; do
    [[ -f $f ]] || continue
    pid=${f##*/run.}
    [[ $pid =~ ^[0-9]+$ ]] || continue
    # our own file is stale when it exists before our first note: a reused pid
    if [[ $pid != "$$" ]] && alive "$pid"; then continue; fi
    { printf '== run %s died unfinished (folded %s)\n' "$pid" "$(date '+%Y-%m-%d %H:%M:%S')"; cat "$f"; } 2>/dev/null >>"$log"
    while IFS=$'\t' read -r _ _ tmp; do
      case ${tmp##*/} in .claude.json.??????) rm -f "$tmp" ;; esac
    done <"$f"
    rm -f "$f"
  done
}

finish() { # <exit code>: a failed or slow run keeps its steps in the log
  local rc=$1 ms
  ms=$(( $(now_ms) - t0 ))
  if (( rc != 0 || ms >= 2000 )); then
    { printf '== run %s ended rc=%s after %s ms\n' "$$" "$rc" "$ms"; cat "$run"; } 2>/dev/null >>"$log"
  fi
  rm -f "$run"
  exit "$rc"
}

mkdir -p "$state" 2>/dev/null
fold_dead_runs
note start

registry="$(dirname "${BASH_SOURCE[0]}")/../config/claude-accounts.json"
note "registry $registry" -
jq -e '.accounts' "$registry" >/dev/null 2>&1 || { echo "claude-pretrust: registry unreadable: $registry" >&2; finish 1; }

# Claude Code keys .projects by the physical path.
paths=()
rc=0
for path in "$@"; do
  real=$(cd "$path" 2>/dev/null && pwd -P) || { echo "claude-pretrust: not a directory: $path" >&2; rc=1; continue; }
  paths+=("$real")
done
(( ${#paths[@]} )) || finish "$rc"

while IFS= read -r dir; do
  dir=${dir/#\~/$HOME}
  cfg="$dir/.claude.json"
  [[ $dir == "$HOME" ]] && cfg="$HOME/.claude.json"
  [[ -f $cfg ]] || continue
  for path in "${paths[@]}"; do
    note "check $cfg" -
    [[ "$(jq -r --arg p "$path" '.projects[$p].hasTrustDialogAccepted // false' "$cfg" 2>/dev/null)" == true ]] && continue
    note "mktemp $dir" -
    tmp=$(mktemp "$(dirname "$cfg")/.claude.json.XXXXXX") || { rc=1; continue; }
    note "write $cfg $path" "$tmp"
    if jq --arg p "$path" '.projects[$p].hasTrustDialogAccepted = true' "$cfg" > "$tmp" \
      && chmod "$(stat -f %Lp "$cfg" 2>/dev/null || stat -c %a "$cfg")" "$tmp" && mv "$tmp" "$cfg"; then
      echo "    ✓ trusted $path in $cfg"
    else
      rm -f "$tmp"; echo "    ✗ could not trust $path in $cfg" >&2; rc=1
    fi
  done
done < <(jq -r '.accounts[] | (.dir // "~")' "$registry")
finish "$rc"
