#!/usr/bin/env bash
set -u -o pipefail   # NOT -e: one section failing must not abort the rest

# doctor — read-only health of this machine, and (from the MacBook) the mini
# too. One command, one place to look: this machine's LaunchAgents, the
# architecture map, brew, the on-demand half of scripts/drift-check.sh (its
# daily-push half stays a separate LaunchAgent — see below), and from the
# MacBook the whole remote path plus the Kuma view of the mini.
#
# Nothing here writes, restarts, or pushes to Uptime Kuma. The daily drift
# push, the 300s devhost heartbeat, and every applier (brew-upgrade,
# mini-macos-update, caddy-tailnet) stay separate and
# attended — this is read-only by construction, not by discipline.
#
# Self-routes on ~/.config/secrets/backend, same signal remote-dev.sh and
# human-queue.sh key off:
#   cache (the mini)   → LaunchAgents, architecture map, brew, drift (no push),
#                         devhost heartbeat (named, not run — it always pushes)
#   op    (the MacBook) → LaunchAgents, architecture map, brew, the MacBook→mini
#                         remote path, Kuma monitor states, then (unless
#                         --local) recurse into 'ssh mini make doctor'
#
# Two grades of the same sections:
#   doctor (default)  every finding fails the run — the owner's full view of the machine
#   --verify          what `make verify` runs, the factory's Watch of a dotfiles change. It fails only on
#                     what a change to this repo can break and WARNs on host conditions and other leads'
#                     drift: another owner's agent not in the map or the registry, a stale map row, a
#                     LaunchAgent not pointing into this checkout, an unclassified TCC program, a DOWN Kuma
#                     monitor. Still FAIL there: herdr-core, Claude account routing, an agent whose plist
#                     points into this checkout, an unmapped label of this checkout, a registry rule breach.
#                     (Pending OS/tailscale updates, failing jobs and storage are WARN in both.)
#                     It leaves the worktree section out: that line can never fail it, and its scan took
#                     most of the run.
#
# THREE GRADES, ONE VERDICT. ok = a check that held; warn = a condition somebody should act on; info = a fact (a count something else
# pages, a section that does not apply). The last line says "clean" only with zero failures AND zero warnings, otherwise
# "N passed, M warnings"; --json prints {"passed","failed","warnings","info"} as the last line for a heartbeat or a test. Exit 1 on
# a failure only: a warning never fails `make verify`. A new check chooses its grade on purpose: a baseline of zero warnings is
# what makes the next one visible (2026-11-15: "77 passed - clean" over ~30 warnings that nobody read).
#
# BASH 3.2. No mapfile, no ${var,,}, no "${arr[@]}" on a possibly-empty array
# under `set -u` — same constraint as devhost-health-check.sh and drift-check.sh,
# for the same reason: this is invoked via `make doctor` on a machine whose
# system bash is 3.2, and the LaunchAgent-safe idioms are the ones that also
# work interactively.

DOTFILES_DIR="${DOTFILES_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
BACKEND_FILE="${XDG_CONFIG_HOME:-$HOME/.config}/secrets/backend"
BACKEND=$(tr -d '[:space:]' < "$BACKEND_FILE" 2>/dev/null || echo "")
HOST="${REMOTE_DEV_HOST:-mini}"
KUMA_HOST="${KUMA_HOST:-homelab}"
KUMA_DB="${KUMA_DB:-/home/jkrumm/ssd/uptime-kuma/kuma.db}"

LOCAL_ONLY=0
VERIFY=0
JSON=0
for arg in "$@"; do
  case "$arg" in
    --local) LOCAL_ONLY=1 ;;
    --verify) VERIFY=1 ;;
    --json) JSON=1 ;;
    *) echo "usage: $(basename "$0") [--local] [--verify] [--json]" >&2; exit 1 ;;
  esac
done

# DOCTOR_SECTIONS="brew registry" runs only those sections (default: every one). SECTION is the one running: it names a failure.
SECTION=""
want() { SECTION=$1; case " ${DOCTOR_SECTIONS:-all} " in *" all "*|*" $1 "*) return 0 ;; *) return 1 ;; esac; }

# The main checkout of this repo (a worktree shares its .git): a LaunchAgent whose plist names a path in it is this repo's.
OWN_ROOT=$(dirname "$(git -C "$DOTFILES_DIR" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)")

pass=0
fail=0
nwarn=0
infos=0

# Three grades, and only the last line of the run tells them apart:
#   ok    a check that held
#   warn  a condition somebody should act on (counted: "clean" needs zero of them)
#   info  a fact, not a condition (a pending-update count something else pages, a section that does not apply here)
ok()   { printf '  \033[32m✓\033[0m %-30s %s\n' "$1" "${2:-}"; pass=$((pass + 1)); }
# DOCTOR_FAILS_FILE (scripts/doctor-signals.ts, the daily run): every failure is also appended there as `section<TAB>subject<TAB>detail`.
bad()  {
  printf '  \033[31m✗\033[0m %-30s %s\n' "$1" "${2:-}"; fail=$((fail + 1))
  [ -z "${DOCTOR_FAILS_FILE:-}" ] || printf '%s\t%s\t%s\n' "$SECTION" "$1" "$(printf '%s' "${2:-}" | tr '\t\n' '  ')" >> "$DOCTOR_FAILS_FILE"
}
warn() { printf '  \033[33m!\033[0m %-30s %s\n' "$1" "${2:-}"; nwarn=$((nwarn + 1)); }
info() { printf '  \033[2m·\033[0m %-30s %s\n' "$1" "${2:-}"; infos=$((infos + 1)); }
# A finding no change to this repo causes: a FAIL in doctor, a warning in --verify.
host_bad() { if [ "$VERIFY" -eq 1 ]; then warn "$1" "${2:-} (doctor fails this; not this repo's change)"; else bad "$1" "${2:-}"; fi; }
hdr()  { printf '\n  \033[1m%s\033[0m\n' "$1"; }

echo ""
echo "  $([ "$VERIFY" -eq 1 ] && echo verify || echo doctor) — $(hostname -s 2>/dev/null || echo "this machine") (backend=${BACKEND:-unset})"

