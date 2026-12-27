#!/usr/bin/env bash
# Rotate the LaunchAgent logs this repo owns. Every 15 min, via
# com.jkrumm.log-rotate (see scripts/com.jkrumm.log-rotate.plist.template).
#
# WHY THIS EXISTS. /tmp/walkingpad.err reached 35 MB growing ~1 line/sec with
# nothing rotating it, and the only thing that ever truncated any of these logs
# was macOS's periodic /tmp cleanup — which does not truncate, it DELETES,
# leaving every KeepAlive agent writing into an unlinked inode (WP9). Moving the
# logs to ~/Library/Logs fixes the unlinked-inode half and removes the accidental
# size cap in the same stroke, so an explicit rotation has to replace it.
#
# WHY COPYTRUNCATE, NOT RENAME. launchd opens StandardOutPath/StandardErrorPath
# ONCE at spawn and there is no way to tell it to reopen — no SIGHUP contract,
# nothing. Renaming the file therefore does exactly what the /tmp sweep did: the
# fd follows the inode and every later line lands in the rotated file forever,
# while the "live" log stays empty. Truncating in place keeps the inode, and
# launchd's fds are O_APPEND (probed directly on this machine with a throwaway
# agent 2026-07-31: after `: > log` the next write landed at offset 0, apparent
# size 211 bytes, 8 blocks — not a 4 MB sparse hole), so writes resume at the
# start of the file. The cp-then-truncate window can lose the lines written
# between the two calls; that is the accepted cost of the only technique that
# works against a process you cannot signal.
#
# WHY newsyslog IS NOT USED. /etc/newsyslog.d needs root, and this machine's root
# password is deliberately MacBook-only (see dotfiles docs/global-reference.md §Sudo on a server). A
# rotation that cannot be installed headlessly is not a rotation.
#
# The file list is DERIVED, never hand-kept and never globbed. ~/Library/Logs also holds
# Apple and vendor logs (PhotosSearch.aapbz, Homebrew/, DiagnosticReports/) and truncating
# someone else's log because it matched *.log is a bug waiting for a bad week. So the
# list is exactly the StandardOutPath/StandardErrorPath of the plists WE install —
# labels com.jkrumm.* and com.iu.* — and nothing else. A new agent's logs are rotated
# the moment its plist lands; a retired agent's stop being rotated the moment its plist goes.
# EXTRA below is the only hand list: audit logs our scripts append to that no plist names.
#
# ALSO SWEPT, once per run: stale Chrome code-sign clones. Every headless Chrome launch leaves a
# code_sign_clone.<random> directory under $(dirname DARWIN_USER_TEMP_DIR)/X/com.google.Chrome.code_sign_clone
# and nothing removes them (2026-10-17 on the mini: 62 dirs, du 128 GB; deleting the 61 older than 24 h
# freed 24 GB real, APFS shares blocks). sweep_chrome_clones removes those directories older than 2 h,
# skipping any that lsof reports open. Only that one root is touched — net.imput.helium.code_sign_clone
# and every other sibling are out of scope. CHROME_CLONE_ROOT overrides the root (the test suite uses it).
# BOUNDED: 2026-11-11 the mini held 14k clones (agents' ad-hoc Playwright scripts launch ~300 Chrome/h) and
# a serial `lsof +D` + `rm -rf` per 2 GB bundle ran 19+ min at load 80-165 (disk page, issue 829). So the
# open set is ONE lsof for the whole root, rm runs at background IO/CPU priority (taskpolicy -b), and a run
# stops after CHROME_CLONE_MAX removals (default 1500) or CHROME_CLONE_BUDGET_S seconds (default 300, since issue 870); the
# backlog drains over successive runs instead of in one burst.
# RATE (issue 839, "disk filling fast"): the sweep first ran hourly, 400 removals,
# age gate 24 h, while ~300-600 clones/h were created (basalt-ui layout tests launch Chrome per test) —
# the stock only grew, 14k clones (1264 removed in one run freed only ~0.7 GB: mostly shared blocks). The gate is now CHROME_CLONE_MIN_AGE_MIN
# (default 120; lsof still guards any clone a running Chrome holds), removals run 4 wide, and the plist
# runs every 15 min, so the stock stays near two hours of creation instead of a day's.
# On a machine without the root (Linux, other Macs) it logs one line and does nothing.
#
# rc=124 UNDER LOAD (issue 870): 2026-11-12 the job was killed by jobrun's 660 s deadline in 7 of its last ~40 runs, each
# time at load 100+. The budget above (600 s) was measured from the START OF THE LOOP, after a system-wide lsof that
# alone ran minutes, and a batch of 16 bundles (4 wide, ~2 GB each) could outlast the rest. Now the whole script is one
# clock: the process runs at background priority (taskpolicy -b, so it yields to what is thrashing instead of adding
# to it), the lsof is bounded (LSOF_BUDGET_S, default 90: past it the sweep is skipped, failing closed), the removal
# budget (default 300 s) counts from script start, batches are 8, and the plist timeout (840 s, under the 900 s
# interval) is the hard stop for a single batch that outlives the budget. A run that stops at its budget exits 0 and
# the backlog drains over the next runs.