# --- LaunchAgents (both machines) --------------------------------------------
# A missing program/WorkingDirectory, a down KeepAlive job, /tmp logs, and a
# plaintext credential in EnvironmentVariables. Each check exists because it
# once went unreported — two agents accumulated 40,000+ failed spawns with
# nothing saying so (docs/devhost-health.md).
section_launchagents() {
  hdr "LaunchAgents"
  local agent_dir="${LAUNCHAGENTS_DIR:-$HOME/Library/LaunchAgents}"
  local prefix="${LAUNCHAGENTS_PREFIX:-com.jkrumm.}"
  local uid
  uid=$(id -u)

  local plist
  for plist in "$agent_dir/$prefix"*.plist; do
    if [ ! -e "$plist" ]; then
      info "LaunchAgents" "no $prefix* agents in $agent_dir"
      return
    fi
    local label prog wd detail exitcode runs keepalive running pid note issues k
    label=$(basename "$plist" .plist)

    prog=$(/usr/bin/plutil -extract Program raw -o - "$plist" 2>/dev/null || true)
    [ -n "$prog" ] || prog=$(/usr/bin/plutil -extract ProgramArguments.0 raw -o - "$plist" 2>/dev/null || true)
    wd=$(/usr/bin/plutil -extract WorkingDirectory raw -o - "$plist" 2>/dev/null || true)

    # launchctl print is the only place the last exit code lives; a missing
    # job is not an error here (an agent can be legitimately unloaded).
    detail=$(launchctl print "gui/$uid/$label" 2>/dev/null || true)
    exitcode=$(printf '%s\n' "$detail" | sed -n 's/.*last exit code = \([0-9]*\).*/\1/p' | head -1)
    runs=$(printf '%s\n' "$detail" | sed -n 's/.*runs = \([0-9]*\).*/\1/p' | head -1)

    issues=""
    note=""
    case "$prog" in
      /*) [ -x "$prog" ] || issues="$issues; program missing: $prog" ;;
    esac
    [ -z "$wd" ] || [ -d "$wd" ] || issues="$issues; WorkingDirectory missing: $wd"

    # Exit codes are graded: 78 (EX_CONFIG) matters while the job has no pid; with
    # one it is an earlier start's (a launcher refusing before Postgres was up at
    # boot), said as information. Any other non-zero exit matters only if KeepAlive says
    # the job should be up and it is not (db-tunnel exits 255 on every lid
    # close by design and must not flag on that).
    keepalive=$(/usr/bin/plutil -extract KeepAlive raw -o - "$plist" 2>/dev/null || true)
    running=0
    grep -q 'state = running' < <(printf '%s\n' "$detail") && running=1
    pid=$(printf '%s\n' "$detail" | sed -n 's/^[[:space:]]*pid = \([0-9]*\)$/\1/p' | head -1)
    if [ "${exitcode:-0}" = "78" ] && [ -n "$pid" ]; then
      note="running (pid $pid); an earlier start exited 78 (EX_CONFIG)${runs:+, $runs runs}"
    elif [ "${exitcode:-0}" = "78" ]; then
      issues="$issues; last exit 78 (EX_CONFIG, not running)${runs:+ after $runs runs}"
    elif [ "${exitcode:-0}" != "0" ] && [ "$keepalive" = "true" ] && [ "$running" -eq 0 ]; then
      issues="$issues; KeepAlive job is down, last exit $exitcode${runs:+ after $runs runs}"
    fi

    for k in StandardOutPath StandardErrorPath; do
      case "$(/usr/bin/plutil -extract "$k" raw -o - "$plist" 2>/dev/null || true)" in
        /tmp/*|/private/tmp/*) issues="$issues; $k is in /tmp (swept; use ~/Library/Logs)" ;;
      esac
    done

    if grep -qiE '<key>[^<]*(TOKEN|SECRET|PASSWORD|API_?KEY)[^<]*</key>' \
        < <(/usr/bin/plutil -extract EnvironmentVariables xml1 -o - "$plist" 2>/dev/null); then
      issues="$issues; plaintext credential in EnvironmentVariables (move to op:// + a wrapper)"
    fi

    if [ -n "$issues" ]; then
      if grep -qF "$OWN_ROOT/" "$plist" 2>/dev/null; then bad "$label" "${issues#; }"; else host_bad "$label" "${issues#; }"; fi
    elif [ -n "$note" ]; then
      info "$label" "$note"
    else
      ok "$label" ""
    fi
  done
}

# --- host-agent (both machines) ------------------------------------------------
# The OpenTelemetry collector (agent/, make agent-setup): loaded and running, its loopback OTLP receiver answering, nothing
# thrown away in the last 24 hours, no retried export failure in the last 10 minutes (the log is the only signal of
# both), and the queue small. Not installed is a WARN: the MacBook gets it through make agent-setup, and a machine without it
# only lacks ClickStack metrics.
section_host_agent() {
  hdr "host-agent"
  local label="com.jkrumm.host-agent" agent_dir="${LAUNCHAGENTS_DIR:-$HOME/Library/LaunchAgents}" bin="$HOME/.local/bin/host-agent"
  local errlog="$HOME/Library/Logs/host-agent.err" queue="$HOME/.local/state/host-agent/queue"
  if [ ! -f "$agent_dir/$label.plist" ]; then
    warn "host-agent" "not installed — make agent-setup"
    return
  fi
  if ! grep -q 'state = running' < <(launchctl print "gui/$(id -u)/$label" 2>/dev/null); then
    bad "host-agent" "not running — check $errlog"
    return
  fi
  ok "host-agent" "running, $("$bin" --version 2>/dev/null | awk '{print $NF}' | sed 's/^/v/')"

  local code n=0
  # a start takes a few seconds before the receiver listens
  while :; do
    code=$(curl -s -m 3 -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' -d '{"resourceSpans":[]}' \
      http://127.0.0.1:4417/v1/traces 2>/dev/null || true)
    [ "$code" = "200" ] && break
    n=$((n + 1)); [ "$n" -ge 4 ] && break
    sleep 3
  done
  if [ "$code" = "200" ]; then ok "host-agent receiver" "127.0.0.1:4417 answers"; else bad "host-agent receiver" "127.0.0.1:4417 answered '${code:-nothing}' — check $errlog"; fi

  # Thrown away for good: a refusal the exporter does not retry (a 404, a 400). Every such line of the last 24 h counts, in
  # the rotated log too (log-rotate keeps one). A batch "interrupted due to shutdown" stays in the persistent queue.
  local dropped logs=("$errlog")
  [ -f "$errlog.1" ] && logs=("$errlog.1" "$errlog")
  dropped=$(cat "${logs[@]}" | grep 'Dropping data' | grep -v 'interrupted due to shutdown' \
    | awk -v since="$(( $(date +%s) - 86400 ))" '
      # seconds since 1970 of 2026-11-17T22:37:40.855+0100
      function epoch(t,  y, m, d, era, yoe, doy, off) {
        y = substr(t, 1, 4) + 0; m = substr(t, 6, 2) + 0; d = substr(t, 9, 2) + 0
        if (m <= 2) y--
        era = int(y / 400); yoe = y - era * 400
        doy = int((153 * (m > 2 ? m - 3 : m + 9) + 2) / 5) + d - 1
        off = substr(t, length(t) - 4)
        return (era * 146097 + yoe * 365 + int(yoe / 4) - int(yoe / 100) + doy - 719468) * 86400 \
          + substr(t, 12, 2) * 3600 + substr(t, 15, 2) * 60 + substr(t, 18, 2) \
          - (substr(off, 1, 1) == "-" ? -1 : 1) * (substr(off, 2, 2) * 3600 + substr(off, 4, 2) * 60)
      }
      $1 ~ /^[0-9]+-[0-9]+-[0-9]+T/ && epoch($1) >= since {
        batches++
        if (first == "") first = substr($1, 1, 19)
        if (match($0, /"dropped_items": *[0-9]+/)) { n = substr($0, RSTART, RLENGTH); sub(/.*: */, "", n); items += n }
        s = match($0, /HTTP Status Code [0-9]+/) ? substr($0, RSTART + 17, RLENGTH - 17) : "none"
        if (!(s in seen)) { seen[s] = 1; status = status (status == "" ? "" : ", ") s }
      }
      END { if (batches) printf "%d items in %d batches thrown away in the last 24 h (HTTP status %s), first %s", items, batches, status, first }')
  if [ ! -r "$errlog" ]; then
    warn "host-agent drops" "cannot read $errlog"
  elif [ -n "$dropped" ]; then
    warn "host-agent drops" "$dropped — not sent again, see $errlog"
  else
    ok "host-agent drops" "nothing thrown away in the last 24 h"
  fi

  # Still going on: a failure the exporter retries from the disk queue, in the last 10 minutes.
  local last ts epoch
  last=$(grep -E 'Exporting failed|export failed' "$errlog" 2>/dev/null | grep -v 'Dropping data' | tail -n 1 || true)
  # the collector logs local time with a numeric offset: 2026-11-17T22:37:40.855+0100
  ts=$(printf '%s' "$last" | sed -n 's/^\([0-9T:-]*\)\.[0-9]*\([+-][0-9]\{4\}\).*/\1\2/p')
  epoch=$([ -n "$ts" ] && date -j -f '%Y-%m-%dT%H:%M:%S%z' "$ts" +%s 2>/dev/null || true)
  if [ -n "$epoch" ] && [ $(( $(date +%s) - epoch )) -lt 600 ]; then
    warn "host-agent export" "failing within the last 10 min (retried, the data waits in the disk queue): $(printf '%s' "$last" | cut -c1-140)"
  else
    ok "host-agent export" "no retried export failure in the last 10 min"
  fi

  local kb
  kb=$(du -sk "$queue" 2>/dev/null | awk '{print $1}')
  if [ "${kb:-0}" -gt 204800 ]; then warn "host-agent queue" "$((kb / 1024)) MiB on disk — ClickStack unreachable for long?"; else info "host-agent queue" "$((${kb:-0} / 1024)) MiB on disk"; fi

  # mactop serves the metrics the collector scrapes, and a scrape that fails logs to the same err file.
  local mactop_count
  mactop_count=$(curl -s -m 5 http://127.0.0.1:9101/metrics 2>/dev/null | grep -c '^mactop_power_watts{component="system"}' || true)
  if [ "${mactop_count:-0}" -ge 1 ]; then ok "mactop" "127.0.0.1:9101 serves its metrics"; else bad "mactop" "127.0.0.1:9101 serves nothing — make agent-setup, check ~/Library/Logs/mactop.err"; fi
  last=$(grep 'Failed to scrape Prometheus endpoint' "$errlog" 2>/dev/null | tail -n 1 || true)
  ts=$(printf '%s' "$last" | sed -n 's/^\([0-9T:-]*\)\.[0-9]*\([+-][0-9]\{4\}\).*/\1\2/p')
  epoch=$([ -n "$ts" ] && date -j -f '%Y-%m-%dT%H:%M:%S%z' "$ts" +%s 2>/dev/null || true)
  if [ -n "$epoch" ] && [ $(( $(date +%s) - epoch )) -lt 600 ]; then
    warn "host-agent mactop scrape" "failing within the last 10 min: $(printf '%s' "$last" | cut -c1-140)"
  else
    ok "host-agent mactop scrape" "no scrape failure in the last 10 min"
  fi
}

# --- herdr-core (both machines) ----------------------------------------------
# The same grader the mini's heartbeat runs (scripts/lib/core-health.sh): the core is up
# (lib/core-up.sh: the socket answers AND a launchd-born core exists, else FAIL, a stray included), `hc server
# status` answers, core and holders are attributed to Herdr Core.app (hc-responsible.py, WARN), version parity
# with the other machine (WARN). core_up runs before any `hc` call, because `hc` auto-starts a stray core.
section_core() {
  hdr "herdr-core"
  # shellcheck source=lib/core-health.sh
  source "$DOTFILES_DIR/scripts/lib/core-health.sh"
  local msg rc=0
  msg=$(core_health_check) || rc=$?
  case "$rc" in
    0) ok "herdr-core" "$msg" ;;
    2) warn "herdr-core" "$msg" ;;
    *) bad "herdr-core" "$msg" ;;
  esac
}

# --- Architecture map (both machines) ----------------------------------------
# Every launchd label loaded/on-disk on this machine must appear in
# docs/architecture.md. The script itself already covers both machines (the
# MacBook's agent list was inventoried into the map 2026-08-30) — nothing to
# extend here, just run it.
section_architecture() {
  hdr "Architecture map (docs/architecture.md)"
  local out rc
  local soft=""
  [ "$VERIFY" -eq 1 ] && soft="--soft"
  out=$(bash "$DOTFILES_DIR/scripts/architecture-check.sh" $soft 2>&1)
  rc=$?
  printf '%s\n' "$out" | sed 's/^/    /'
  if [ "$rc" -eq 0 ]; then
    ok "architecture map" "every loaded/on-disk label is mapped, every mapped label exists"
  else
    bad "architecture map" "map drift (unmapped or stale labels) — see above"
  fi
}