set -euo pipefail

# Whole script at background priority; the guard keeps the re-exec to one level.
if [ -z "${LOG_ROTATE_LOWPRIO:-}" ] && [ -x /usr/sbin/taskpolicy ]; then
  export LOG_ROTATE_LOWPRIO=1
  exec /usr/sbin/taskpolicy -b "$0" "$@"
fi

LOG_DIR="${LOG_ROTATE_DIR:-$HOME/Library/Logs}"

# Rotate at 16 MB, keep one previous generation → ~32 MB ceiling per stream.
# Sized against the worst observed producer (walkingpad.err, ~6 MB/day): a
# 16 MB cap at an hourly cadence means a rotation every ~3 days, and even a
# crash-looping agent writing continuously cannot exceed the cap by more than
# one hour's output.
MAX_BYTES="${LOG_ROTATE_MAX_BYTES:-16777216}"

PLIST_DIR="${LOG_ROTATE_PLIST_DIR:-$HOME/Library/LaunchAgents}"

# Not LaunchAgent logs, so no plist names them, and not ours to derive:
# - the Hermes gateway's own launchd streams (`hermes gateway install` writes that plist
#   upstream, pointing at ~/.hermes/logs). Hermes rotates agent.log itself but NOT these
#   two; one was found at 115 MB on 2026-08-25 (a reconnect task retrying every 10 s for
#   48 hours), so they stay capped.
# - hermes-gc.log, hermes-gc.err: the daily hermes-gc LaunchAgent's streams (hermes-agent added it; no plist in this tree names them).
# - hermes-ops.log: one audit line per invocation of the bounded dispatcher,
#   the only record of what Hermes did unattended. Rotated, not deleted.
# - claude-relogin.log: the windowless MacBook relogin worker's output (redacted, owner-only), written by
#   scripts/claude-relogin.sh, no plist names it.
# - Homebrew service logs under /opt/homebrew/var/log (launchd-written, user-owned, O_APPEND like any plist
#   stream): only the ones that grow without bound. Measured 2026-11-06 on the mini: tailscaled.log 121 MB,
#   postgresql@18.log 60 MB; colima/herdr/caddy are under 250 KB, and the caddy logs are root-owned and
#   rotated by caddy itself.
# - devhost-snapshots.jsonl: the heartbeat's rolling pre-hang record (one JSON line per 5 min run, ~720 KB a day), appended
#   by scripts/lib/devhost-forensics.sh; no plist names it. At the 16 MB cap that is ~3 weeks per generation.
EXTRA=(
  /opt/homebrew/var/log/tailscaled.log
  /opt/homebrew/var/log/postgresql@18.log
  "$HOME/.hermes/logs/gateway.error.log"
  "$HOME/.hermes/logs/gateway.log"
  hermes-ops.log
  hermes-gc.log
  hermes-gc.err
  claude-relogin.log
  devhost-snapshots.jsonl
)

# Logs of services that no longer exist (no plist names them, nothing writes them). Rotation only ever caps a log, so a retired
# service's file stays at whatever size it died at: 2026-11-15 the mini held 105 MB (agent-gateway.jsonl, last written Oct 29),
# 67 MB (sideclaw.jsonl, Oct 11) and 51 MB (research-gateway-lightpanda.err.1, Oct 26). Every run deletes these (and their `.1`)
# unless a plist currently names the path, which is the proof the service is back. A service that is retired adds its log names
# here in the commit that removes it; basenames only, never a glob, for the reason the file list is derived.
RETIRED=(
  agent-gateway.jsonl agent-gateway.log agent-gateway.err agent-gateway-opencode.log agent-gateway-opencode.err
  audio-gateway.log audio-gateway.err
  research-gateway.log research-gateway.err research-gateway-deploy.log research-gateway-lightpanda.log research-gateway-lightpanda.err
  sideclaw.jsonl sideclaw-ab.log sideclaw-probe.log
)