# --- Homebrew (both machines) -------------------------------------------------
# Report-only, informational — not a pass/fail gate. homebrew/core moves daily,
# so "N outdated" is true almost always; the applier is `make brew-upgrade`,
# never this. Pin drift is reported the same way: the enforcement is `brew pin`
# itself (see scripts/brew-upgrade.sh's header), this just names a surprise.
section_brew() {
  hdr "Homebrew"
  if ! command -v brew >/dev/null 2>&1; then
    info "brew" "not installed"
    return
  fi
  local outdated pinned
  outdated=$(brew outdated --quiet 2>/dev/null | grep -c . || true)
  # A count, not a condition: brew-upgrade's own recency is graded by drift-check ("brew-upgrade 2d ago").
  info "outdated formula(e)/cask(s)" "${outdated:-0} (apply with: make brew-upgrade)"
  # The expected set is brew-upgrade.sh's HELD list, the one place a pin and its reason are declared.
  # Only the ones installed here: brew-upgrade.sh pins nothing for a held formula this machine does not have.
  local held f all_held
  all_held=$(sed -n 's/^HELD=(\(.*\))$/\1/p' "$DOTFILES_DIR/scripts/brew-upgrade.sh" 2>/dev/null)
  held=""
  for f in $all_held; do
    brew list --formula --versions "$f" >/dev/null 2>&1 && held="$held $f"
  done
  held=$(printf '%s\n' $held | sort | tr '\n' ' ' | sed 's/ *$//')
  pinned=$(brew list --pinned --formula 2>/dev/null | sort | tr '\n' ' ' | sed 's/ *$//')
  if [ -z "$all_held" ]; then
    warn "pinned" "no HELD=(...) line in scripts/brew-upgrade.sh to compare against"
  elif [ "$pinned" = "$held" ]; then
    ok "pinned" "${pinned:-<none>} (the installed part of the HELD list)"
  else
    warn "pinned" "expected '$held' (HELD in scripts/brew-upgrade.sh), got '${pinned:-<none>}'"
  fi
}

# --- Bun (both machines) ------------------------------------------------------
# The system Bun is the oven-sh/bun tap formula; .bun-version at the repo root is the pin. `make bun-upgrade` moves
# the formula, the move's order is skills/upgrade-deps/machine.md §Bun. A different version on either side fails.
section_bun() {
  hdr "Bun"
  local pin dir have
  pin=$(cat "$DOTFILES_DIR/.bun-version" 2>/dev/null | tr -d '[:space:]' || true)
  if [ -z "$pin" ]; then
    bad "bun" ".bun-version is missing or empty at $DOTFILES_DIR"
    return
  fi
  dir=$(/bin/bash "$DOTFILES_DIR/scripts/lib/bun-bin.sh" 2>/dev/null) || { bad "bun" "no bun found (brew install oven-sh/bun/bun)"; return; }
  have=$("$dir/bun" --version 2>/dev/null | tr -d '[:space:]')
  if [ "$have" = "$pin" ]; then
    ok "bun" "$have ($dir/bun), the .bun-version pin"
  else
    bad "bun" "$dir/bun is ${have:-unreadable}, .bun-version pins $pin (make bun-upgrade, then the order in skills/upgrade-deps/machine.md §Bun)"
  fi
}

# --- Worktrees (both machines) ------------------------------------------------
# Nudge only, never fails: reclaimable git worktrees across SourceRoot +
# IuRoot. scripts/worktree-audit.sh --count does the actual scan/classify;
# this just surfaces the one-line result.
section_worktrees() {
  hdr "Worktrees"
  local line
  line=$(bash "$DOTFILES_DIR/scripts/worktree-audit.sh" --count 2>/dev/null) || line="worktrees: check failed"
  # Leads leave merged worktrees behind all day, so a handful is the normal state; a pile is a warning.
  local n limit="${WORKTREE_WARN_COUNT:-30}"
  n=$(printf '%s' "${line#worktrees: }" | sed -n 's/^\([0-9][0-9]*\) reclaimable.*/\1/p')
  if [ -n "$n" ] && [ "$n" -ge "$limit" ]; then
    warn "worktrees" "${line#worktrees: } ($limit or more)"
  else
    info "worktrees" "${line#worktrees: }"
  fi
}

# --- Drift (mini only, no push) -----------------------------------------------
# scripts/drift-check.sh --no-push: same report the daily heartbeat side job pushes to
# Uptime Kuma, without touching Kuma. Never applies anything — see that
# script's header for why an unattended upgrader on this host is the wrong
# trade.
section_drift() {
  hdr "Drift (pins, brew recency, macOS) — no push"
  local out rc
  out=$(bash "$DOTFILES_DIR/scripts/drift-check.sh" --no-push 2>&1)
  rc=$?
  printf '%s\n' "$out" | sed 's/^/    /'
  # Stale drift (a pending OS update, a Tailscale release) is maintenance that waits for the
  # owner's window, not a broken host. The `MacMini Drift - Push` monitor already pages it;
  # failing verify as well turned every factory Watch red for changes that cannot move it
  # (Issue 737). So stale entries (`✗` lines) are a WARN. An exit 1 without one is a crashed
  # script, and that stays a FAIL.
  if [ "$rc" -eq 0 ]; then
    ok "drift-check" "clean"
  elif [ "$rc" -eq 1 ] && grep -q '^ *✗ ' < <(printf '%s\n' "$out"); then
    # Pending maintenance that waits for the owner's window (a tailscale release, a macOS update that needs a restart):
    # the Drift monitor pages it, so here it is a fact with a count, not a second alarm that keeps "clean" out of reach.
    info "drift-check" "$(printf '%s\n' "$out" | grep -c '^ *✗ ') past its grace — see above (the Drift monitor pages it)"
  else
    bad "drift-check" "drift-check failed (exit $rc) — see above"
  fi
}

# --- devhost heartbeat, named not run (mini only) -----------------------------
# scripts/devhost-health-check.sh has no print-only mode — every run pushes to
# `MacMini Dev Host - Push` if the push URL file exists. Running it here would
# violate this script's own read-only contract, so it is named instead of
# invoked; `make devhost-health-check` or the Kuma dashboard is the live read.
section_devhost_heartbeat() {
  hdr "devhost-health-check"
  info "devhost-health-check" "always pushes to Uptime Kuma (no print-only mode) — run 'make devhost-health-check' by hand, or check the Kuma dashboard"
}

# --- Claude accounts (mini) ---------------------------------------------------
# claude-accounts-verify is the only grader (docs/claude-accounts.md §Operate): FAIL rows fail this section, WARN rows don't.
section_claude_accounts() {
  hdr "Claude accounts (claude-accounts-verify)"
  local out rc=0
  # Over ssh the login keychain is invisible (every account reads "NOT logged in"). Outside a core terminal, run the
  # verify through the running herdr-core, whose children see the keychain. Never `hc` when no core runs: it would start a stray one.
  # shellcheck source=lib/core-up.sh
  source "$DOTFILES_DIR/scripts/lib/core-up.sh"
  if [ -z "${HC_TERMINAL_ID:-}" ] && command -v hc >/dev/null 2>&1 && core_up; then
    out=$(hc exec --timeout 120 /bin/bash "$DOTFILES_DIR/scripts/claude-accounts-verify.sh" 2>&1) || rc=$?
  else
    out=$(/bin/bash "$DOTFILES_DIR/scripts/claude-accounts-verify.sh" 2>&1) || rc=$?
  fi
  printf '%s\n' "$out" | sed 's/^/    /'
  if [ "$rc" -eq 0 ]; then
    # a WARN row is a warning here too: 0 FAIL is not "clean" while a quota cache is empty or a Claude Code version is unstamped
    local row n=0
    while IFS= read -r row; do
      [ -n "$row" ] || continue
      warn "claude accounts" "$(printf '%s' "$row" | sed 's/^ *WARN  *//')"; n=$((n + 1))
    done < <(printf '%s\n' "$out" | grep '^ *WARN ')
    [ "$n" -gt 0 ] || ok "claude accounts" "$(printf '%s\n' "$out" | tail -n 1)"
  else
    bad "claude accounts" "verify reported FAIL rows — see above (make claude-accounts-verify)"
  fi
}

# --- claude-account version, both machines (mini) -----------------------------
# `claude-account` is the factory's accounts package on both machines (docs/claude-accounts.md §Package): the mini runs the
# live release, the MacBook a copy scripts/claude-account-sync.sh keeps level. A difference is a warning, never a failure:
# the MacBook is behind for the minutes between a deploy and its sync, or it is off.
section_claude_account_version() {
  hdr "claude-account version (mini and MacBook)"
  local mini mac rc=0
  mini=$(claude-account --version 2>&1) || mini=""
  case "$mini" in
    "@software-factory/accounts "*) ;;
    *) warn "claude-account (mini)" "not the accounts package: make claude-account-link"; return ;;
  esac
  mac=$(ssh -o ConnectTimeout=8 -o BatchMode=yes iumac account-version 2>/dev/null) || rc=$?
  case "$rc" in
    0) if [ "$mac" = "$mini" ]; then
         ok "claude-account version" "$mini on both machines"
       else
         warn "claude-account version" "mini $mini, MacBook ${mac:-nothing}: ssh iumac claude-account-sync"
       fi ;;
    126 | 127) warn "claude-account version" "the MacBook gate has no account-version yet — ssh iumac dotfiles-sync" ;;
    *) info "claude-account version" "mini $mini; the MacBook did not answer (rc=$rc): off, asleep or off the tailnet" ;;
  esac
}

# --- claude-account snapshot script (mini) ------------------------------------
# scripts/claude-account-snapshot.sh is what the peer's forced command runs for `claude-account health`: its command text
# must be the package's PEER_SCRIPT. Checked here and not in `make check`, which does not depend on the live release.
section_claude_account_snapshot() {
  hdr "claude-account snapshot script"
  local pkg="${CLAUDE_ACCOUNTS_PKG:-$HOME/.software-factory/current/packages/accounts/src/index.ts}" want have
  [ -r "$pkg" ] || { info "account snapshot" "no live accounts package at $pkg"; return; }
  local bun_dir
  bun_dir=$(/bin/bash "$DOTFILES_DIR/scripts/lib/bun-bin.sh" 2>/dev/null) || { warn "account snapshot" "bun not found — not compared"; return; }
  want=$("$bun_dir/bun" -e 'const m = await import(process.argv[1]); process.stdout.write(m.PEER_SCRIPT.replaceAll(m.HOME_BIN, "\"$HOME/.local/bin/claude-account\""))' "$pkg" 2>/dev/null)
  have=$(grep '^"$HOME/.local/bin/claude-account"' "$DOTFILES_DIR/scripts/claude-account-snapshot.sh")
  [ -n "$want" ] || { warn "account snapshot" "could not read PEER_SCRIPT from $pkg — not compared"; return; }
  if [ "$want" = "$have" ]; then
    ok "account snapshot" "matches the package's PEER_SCRIPT"
  else
    warn "account snapshot" "scripts/claude-account-snapshot.sh differs from the package's PEER_SCRIPT"
  fi
}

# --- Remote path — MacBook -> mini (MacBook only) -----------------------------
# Tailscale, ssh, ControlMaster, agent isolation + forwarding (mini-fwd), then the GitHub
# credential + push rights. The reverse mini->iumac leg is not probed here: it
# is only meaningful running ON the mini, which this section by definition is
# not.
section_remote_path() {
  hdr "Remote path — MacBook → $HOST"

  # shellcheck source=lib/tailscale-cli.sh
  source "$DOTFILES_DIR/scripts/lib/tailscale-cli.sh"
  if [ -n "${TAILSCALE_BIN:-}" ]; then
    local ping_out
    ping_out=$(ts_run ping --c=1 "$HOST" 2>&1 | head -1)
    case "$ping_out" in
      *"via DERP"*) ok "tailscale reachable" "via DERP relay — slower than it should be" ;;
      pong*)        ok "tailscale reachable" "direct" ;;
      *)            bad "tailscale reachable" "$ping_out" ;;
    esac
  else
    info "tailscale reachable" "Tailscale.app not found"
  fi

  # The reverse reach (docs/remote-dev.md): a Tailscale logout deletes this door, tailnet-sshd.sh puts it back within a minute.
  if [ -f "${LAUNCHAGENTS_DIR:-$HOME/Library/LaunchAgents}/com.jkrumm.tailnet-sshd.plist" ]; then
    local serve_conf
    if ! serve_conf=$(ts_run serve status --json 2>&1); then
      warn "door :2222 (mini → here)" "serve config unreadable: $serve_conf"
    elif grep -q '"127.0.0.1:2222"' <<<"$serve_conf"; then
      ok "door :2222 (mini → here)" "tailscale serve forwards it"
    else
      host_bad "door :2222 (mini → here)" "no serve forward: ssh iumac times out — see ~/Library/Logs/tailnet-sshd.err"
    fi
  fi

  if ssh -o ConnectTimeout=10 -o BatchMode=yes "$HOST" true 2>/dev/null; then
    ok "ssh $HOST" "$(ssh "$HOST" 'echo $USER@$(hostname -s)' 2>/dev/null)"
  else
    bad "ssh $HOST" "cannot connect — check 'ssh -v $HOST'"
  fi

  if ssh -O check "$HOST" >/dev/null 2>&1; then
    ok "ControlMaster" "multiplexing live (one handshake, one biometric approval)"
  else
    info "ControlMaster" "no master socket — next connection creates one"
  fi

  # Plain `ssh mini` must never touch the 1Password agent (macOS AppData dialog).
  local cfg
  cfg=$(ssh -G "$HOST" 2>/dev/null)
  if grep -qx 'identityagent none' < <(printf '%s\n' "$cfg") && grep -qx 'forwardagent no' < <(printf '%s\n' "$cfg"); then
    ok "ssh $HOST agent-free" "IdentityAgent none, ForwardAgent no"
  else
    bad "ssh $HOST agent-free" "ssh -G $HOST must report identityagent none + forwardagent no (make _setup-ssh)"
  fi

  # Forwarding lives on the mini-fwd alias (1Password agent; may prompt).
  if ssh -o ControlPath=none -o BatchMode=yes "$HOST-fwd" 'ssh-add -l' >/dev/null 2>&1; then
    ok "agent forwarding" "$HOST-fwd: mini can use this machine's keys"
  else
    bad "agent forwarding" "$HOST-fwd: forwarded agent has no usable keys"
  fi

  if ! ssh "$HOST" 'printf "protocol=https\nhost=github.com\n\n" | "$HOME/.local/bin/git-credential-secrets-cache" get 2>/dev/null | grep -q "^password=."' 2>/dev/null; then
    bad "github credential" "unresolvable — 'make git-headless' / 'make secrets-seed'"
  else
    ok "github credential" "resolves from the secrets cache"

    # A resolvable token that lacks Contents:write fails only on a real push —
    # exactly how a read-only PAT hid before. --dry-run performs the same
    # git-receive-pack authorization check GitHub does, without writing.
    local probe
    probe=$(ssh "$HOST" 'cd "$HOME/SourceRoot/dotfiles" 2>/dev/null \
      && GIT_TERMINAL_PROMPT=0 git push --dry-run origin HEAD:refs/heads/doctor-push-probe 2>&1' 2>/dev/null)
    case "$probe" in
      *"[new branch]"*|*"Everything up-to-date"*)
        ok "github push rights" "verified by dry-run (nothing written)" ;;
      *denied*|*403*|*"Authentication failed"*)
        bad "github push rights" "token resolves but cannot push — needs Contents: read and write" ;;
      *)
        warn "github push rights" "inconclusive — ${probe:-no output from git}" ;;
    esac
  fi
}