# Log paths of every com.jkrumm.* / com.iu.* plist, one per line. log-rotate's own log stays
# out (see its plist: truncating the file it is writing to), and anything outside $HOME
# (/dev/null, /var/log) is not ours to truncate.
# One process reads every plist. Comments are dropped on a second try: several of ours say `--flag` in one, which
# CoreFoundation accepts and a strict XML parser does not.
read_plists() {
  /usr/bin/python3 -I -c '
import plistlib, re, sys
for name in sys.argv[1:]:
    try:
        with open(name, "rb") as handle:
            raw = handle.read()
        try:
            plist = plistlib.loads(raw)
        except Exception:
            plist = plistlib.loads(re.sub(rb"<!--.*?-->", b"", raw, flags=re.S))
        paths = [plist.get(key) for key in ("StandardOutPath", "StandardErrorPath")]
    except Exception as error:
        print(f"warn: {name} is unreadable, its logs are not rotated: {error}", file=sys.stderr)
        continue
    label = name.rsplit("/", 1)[-1][: -len(".plist")]
    for path in paths:
        if isinstance(path, str):
            print(f"{label}\t{path}")
' "$@"
}

derive_files() {
  local plist label path listed
  local -a plists=()
  for plist in "$PLIST_DIR"/com.jkrumm.*.plist "$PLIST_DIR"/com.iu.*.plist; do
    [ -f "$plist" ] || continue
    [ "${plist##*/}" = "com.jkrumm.log-rotate.plist" ] && continue
    plists+=("$plist")
  done
  [ "${#plists[@]}" -gt 0 ] || return 0
  listed=$(read_plists "${plists[@]}") || return 1
  while IFS=$'\t' read -r label path; do
    # A symlink under $HOME could point at a non-log file; cp and `: >` would follow it.
    [ -L "$path" ] && { echo "warn: $path ($label) is a symlink — not rotated" >&2; continue; }
    case "$path" in "$HOME"/*) printf '%s\n' "$path" ;; esac
  done <<<"$listed"
}

# A reader that failed as a whole fails the run: an empty list would let the retired-log prune delete a live log.
derived=$(derive_files)
FILES=()
while IFS= read -r line; do [ -n "$line" ] && FILES+=("$line"); done < <(printf '%s\n' "$derived" "${EXTRA[@]}" | awk '!seen[$0]++')

rotated=0
checked=0
pruned=0

# A retired service's logs go; one a plist names again (or an EXTRA entry) stays.
for name in "${RETIRED[@]}"; do
  for f in "$LOG_DIR/$name" "$LOG_DIR/$name.1"; do
    [ -f "$f" ] || continue
    grep -qxF -e "$LOG_DIR/$name" -e "$name" < <(printf '%s\n' "${FILES[@]}") && continue
    if rm -f -- "$f"; then pruned=$((pruned + 1)); echo "pruned retired log $f"; fi
  done
done

for entry in "${FILES[@]}"; do
  case "$entry" in
    /*) f="$entry" ;;
    *)  f="$LOG_DIR/$entry" ;;
  esac

  [ -f "$f" ] || continue
  checked=$((checked + 1))

  size=$(stat -f '%z' "$f" 2>/dev/null || echo 0)
  [ "$size" -gt "$MAX_BYTES" ] || continue

  # copytruncate. `cp` (not mv) so the inode the agent holds open survives;
  # the truncate is a separate step so a failed cp leaves the live log intact
  # rather than silently discarding it.
  if cp "$f" "$f.1" 2>/dev/null; then
    : > "$f"
    rotated=$((rotated + 1))
    echo "rotated $f (${size} bytes → $f.1)"
  else
    echo "warn: could not copy $f — left untouched" >&2
  fi
done

sweep_chrome_clones() {
  local root=${CHROME_CLONE_ROOT:-} tmp before after removed=0 d
  if [ -z "$root" ]; then
    tmp=$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || true)
    tmp=${tmp%/}
    [ -n "$tmp" ] && root="$(dirname "$tmp")/X/com.google.Chrome.code_sign_clone"
  fi
  if [ -z "$root" ] || [ ! -d "$root" ]; then
    echo "chrome-clone: no root${root:+ at $root} — nothing to sweep"
    return 0
  fi
  local lsof_bin=${LSOF_BIN:-/usr/sbin/lsof} # overridable so the test suite does not walk every open file on a loaded host 17 times
  if [ ! -x "$lsof_bin" ]; then
    echo "chrome-clone: $lsof_bin missing — cannot check open clones, sweep skipped"
    return 0
  fi
  local max=${CHROME_CLONE_MAX:-1500} budget=${CHROME_CLONE_BUDGET_S:-300} capped="" open proot all
  local -a lowprio=()
  [ -x /usr/sbin/taskpolicy ] && lowprio=(/usr/sbin/taskpolicy -b)
  # One lsof for the whole system, reduced to the clone directory names something holds open.
  proot=$(cd "$root" && pwd -P) # lsof prints resolved paths (/private/var/...)
  # lsof exits non-zero when it cannot stat some file; that is not a failure. No output at all is
  # (it would read as "nothing open"), so the sweep fails closed. Bounded: under thrash this one call ran
  # minutes, so it runs in the background and is killed by pid at LSOF_BUDGET_S (the sweep is skipped, not guessed).
  local lsof_out lsof_pid lsof_start lsof_budget=${LSOF_BUDGET_S:-90}
  lsof_out=$(mktemp "${TMPDIR:-/tmp}/log-rotate-lsof.XXXXXX")
  lsof_start=$SECONDS
  "$lsof_bin" -w -n -F n >"$lsof_out" 2>/dev/null &
  lsof_pid=$!
  while kill -0 "$lsof_pid" 2>/dev/null; do
    # wall time ($SECONDS), not loop iterations: under thrash one 0.2 s sleep can take seconds
    if [ $((SECONDS - lsof_start)) -ge "$lsof_budget" ]; then
      kill -KILL "$lsof_pid" 2>/dev/null || true
      wait "$lsof_pid" 2>/dev/null || true
      rm -f "$lsof_out"
      echo "chrome-clone: lsof did not finish in ${lsof_budget}s (host under load) — sweep skipped this run"
      return 0
    fi
    sleep 0.2
  done
  wait "$lsof_pid" 2>/dev/null || true
  all=$(cat "$lsof_out")
  rm -f "$lsof_out"
  if [ -z "$all" ]; then
    echo "chrome-clone: lsof returned nothing — cannot tell which clones are open, sweep skipped"
    return 0
  fi
  open=$(printf '%s\n' "$all" | awk -v r="$proot/" 'index($0, "n" r) == 1 {
    p = substr($0, length(r) + 2); sub("/.*", "", p); print p }' | sort -u)
  before=$(df -k "$root" | awk 'NR==2 {print $4}')
  # SECONDS is NOT reset: the budget is wall time since the script started, the lsof above included.
  # Removals run in batches of 8 across 4 workers (one serial rm of a 2 GB bundle is ~1.3 s, so
  # a serial sweep clears ~2.7k/h at best), and the cap and budget are checked between batches.
  local -a batch=()
  flush_batch() {
    [ "${#batch[@]}" -gt 0 ] || return 0
    printf '%s\0' "${batch[@]}" | ${lowprio[@]+"${lowprio[@]}"} xargs -0 -n 1 -P 4 rm -rf -- || true
    removed=$((removed + ${#batch[@]}))
    batch=()
  }
  while IFS= read -r -d '' d; do
    if [ $((removed + ${#batch[@]})) -ge "$max" ] || [ "$SECONDS" -ge "$budget" ]; then
      capped=" (cap reached, rest next run)"
      break
    fi
    if grep -qxF -- "${d##*/}" < <(printf '%s\n' "$open"); then
      echo "chrome-clone: $d is open — kept"
      continue
    fi
    batch+=("$d")
    [ "${#batch[@]}" -ge 8 ] && flush_batch
  done < <(find "$root" -mindepth 1 -maxdepth 1 -type d -name 'code_sign_clone.*' -mmin "+${CHROME_CLONE_MIN_AGE_MIN:-120}" -print0)
  flush_batch
  after=$(df -k "$root" | awk 'NR==2 {print $4}')
  echo "chrome-clone: $removed removed from $root${capped}, free space +$(( (after - before) / 1024 )) MB"
}

sweep_chrome_clones

echo "$(date '+%Y-%m-%d %H:%M:%S') log-rotate: $checked checked, $rotated rotated, $pruned retired logs pruned (cap ${MAX_BYTES} bytes)"