# --- Kuma monitor states (MacBook only) ---------------------------------------
# Read straight from Uptime Kuma's SQLite on homelab, over keyless Tailscale
# SSH — the one view of the dev host that survives the dev host being down or
# 1Password being locked.
section_kuma() {
  hdr "Uptime Kuma — MacMini monitors (via $KUMA_HOST, keyless)"
  local kuma_sql kuma_out
  kuma_sql='SELECT m.name || "|" ||
    CASE h.status WHEN 1 THEN "UP  " ELSE "DOWN" END || "|" ||
    datetime(h.time) || "|" || substr(coalesce(h.msg,""),1,84)
    FROM monitor m JOIN heartbeat h
      ON h.id=(SELECT id FROM heartbeat WHERE monitor_id=m.id ORDER BY time DESC LIMIT 1)
    WHERE m.name LIKE "%MacMini%" ORDER BY m.name;'
  # shellcheck disable=SC2029  # both expand HERE on purpose: db path + query
  kuma_out=$(ssh -o ConnectTimeout=6 -o BatchMode=yes "$KUMA_HOST" "sqlite3 -readonly '$KUMA_DB' '$kuma_sql'" 2>/dev/null)
  if [ -z "$kuma_out" ]; then
    info "kuma monitors" "unavailable ($KUMA_HOST unreachable or sqlite3 missing) — not a dev-host fault"
    return
  fi
  printf '%s\n' "$kuma_out" | while IFS='|' read -r name status when msg; do
    printf '    %-28s %s  %s utc  %s\n' "$name" "$status" "$when" "$msg"
  done
  # `case`, not `grep -q`: under pipefail a grep that exits early on its first
  # match turns the writer's SIGPIPE into a false failure.
  case "$kuma_out" in
    *"|DOWN|"*) host_bad "kuma monitors" "at least one MacMini monitor is DOWN — see above" ;;
    *)          ok "kuma monitors" "all up" ;;
  esac
}

# --- Background jobs (both machines) -------------------------------------------
# The graded table from jobs-grade — the only grading logic. Informational: a bad
# grade is a skip-style note here, the heartbeat relays it to Slack.
section_jobs() {
  hdr "Background jobs (jobrun state dir)"
  local bun_dir out summary rc=0
  bun_dir=$(/bin/bash "$DOTFILES_DIR/scripts/lib/bun-bin.sh" 2>/dev/null) || { warn "jobs" "bun not found — not graded"; return; }
  out=$("$bun_dir/bun" "$DOTFILES_DIR/scripts/lib/jobs-grade.ts" --table 2>&1) || rc=$?   # one grading run: table + verdict line
  summary=$(printf '%s\n' "$out" | tail -n 1)
  printf '%s\n' "$out" | sed '$d' | sed 's/^/    /'
  case "$rc" in
    0) ok "jobs" "$summary" ;;
    2) warn "jobs" "$summary (the heartbeat posts changes to Slack)" ;;
    *) warn "jobs" "jobs-grade failed (rc=$rc): $summary" ;;
  esac
}

# --- Service registry (mini) --------------------------------------------------
# config/mini/services.yaml + the repos' mini-services.yaml (docs/mini-registry.md): FAIL on a loaded job the registry does
# not know, on a job whose program is inside a worktree and on a service below its declared process_type (or whose plist lost it); a budget breach is a WARN. The same check feeds the heartbeat.
section_registry() {
  hdr "Service registry (make mini-ps)"
  local bun_dir out summary debt rc=0
  bun_dir=$(/bin/bash "$DOTFILES_DIR/scripts/lib/bun-bin.sh" 2>/dev/null) || { warn "registry" "bun not found — not checked"; return; }
  out=$("$bun_dir/bun" "$DOTFILES_DIR/scripts/mini-registry.ts" check 2>&1) || rc=$?
  summary=$(printf '%s\n' "$out" | tail -n 1)
  printf '%s\n' "$out" | sed '$d' | sed 's/^/    /'
  debt=$("$bun_dir/bun" "$DOTFILES_DIR/scripts/mini-registry.ts" debt 2>&1) || true
  if [[ -n "$debt" ]]; then
    printf '    recorded breaches (debt, exceptions; rules/run-on-mini.md):\n'
    printf '%s\n' "$debt" | sed 's/^/      /'
  fi
  # --verify: another lead's fresh unregistered job, or a name two repos' registry files both claim, is not this change's.
  # An invalid registry prints "FAIL registry invalid:" plus indented error lines and no summary; every other FAIL line stays a FAIL.
  if [ "$rc" -eq 1 ] && [ "$VERIFY" -eq 1 ]; then
    local own_fail
    own_fail=$(printf '%s\n' "$out" | grep -vE '^FAIL loaded job not in the registry|^registry: ' \
      | awk '!/^FAIL service not loaded \[/ || /^FAIL service not loaded \[dotfiles\]/' \
      | grep -E '^FAIL|^  [^ ]' | grep -vE '^  duplicate name |^FAIL registry invalid:$' || true)
    if [ -z "$own_fail" ]; then rc=2; fi
  fi
  case "$rc" in
    0) ok "registry" "$summary" ;;
    2) # one warning per finding line: the count is what "clean" is judged on
      local wl n=0
      while IFS= read -r wl; do
        [ -n "$wl" ] || continue
        wl=${wl#WARN }
        warn "registry" "${wl#FAIL }"; n=$((n + 1))
      done < <(printf '%s\n' "$out" | grep -E '^WARN |^FAIL service not loaded ')
      # an unread probe is named in the last line alone
      if [ "$n" -eq 0 ] || [[ "$summary" == *"probes failed"* ]]; then warn "registry" "$summary"; fi ;;
    *) bad "registry" "$summary" ;;
  esac
}

# TCC: a LaunchAgent program that is ad-hoc signed or on a versioned path loses its file-access grant on every
# upgrade (docs/tcc.md). Static and read-only; the check itself lives in scripts/tcc-check.sh.
section_tcc() {
  hdr "TCC (durable file-access grants)"
  local out rc=0
  out=$(bash "$DOTFILES_DIR/scripts/tcc-check.sh" 2>&1) || rc=$?
  if [ "$rc" -eq 0 ]; then ok "tcc" "$(printf '%s' "$out" | sed 's/^ *✓ tcc: //')"; return; fi
  printf '%s\n' "$out" | sed 's/^/    /'
  host_bad "tcc" "unclassified LaunchAgent program(s) above (docs/tcc.md)"
}

# External volume (docs/external-ssd.md), the mini's only (BACKEND=cache): silent while config/external-volume.json says attached=false; with it true,
# OK when present, a yellow WARN (never a failure) when absent, locked or unreadable.
section_external_volume() {
  local out rc=0
  out=$(bash "$DOTFILES_DIR/scripts/external-volume-check.sh" 2>&1) || rc=$?
  [ -n "$out" ] || return 0
  hdr "External volume"
  if [ "$rc" -eq 0 ]; then ok "external volume" "$out"; else warn "external volume" "$out"; fi
  # The same age check the heartbeat FAILs on (the local stamps, never the volume): doctor shows it yellow like every host condition.
  rc=0; out=$(bash "$DOTFILES_DIR/scripts/ext-mirror-check.sh" 2>&1) || rc=$?
  [ -n "$out" ] || return 0
  if [ "$rc" -eq 0 ]; then ok "ext mirror" "$out"; else warn "ext mirror" "$out"; fi
}

# Storage (docs/storage.md §Status), both machines: warns on a declared automount share that is not healthy and, on the
# mini, on a mirror older than 36 h. A warning, never a failure, and never in the liveness push.
section_storage() {
  hdr "Storage (make storage-status)"
  local out rc=0 n
  out=$(bash "$DOTFILES_DIR/scripts/storage-status.sh" --json 2>&1) || rc=$?
  if [ "$rc" -ne 0 ] || ! printf '%s' "$out" | jq -e . >/dev/null 2>&1; then
    warn "storage" "storage-status failed (rc=$rc): $(printf '%s' "$out" | head -n 1)"
    return
  fi
  if [ "$(printf '%s' "$out" | jq '.shares | length')" -eq 0 ]; then
    info "storage shares" "$(printf '%s' "$out" | jq -r '.shares_reason // "none declared"')"
  fi
  while IFS='|' read -r name state warned reason; do
    [ -n "$name" ] || continue
    if [ "$warned" = true ]; then warn "storage $name" "$state: $reason"
    else ok "storage $name" "$state"; fi
  done < <(printf '%s' "$out" | jq -r '. as $s | .shares[] | .name as $n | "\(.name)|\(.state)|\([$s.warnings[] | select(.subject == $n)] | length > 0)|\(.reason // "")"')
  n=$(printf '%s' "$out" | jq -r '.warnings[] | select(.code == "mirror_stale") | .message')
  if [ -n "$n" ]; then warn "storage mirror" "$n"
  elif [ "$(printf '%s' "$out" | jq '.mirror.available')" = true ]; then ok "storage mirror" "finished $(printf '%s' "$out" | jq '(.mirror.age_seconds / 3600) | floor') h ago"; fi
}

# Host waste (docs/host-waste.md), the mini's only: orphaned sleeps, tailscaled CPU over 10 s, Photos analysis, sshd sessions, bun's clone path, temp-folder orphans.
# Each is a yellow WARN (exit 2 from the check), never a failure: the causes are other jobs' work, not this repo's change.
section_host_waste() {
  hdr "Host waste (make host-waste-check)"
  local c out rc
  for c in orphan-sleeps tailscaled mediaanalysisd sshd-sessions bun-clone fsmonitor tmp-orphans; do
    rc=0; out=$(bash "$DOTFILES_DIR/scripts/host-waste-check.sh" "$c" 2>&1) || rc=$?
    case "$rc" in
      0) ok "waste $c" "$out" ;;
      2) warn "waste $c" "$out" ;;
      *) warn "waste $c" "check failed (rc=$rc): $out" ;;
    esac
  done
}

# --- 1Password service account (the mini) --------------------------------------
# op under the cached token reports SERVICE_ACCOUNT (scripts/op-service-account.sh).
section_service_account() {
  hdr "1Password service account"
  local out rc=0
  out=$(bash "$DOTFILES_DIR/scripts/op-service-account.sh" check 2>&1) || rc=$?
  case "$rc" in
    0) ok "service account" "$out" ;;
    3) warn "service account" "$out" ;;
    *) host_bad "service account" "$out" ;;
  esac
}

# --- Passwordless root commands (the mini) -------------------------------------
# scripts/sudoers.sh check (make sudoers-check): the host grants exactly scripts/sudoers.d/factory-host. A warning in both
# grades: the install needs the owner's password, and a job without its line says so and does nothing.
section_sudoers() {
  hdr "Root commands without a password (make sudoers-check)"
  local out rc=0
  out=$(bash "$DOTFILES_DIR/scripts/sudoers.sh" check 2>&1) || rc=$?
  if [ "$rc" -eq 0 ]; then ok "sudoers list" "$(printf '%s\n' "$out" | grep -c '✓ listed: ') commands, nothing extra"; return; fi
  printf '%s\n' "$out" | grep -v '✓ listed: ' | sed 's/^/    /'
  warn "sudoers list" "the host differs from scripts/sudoers.d/factory-host — the owner runs make sudoers-install"
}

# --- Agent notes (both machines) ------------------------------------------------
# `agent-note` (docs/remote-dev.md §Agent notes): the command is on PATH, and the path to the other machine
# answers. Mini: the gate verb `term-ls` over ssh iumac. MacBook: the mini is linked in this machine's core.
# A MacBook that is off or has not pulled the new gate is a host condition (WARN), never a failure.
section_agent_notes() {
  hdr "Agent notes (agent-note)"
  if command -v agent-note >/dev/null 2>&1; then
    ok "agent-note" "on PATH"
  else
    bad "agent-note" "not on PATH — make setup"
    return
  fi
  local out rc=0
  if [ "$BACKEND" = "cache" ]; then
    out=$(ssh -o ConnectTimeout=8 -o BatchMode=yes iumac term-ls 2>/dev/null) || rc=$?
    case "$rc" in
      0) if printf '%s' "$out" | jq -e 'type == "array"' >/dev/null 2>&1; then
           ok "mini → MacBook" "ssh iumac term-ls: $(printf '%s' "$out" | jq 'length') terminal(s) take notes"
         else
           warn "mini → MacBook" "term-ls answered with something that is not a list"
         fi ;;
      126 | 127) warn "mini → MacBook" "the MacBook gate has no term-ls yet — ssh iumac dotfiles-sync" ;;
      *) # shellcheck source=lib/tailscale-cli.sh
         source "$DOTFILES_DIR/scripts/lib/tailscale-cli.sh"
         if [ "$rc" -eq 255 ] && ts_run ping --c=1 --until-direct=false --timeout=5s iumac >/dev/null 2>&1; then
           warn "mini → MacBook" "the MacBook is on the tailnet but ssh iumac fails: its :2222 door is down — on the MacBook: make tailnet-sshd-status"
         else
           warn "mini → MacBook" "ssh iumac term-ls failed (rc=$rc): the MacBook is off, asleep or off the tailnet, or has no core up"
         fi ;;
    esac
  else
    if hc machine ls --json 2>/dev/null | jq -e '.machines | tostring | test("\"mini\"")' >/dev/null 2>&1; then
      ok "MacBook → mini" "the mini is linked in this machine's core (hc machine ls)"
    else
      warn "MacBook → mini" "the mini is not linked in this core — hc machine add mini"
    fi
  fi
}

# --- Run -----------------------------------------------------------------------

want launchagents && section_launchagents
want host_agent && section_host_agent
want core && section_core
want tcc && section_tcc
want architecture && section_architecture
want jobs && section_jobs
want storage && section_storage
want brew && section_brew
want bun && section_bun
[ "$VERIFY" -eq 0 ] && want worktrees && section_worktrees

if [ "$BACKEND" = "cache" ]; then
  want external_volume && section_external_volume   # the mini's drive: never on the MacBook
  want registry && section_registry
  want host_waste && section_host_waste
  want sudoers && section_sudoers
  want drift && section_drift
  want service_account && section_service_account
  want claude_accounts && section_claude_accounts
  want claude_account_version && section_claude_account_version
  want claude_account_snapshot && section_claude_account_snapshot
  want devhost_heartbeat && section_devhost_heartbeat
  want agent_notes && section_agent_notes
elif [ "$BACKEND" = "op" ]; then
  want remote_path && section_remote_path
  want agent_notes && section_agent_notes
  want kuma && section_kuma

  if [ "$LOCAL_ONLY" -eq 0 ] && want mini; then
    hdr "Recursing into the mini (make doctor, 120s timeout)"
    TIMEOUT_BIN="${TIMEOUT_BIN:-}"
    if [ -z "$TIMEOUT_BIN" ]; then
      command -v timeout >/dev/null 2>&1 && TIMEOUT_BIN="timeout"
    fi
    if [ -z "$TIMEOUT_BIN" ]; then
      command -v gtimeout >/dev/null 2>&1 && TIMEOUT_BIN="gtimeout"
    fi

    mini_rc=0
    mini_make="make $([ "$VERIFY" -eq 1 ] && echo verify || echo doctor)"
    # 300 s: the mini's doctor alone ran past the old 120 s cap while the factory was busy.
    MINI_DOCTOR_CAP=300
    if [ -n "$TIMEOUT_BIN" ]; then
      mini_out=$("$TIMEOUT_BIN" "$MINI_DOCTOR_CAP" ssh "$HOST" "cd ~/SourceRoot/dotfiles && $mini_make" 2>&1) || mini_rc=$?
    else
      info "mini doctor" "no 'timeout'/'gtimeout' on PATH — running unbounded"
      mini_out=$(ssh "$HOST" "cd ~/SourceRoot/dotfiles && $mini_make" 2>&1) || mini_rc=$?
    fi
    printf '%s\n' "$mini_out"

    if [ "$mini_rc" -eq 124 ]; then
      bad "mini doctor" "timed out after ${MINI_DOCTOR_CAP}s"
    elif [ "$mini_rc" -ne 0 ]; then
      bad "mini doctor" "exit $mini_rc — see output above"
    elif grep -q ' clean\.$' < <(printf '%s\n' "$mini_out" | tail -n 1); then
      ok "mini doctor" "clean"
    else
      warn "mini doctor" "$(printf '%s\n' "$mini_out" | tail -n 1 | sed 's/^ *//') — see output above"
    fi
  elif [ "$LOCAL_ONLY" -ne 0 ]; then
    info "mini doctor" "--local: not recursing into $HOST"
  fi
else
  want backend && warn "backend" "unrecognised secrets backend '${BACKEND:-<empty>}' in $BACKEND_FILE — mini/MacBook-only sections skipped"
fi

echo ""
# The last line is the verdict. "clean" means zero failures AND zero warnings; info lines are facts and never count.
# --json makes it one machine-readable line (what a heartbeat or a test reads); the exit code is 1 on a failure only, so
# `make verify` and the factory's Watch keep their meaning and a warning never turns a deploy red.
if [ "$JSON" -eq 1 ]; then
  printf '{"passed":%d,"failed":%d,"warnings":%d,"info":%d}\n' "$pass" "$fail" "$nwarn" "$infos"
elif [ "$fail" -eq 0 ] && [ "$nwarn" -eq 0 ]; then
  echo "  $pass passed, $infos info — clean."
elif [ "$fail" -eq 0 ]; then
  echo "  $pass passed, $nwarn warnings, $infos info."
else
  echo "  $pass passed, $fail FAILED, $nwarn warnings, $infos info."
fi
[ "$fail" -eq 0 ]
