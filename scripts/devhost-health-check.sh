#!/usr/bin/env bash
set +x
set -euo pipefail

# Wall-clock origin for HEARTBEAT_BUDGET: everything below (the load-time tailscale snapshot, the side
# monitors, the composite loop) counts against it.
script_start=$SECONDS

# devhost-health-check — remote-dev readiness HEARTBEAT for the Mac mini,
# reported to an Uptime Kuma push monitor (`MacMini Dev Host - Push`, group
# `Local`).
#
# Why push and not a probe: the Tailscale ACL grants `tag:homelab → tag:vps`
# but NOT `tag:homelab → tag:mac`, so the homelab Uptime Kuma physically
# cannot reach the mini. Rather than open an inbound grant just for monitoring
# (new attack surface, for a check that only ever reports on the mini itself),
# the mini pushes outbound over the already-granted `tag:mac → tag:homelab`
# tcp:443. Same pattern as MacMini Secret Seed - Push and the Hermes monitors.
#
# LIVENESS FIRST (issue 870): the very first push this script makes, once the dead-machine checks pass or fail
# (tailnet Running, sshd listening, herdr-core socket answering; ~15 s), goes to `MacMini Dev Host - Push` and means only
# "the mini is reachable and its core is alive". Everything slow follows and rides a second push (WARN text on that
# monitor, the component verdict on the optional detail monitor). See "Liveness first" below and docs/devhost-health.md.
#
# ONE composite monitor, not four (the slow components below still share ONE verdict): core/sshd/tailscaled all fail together
# when the mini sleeps or drops off the tailnet, so separate monitors would just
# be simultaneous pages saying the same thing. The failing component is named in
# the push `msg`, which is where the diagnosis belongs.
#
# `check_git_push` is the deliberate exception to that reasoning: it fails on
# its own schedule (a token expires while the host is perfectly healthy) rather
# than with the other three. It is folded in anyway because a second monitor
# wasn't worth it for one component. Revisit if it ever pages independently
# often enough to be noise.
#
# `check_dev_vhosts` (the clean https://<app>.$DEV_DOMAIN door — see
# scripts/caddy-tailnet.sh) is the same exception for the same reason: a
# reverted DNS module, an aging cert, or a drifted A record can each happen
# on a perfectly healthy dev host, independently of the core/sshd/tailscaled
# — but it is one component, not another whole monitor. It SKIPS (not fails)
# on a machine that never set DEV_DOMAIN — see its own comment.
#
# `make uk-sync` CAN create push monitors — settled by doing it on 2026-07-28,
# when it created a push monitor (id=205) against uptime-kuma:2 with
# uptime-kuma-api 1.2.1. Worth recording how this went wrong twice, because the
# failure mode was documentation rather than code: seven comments in
# homelab/uptime-kuma/monitors.yaml plus one in sync.py asserted the opposite,
# so a stale note got treated as a constraint and briefly "corrected" the
# accurate claim here into a false one. The token is fetchable too
# (api.get_monitor(id)["pushToken"]), so wiring a new monitor needs no browser.
# Read the call site, not the comment above it.
#
# Secrets freshness is not a composite component: a stale cache does not fail
# with the others, so it has its own monitor. It runs from this script instead
# of its old weekly LaunchAgent; see the side-monitor block at the bottom for
# why weekly was the wrong cadence.
#
# The composite has since grown past "the four that fail together": memory
# pressure, launchd restart counts, always-on service liveness, `claude auth`,
# the obsidian CLI, disk, and runaway processes are all in it. That is the same
# judgement check_git_push and check_dev_vhosts already record, applied
# repeatedly: each of them CAN fail while the other components are healthy, and
# for each of them a dedicated Kuma monitor was worth less than one more named
# component in the msg. The line that still holds is the one secrets
# freshness is on the far side of — a component that can be ABSENT on a
# perfectly good machine gets its own monitor, because folding it in would page
# "dev host DOWN" for a feature this host does not have.
#
# Fail-loud, never fail-silent: if the push URL can't be resolved we exit
# non-zero WITHOUT pushing, so Uptime Kuma's own missed-heartbeat fires. A
# monitor that silently stops reporting is worse than no monitor.
#
# bash 3.2 ONLY. launchd hands a user agent PATH=/usr/bin:/bin:/usr/sbin:/sbin
# unless the plist says otherwise; this one sets a PATH (for jobrun's bun) with the
# system dirs FIRST, so `/usr/bin/env bash` still resolves to Apple's /bin/bash 3.2, not Homebrew's 5.x, even though
# `make devhost-health-check` from an interactive shell gets 5.x. No mapfile,
# no ${var,,}, and no "${arr[@]}" on a possibly-empty array (3.2 calls that an
# unbound variable under `set -u`). New accumulators here are strings for
# exactly that reason.
#
# Usage: devhost-health-check.sh
#   DEVHOST_PUSH_URL       Uptime Kuma push URL; if unset, read from the
#                          chmod-600 DEVHOST_PUSH_URL_FILE below.

# LaunchAgents get a minimal PATH and no shell aliases — note `tailscale` is an
# alias to the app bundle in the interactive shell and would simply not exist
# here. Resolve every binary by absolute path.
# Tailscale CLI: resolved by lib/tailscale-cli.sh, NOT hardcoded. The mini moved
# to the open-source brew daemon on 2026-08-06 while the app-bundle path stayed
# on disk (the dormant macsys extension is kept for rollback) — so the old
# hardcoded path still answers here, from the stopped daemon, and this check
# would page "tailnet down" on a healthy host. See that lib's header.
# shellcheck source=lib/tailscale-cli.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/tailscale-cli.sh"
# Homebrew service plists: resolved by lib/brew-service.sh, NOT hardcoded.
# Homebrew 6 renamed homebrew.mxcl.<name> to sh.brew.<name>, and writes the new
# file (deleting the old) on the next `brew services start|restart` — so the two
# names coexist across these machines and a hardcoded path silently degrades
# check_boot_path from "the boot path is intact" to "there is no file, skip".
# shellcheck source=lib/brew-service.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/brew-service.sh"
# The herdr-core grader, shared with doctor.sh (checks core_up before it ever calls `hc`, which would
# auto-start a stray core).

export HC_BIN="${HC_BIN:-$HOME/.local/bin/hc}"
export LAUNCHCTL_BIN="${LAUNCHCTL_BIN:-/bin/launchctl}"
# shellcheck source=lib/core-health.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/core-health.sh"
# shellcheck source=recovery-check.sh
source "$(dirname "${BASH_SOURCE[0]}")/recovery-check.sh"
GIT_CRED_HELPER_BIN="${GIT_CRED_HELPER_BIN:-$HOME/.local/bin/git-credential-secrets-cache}"
ALF_BIN="${ALF_BIN:-/usr/libexec/ApplicationFirewall/socketfilterfw}"
CURL_BIN="${CURL_BIN:-/usr/bin/curl}"
CADDY_BIN="${CADDY_BIN:-/opt/homebrew/bin/caddy}"
DIG_BIN="${DIG_BIN:-/usr/bin/dig}"
OPENSSL_BIN="${OPENSSL_BIN:-/usr/bin/openssl}"
DATE_BIN="${DATE_BIN:-/bin/date}"
STAT_BIN="${STAT_BIN:-/usr/bin/stat}"
PYTHON_BIN="${PYTHON_BIN:-/usr/bin/python3}"
JQ_BIN="${JQ_BIN:-/usr/bin/jq}"
AWK_BIN="${AWK_BIN:-/usr/bin/awk}"
SED_BIN="${SED_BIN:-/usr/bin/sed}"
PS_BIN="${PS_BIN:-/bin/ps}"
DF_BIN="${DF_BIN:-/bin/df}"
LSOF_BIN="${LSOF_BIN:-/usr/sbin/lsof}"
SYSCTL_BIN="${SYSCTL_BIN:-/usr/sbin/sysctl}"
# The load reading alone, so a test can fake the load without faking what check_memory and the snapshot read.
LOAD_SYSCTL_BIN="${DEVHOST_LOAD_SYSCTL_BIN:-$SYSCTL_BIN}"
LAUNCHCTL_BIN="${LAUNCHCTL_BIN:-/bin/launchctl}"
CLAUDE_BIN="${CLAUDE_BIN:-$HOME/.local/bin/claude}"
# The fallback credential path claude-auth.zsh uses. Needed here so the auth
# check can see which of the two credentials is actually holding the host up.
SECRETS_RUN_BIN="${SECRETS_RUN_BIN:-$HOME/.local/bin/secrets-run}"
OBSIDIAN_BIN="${OBSIDIAN_BIN:-/usr/local/bin/obsidian}"
PLISTBUDDY_BIN="${PLISTBUDDY_BIN:-/usr/libexec/PlistBuddy}"
DOCKER_SOCK="${DOCKER_SOCK:-/var/run/docker.sock}"
# The mini runs no Docker VM; colima/docker-ondemand.py answers for it (`check` reads its state without connecting).
DOCKER_ONDEMAND="${DOCKER_ONDEMAND:-$HOME/SourceRoot/dotfiles/colima/docker-ondemand.py}"
DOCKER_ONDEMAND_PLIST="${DOCKER_ONDEMAND_PLIST:-$HOME/Library/LaunchAgents/com.jkrumm.docker-ondemand.plist}"
DOCKER_PUBLIC_SOCK="${DOCKER_PUBLIC_SOCK:-$HOME/.colima/default/docker.sock}"
DOCKER_FRONT_SOCK="${DOCKER_FRONT_SOCK:-$HOME/.colima/docker-front.sock}"
# Host half of the default VM's resolver (colima/vm-dns.sh): `check` resolves a name inside the VM.
COLIMA_VM_DNS="${COLIMA_VM_DNS:-$HOME/SourceRoot/dotfiles/colima/vm-dns.sh}"
# The mounts colima/mounts.mini.txt names (applied by a VM start only) and the check that compares them with the running VM.
COLIMA_MOUNTS_LIST="${COLIMA_MOUNTS_LIST:-$HOME/SourceRoot/dotfiles/colima/mounts.mini.txt}"
COLIMA_MOUNTS_CHECK="${COLIMA_MOUNTS_CHECK:-$HOME/SourceRoot/dotfiles/colima/mounts-check.sh}"
CADDY_ADMIN_URL="${CADDY_ADMIN_URL:-http://127.0.0.1:2019}"
HERMES_PORT="${HERMES_PORT:-8642}"
GIT_BIN="${GIT_BIN:-/usr/bin/git}"
KUMA_DOOR_URL="${KUMA_DOOR_URL:-http://127.0.0.1:8795}"
RESEARCH_CHROME_URL="${RESEARCH_CHROME_URL:-http://127.0.0.1:9222}"
RESEARCH_CHROME_PLIST="${RESEARCH_CHROME_PLIST:-$HOME/Library/LaunchAgents/com.jkrumm.research-chrome.plist}"

# Thresholds, every one overridable so a check can be driven to its failing
# side on a healthy machine — otherwise the only way to test the alarm is to
# break the host.
MEM_SWAP_PCT_MAX="${DEVHOST_MEM_SWAP_PCT_MAX:-25}"
# Swap in use only FAILs past this share of RAM; between MAX and FAIL it is a WARN. Swap does not
# drain when its cause goes away (2026-11-07: 9 GiB = 28 % stayed parked for hours after the
# fseventsd leak was killed and held the monitor DOWN with pressure normal and 0 swapouts).
MEM_SWAP_PCT_FAIL="${DEVHOST_MEM_SWAP_PCT_FAIL:-75}"
# shellcheck disable=SC2034  # read by fseventsd_leak_note() in lib/fseventsd-mem.sh
FSEVENTSD_MAX_MB="${DEVHOST_FSEVENTSD_MAX_MB:-10240}"
TOP_BIN="${TOP_BIN:-/usr/bin/top}"
PGREP_BIN="${PGREP_BIN:-/usr/bin/pgrep}"
# Swapout RATE that pages: cumulative swapout pages -> MiB in the ~300 s window.
# 2 GiB, because the 2026-09-27 storm ran 19-107 GiB per window against 0-0.9
# GiB idle — an order of magnitude of daylight on either side. The caller for
# the delta logic and why it is a rate is scripts/lib/swapout-rate.sh.
# shellcheck disable=SC2034  # read by check_swapouts() in lib/swapout-rate.sh
SWAPOUT_MB_PER_300S_MAX="${DEVHOST_SWAPOUT_MB_PER_300S_MAX:-2048}"
DISK_USED_PCT_MAX="${DEVHOST_DISK_USED_PCT_MAX:-93}"
DISK_FREE_GB_MIN="${DEVHOST_DISK_FREE_GB_MIN:-20}"
# 30d, not the cert check's 21d, and the asymmetry is the point: an expired
# wildcard cert is fixable over the tailnet, an expired NODE KEY takes the
# tailnet itself away and needs a human at the machine. Lead time has to be
# longer for the failure you cannot fix remotely.
TS_KEY_EXPIRY_DAYS_MIN="${DEVHOST_TS_KEY_EXPIRY_DAYS_MIN:-30}"
RUNAWAY_CPU_MINUTES="${DEVHOST_RUNAWAY_CPU_MINUTES:-600}"
RUNAWAY_CPU_PCT_MIN="${DEVHOST_RUNAWAY_CPU_PCT_MIN:-50}"
SECRETS_FRESHNESS_MAX_AGE_DAYS="${SECRETS_FRESHNESS_MAX_AGE_DAYS:-8}"
# A panic report is written once and stays on disk forever, so the alertable
# fact is an AGE, not its existence — see check_kernel_panics. Three days is
# long enough to survive a weekend, short enough that the msg still names the
# event when someone reads the log.
PANIC_MAX_AGE_DAYS="${DEVHOST_PANIC_MAX_AGE_DAYS:-3}"
# Overridable so the check can be driven to its failing side on a healthy
# machine (point it at a fixture dir), the same reason every threshold above is
# overridable — the only other way to test the alarm is to panic the host.
DIAGNOSTIC_REPORTS_DIR="${DEVHOST_DIAGNOSTIC_REPORTS_DIR:-/Library/Logs/DiagnosticReports}"
# Max quota is reported, never graded — except a WARN (never FAIL) when the
# 5-hour window is nearly spent, which is the one reading that changes what an
# agent should do next.
QUOTA_5H_WARN_PCT="${DEVHOST_QUOTA_5H_WARN_PCT:-90}"
CLAUDE_ACCOUNT_BIN="${DEVHOST_CLAUDE_ACCOUNT_BIN:-$HOME/.local/bin/claude-account}"
AGW_BIN="${DEVHOST_AGW_BIN:-$HOME/.local/bin/agw}"
# shellcheck disable=SC2034  # read by claude_login_expiry() in lib/claude-auth-check.sh
CLAUDE_ACCOUNTS_REGISTRY="${DEVHOST_CLAUDE_ACCOUNTS_REGISTRY:-$HOME/SourceRoot/dotfiles/config/claude-accounts.json}"
SECRETS_CACHE_FILE="${SECRETS_CACHE_FILE:-$HOME/SourceRoot/dotfiles-private/cache/secrets.enc.json}"
# Restart detection is a DELTA, so it needs somewhere to remember the last
# reading. ~/.local/state, not /tmp: /tmp is world-writable and this file
# decides whether a page fires.
STATE_DIR="${DEVHOST_HEALTH_STATE_DIR:-$HOME/.local/state/devhost-health}"

# --- Bounded runs ------------------------------------------------------------
# One hung tool must fail only its own component. 2026-11-06 `obsidian version`
# hung ~28 h in here; launchd never starts a second instance of a running job, so
# the single pusher behind three Kuma monitors froze and all three went DOWN.
COMPONENT_TIMEOUT="${DEVHOST_COMPONENT_TIMEOUT:-40}"
# check_claude_auth cold-starts the claude binary once per account plus the expiry helper. Under sustained
# host load (swap parked, load average 30) that chain outran 40 s: 56 timeouts on 2026-11-10/11, nine in a row
# at 19:07-19:43Z paged the composite DOWN while every probe was healthy when run by hand. It gets its own,
# wider bound; the heartbeat budget below still caps the whole run.
CLAUDE_AUTH_TIMEOUT="${DEVHOST_CLAUDE_AUTH_TIMEOUT:-100}"
# A component that took at least this long is logged to stderr (the local log), so the next slow one is
# attributable without a repro.
SLOW_COMPONENT_LOG="${DEVHOST_SLOW_COMPONENT_LOG:-15}"
# Seconds from SCRIPT START (snapshot + side monitors + composite loop). Past it the remaining
# components are not run (each is a WARN line, never a page), so the composite push is always reached.
HEARTBEAT_BUDGET="${DEVHOST_HEARTBEAT_BUDGET:-200}"
SIDE_MONITOR_TIMEOUT="${DEVHOST_SIDE_MONITOR_TIMEOUT:-20}"
# Daily drift sweep (scripts/drift-check.sh), a side job AFTER the composite push. Worst case inside
# jobrun's 270 s: the composite push is reached by <= 200 s (budget, measured from script start, so the
# snapshot and side monitors are inside it) + one 3 s kill grace + a 15 s push + at most one 2 s + 10 s
# push retry per run (~230 s). Drift only starts when SECONDS is <= DRIFT_START_LIMIT (200), checked
# after those pushes, and is capped at 60 s (+ grace), so the whole run ends by ~263 s at worst.
DRIFT_TIMEOUT="${DEVHOST_DRIFT_TIMEOUT:-60}"
DRIFT_START_LIMIT=200
DRIFT_CHECK_BIN="${DEVHOST_DRIFT_CHECK_BIN:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/drift-check.sh}"

# --- Transient tolerance -----------------------------------------------------
# WHY THIS EXISTS. The first real power-cut test (2026-08-01) produced a DOWN
# page that was pure noise: the host booted at 08:53:20, this agent ran at
# 08:54:24, and agent-gateway + linewatch-collector did not come up until 08:56:08 —
# ~2m48s after boot, both at the same second, i.e. a deferred launchd bootstrap
# pass rather than a fault. Everything was healthy by the next run. With
# `maxretries 1` on the Kuma side (retry_interval 600 s: one failed push is retried
# once, so two failed pushes in a row page), a boot-time stall that outlasted a run or two
# would still be a DOWN alert on EVERY reboot.
#
# A monitor that cries wolf after every power blip does not make you better
# informed, it trains you to ignore it — and then the one real outage looks like
# the twelve fake ones. So: report, do not hide.
#
# THE DISTINCTION THAT MATTERS is LEVEL-triggered vs EDGE-triggered, not
# liveness vs state — that was the first cut and it was wrong twice over.
#
# A consecutive-failure counter only works for a LEVEL-triggered check, where the
# condition keeps being true while it is broken. An EDGE-triggered check fires
# once on a transition and clears itself on the next run, so it can never reach a
# streak of 3 — a threshold does not delay it, it silences it PERMANENTLY.
# check_launchd_restarts is exactly that: a delta against a state file, true for
# one run per restart. It must stay immediate.
#
# Everything else is level-triggered and gets the streak, including the state
# checks. Delaying a cert-expiry or disk-full page by ~15 minutes costs nothing
# real (a 21-day cert warning does not care), while flap tolerance is worth a
# lot — a dig that fails once should not page. The first cut kept state checks
# immediate and still paged on every reboot anyway, via cascade:
# check_dev_vhosts needs the tailnet IP, so it fails whenever tailscaled is
# merely slow.
#
# WHAT THIS DOES NOT RELAX: if the host is gone, no push lands at all and Kuma's
# own missed-heartbeat fires on its own schedule, untouched by anything here.
# Time-to-DOWN for "the machine died" is unchanged; only in-band component
# failures on a machine that is still talking get slack.
BOOT_GRACE_SECONDS="${DEVHOST_BOOT_GRACE_SECONDS:-300}"
TRANSIENT_FAILS_BEFORE_ALERT="${DEVHOST_TRANSIENT_FAILS:-3}"
IMMEDIATE_COMPONENTS="check_launchd_restarts"
# A component that times out on a host over this load per CPU is slow, not proven broken: it needs the liveness
# phase's longer timeout streak. Same ceiling as HOST_LOAD_PER_CPU in lib/jobs-grade.ts.
LOAD_PER_CPU_MAX=2
# Show "host rebooted" for two check intervals, so a reboot is visible in the
# heartbeat text rather than only as a gap someone has to notice.
REBOOT_NOTE_SECONDS="${DEVHOST_REBOOT_NOTE_SECONDS:-600}"

# Seconds since boot. Returns a LARGE number when kern.boottime cannot be
# parsed — failing toward "no grace, alert normally" rather than toward a
# permanent grace window that would silence this script forever.
#
# ANCHOR THE PATTERN. kern.boottime prints
#     { sec = 1785567200, usec = 570831 } Sat Aug  1 08:53:20 2026
# and a leading `.*sec = ` is GREEDY, so it matches the SECOND occurrence and
# captures **usec**. That yielded uptime ≈ 1.78e9 on a host up 12 minutes, which
# silently disables every grace window below while every test still passes —
# caught here only because the reboot note failed to appear. Anchor at `^{`.
#
# The plausibility check is the backstop for the next variant of that bug: any
# reading that is negative, or implies a boot before 2020, is treated as a parse
# failure rather than trusted. A wrong-but-huge number is the dangerous
# direction, because it looks like a healthy long-running host.
host_uptime_seconds() {
  local boot now up
  # Test hook (scripts/devhost-heartbeat.test.sh): a fixed uptime, so the reboot paths run without a reboot.
  case "${DEVHOST_TEST_UPTIME_S:-}" in ''|*[!0-9]*) ;; *) echo "$DEVHOST_TEST_UPTIME_S"; return 0 ;; esac
  boot=$(/usr/sbin/sysctl -n kern.boottime 2>/dev/null | sed -n 's/^{ *sec *= *\([0-9][0-9]*\).*/\1/p')
  case "${boot:-}" in ''|*[!0-9]*) echo 999999; return 0 ;; esac
  if (( boot < 1600000000 )); then echo 999999; return 0; fi
  now=$(date +%s)
  up=$(( now - boot ))
  if (( up < 0 )); then echo 999999; return 0; fi
  echo "$up"
}

# Same env var name scripts/caddy-tailnet.sh reads — one machine-local file,
# one name, so there is exactly one place to look when either disagrees with
# the other about whether the clean dev-vhost door is configured.
CADDY_TAILNET_CONF="${CADDY_TAILNET_CONF:-$HOME/.config/caddy-tailnet.conf}"
CADDY_TAILNET_INCLUDE="${CADDY_TAILNET_INCLUDE:-/opt/homebrew/etc/Caddyfile.d/tailnet.caddy}"

# The push token is low-sensitivity (it can only spoof a heartbeat) but still
# lives in a chmod-600 file rather than 1Password on purpose: monitoring must not
# depend on the secrets cache being seeded, or a stale cache would take the
# monitor down with it. Resolution + push live in the shared lib.
# shellcheck source=lib/kuma-push.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/kuma-push.sh"

PUSH_URL_FILE="${DEVHOST_PUSH_URL_FILE:-$HOME/.config/uptime-kuma/devhost-push-url}"
push_url=$(kuma_resolve_push_url "${DEVHOST_PUSH_URL:-}" "$PUSH_URL_FILE") || exit 1

push() { kuma_push "$push_url" "$1" "$2"; }

/bin/mkdir -p "$STATE_DIR" 2>/dev/null || true

# Rolling snapshot, panic headline, one push per panic. Only started while SECONDS is under this (the liveness phase
# is ~15 s); jobrun's 270 s deadline and HEARTBEAT_BUDGET below still bound the whole run.
SNAPSHOT_START_LIMIT="${DEVHOST_SNAPSHOT_START_LIMIT:-100}"
# shellcheck source=lib/devhost-forensics.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/devhost-forensics.sh"

# run_bounded <secs> <cmd...> — run a command (a function of this script is fine)
# with its stdout captured and a deadline. The command gets its OWN process group
# (`set -m`), so on timeout the whole tree dies: TERM, a short grace, then KILL to
# the group (`kill -- -<pgid>`, never a pattern kill). Exit 124 + a one-line msg on
# timeout; otherwise the captured output and the command's own exit code (0 / 2
# semantics unchanged). Polled from the parent: no watchdog process to outlive it.
# bash 3.2: no `wait -n`, no fractional $SECONDS, so the poll is a sleep: 0.02, 0.05, 0.1, then 0.2 s — a command that
# finishes at once (nearly all of them) costs milliseconds, not a fixed 0.2 s each.
run_bounded() {
  local secs="$1" name pid out start rc=0 i nap=0.02
  shift
  name="$1"
  out=$(/usr/bin/mktemp "$STATE_DIR/bounded.XXXXXX") || { echo "$name: cannot create a capture file in $STATE_DIR"; return 1; }
  # The group silences the launch step: the shell's own "child setpgid" race message. The command's stderr still reaches the caller (fd 3).
  set -m
  { "$@" >"$out" 2>&3 3>&- & } 3>&2 2>/dev/null
  pid=$!
  set +m
  start=$SECONDS
  while kill -0 "$pid" 2>/dev/null; do
    if (( SECONDS - start >= secs )); then
      kill -TERM -- "-$pid" 2>/dev/null || true
      i=0
      while (( i < 15 )) && kill -0 "$pid" 2>/dev/null; do
        /bin/sleep 0.2
        i=$(( i + 1 ))
      done
      kill -KILL -- "-$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
      rm -f "$out"
      echo "$name timed out after ${secs}s (hung tool; killed)"
      return 124
    fi
    /bin/sleep "$nap"
    case "$nap" in 0.02) nap=0.05 ;; 0.05) nap=0.1 ;; *) nap=0.2 ;; esac
  done
  wait "$pid" 2>/dev/null || rc=$?
  cat "$out"
  rm -f "$out"
  return "$rc"
}

# --- Shared helpers -----------------------------------------------------------

# `tailscale status --json` is wanted by three checks (backend state + key
# expiry here, the node IP in check_dev_vhosts, the node IP again to reach
# Hermes). It is read ONCE, EAGERLY, at load time — see the assignment below the
# function — so all three read the same snapshot and cannot disagree with each
# other inside a single run.
#
# EAGER, not lazy-with-a-cache, and that is the whole point: every check runs
# inside `detail=$("$component")`, i.e. a SUBSHELL, so a cache variable assigned
# on first use is assigned in a child and discarded when it exits. A lazy cache
# here is not a slow cache, it is no cache at all — it looked like one for long
# enough to grow a comment claiming a consistency property it never delivered.
# Nothing is lost by being eager: check_tailscale runs unconditionally, so the
# snapshot is always needed.
#
# Emits one line: <BackendState>|<tailnet IPv4>|<days until KeyExpiry>
# The third field is EMPTY when the node key does not expire — the state WP1
# leaves this machine in — and "?" when it is present but unparseable.
_ts_snapshot() {
  local json
  json=$(ts_run status --json 2>/dev/null) || true
  [[ -n "$json" ]] || return 1
  "$PYTHON_BIN" -c '
import datetime, json, sys
d = json.load(sys.stdin)
me = d.get("Self") or {}
days = ""
ke = me.get("KeyExpiry")
if ke:
    days = "?"
    try:
        # RFC3339. Trim sub-second digits (tailscale can emit nanoseconds,
        # which fromisoformat rejects before 3.11) and normalise the Z.
        head, _, tail = ke.partition(".")
        if tail:
            ke = head + "+00:00"
        else:
            ke = ke.replace("Z", "+00:00")
        delta = datetime.datetime.fromisoformat(ke) - datetime.datetime.now(datetime.timezone.utc)
        days = str(delta.days)
    except ValueError:
        pass
print("%s|%s|%s" % (d.get("BackendState", ""), (me.get("TailscaleIPs") or [""])[0], days))
' <<<"$json" 2>/dev/null || return 1
}

# The one call. `|| _TS_SELF=""` because `set -e` would abort the whole run on an
# unreachable tailscaled — which is a condition check_tailscale exists to REPORT,
# not a reason to stop reporting.
# Bounded like every component: a hung tailscale CLI must not stall the script before the
# first push (a timeout is rc 124, so the snapshot stays empty and check_tailscale says so).
# Liveness comes first (see "Liveness" below), so the snapshot gets the SHORT liveness bound, not 40 s: under swap
# thrash a slow `tailscale status` must delay nothing. A timeout (rc 124) is remembered, because "tailscale did not
# answer in 5 s" is a slow host, not a dead tailnet; the slow phase retakes the snapshot with the full bound.
LIVENESS_STEP_TIMEOUT="${DEVHOST_LIVENESS_STEP_TIMEOUT:-5}"
_TS_SNAPSHOT_RC=0
_TS_SELF=$(run_bounded "$LIVENESS_STEP_TIMEOUT" _ts_snapshot) || { _TS_SNAPSHOT_RC=$?; _TS_SELF=""; }

tailscale_self() {
  [[ -n "$_TS_SELF" ]] || return 1
  printf '%s' "$_TS_SELF"
}

tailnet_ip() {
  local out ip
  out=$(tailscale_self) || return 1
  ip=${out#*|}; ip=${ip%%|*}
  [[ -n "$ip" ]] || return 1
  printf '%s' "$ip"
}

# `ps -o time=` / `-o etime=` in [[dd-]hh:]mm:ss[.ff] → whole seconds.
hms_to_seconds() {
  local t="$1" days=0 s=0 part old_ifs
  case "$t" in *-*) days=${t%%-*}; t=${t#*-} ;; esac
  t=${t%%.*}
  old_ifs="$IFS"; IFS=:
  # Deliberately unquoted: IFS=: is doing the splitting. The input is digits
  # and colons only, so there is nothing for a glob to match.
  # shellcheck disable=SC2086
  for part in $t; do s=$(( s * 60 + 10#$part )); done
  IFS="$old_ifs"
  # 10#$days for the same reason as $part above, and it is NOT redundant: `ps`
  # zero-pads the day field, so a process up 8 or 9 days yields "08"/"09", which
  # bash reads as octal and rejects — "value too great for base". Days 1-7 and
  # 10+ parse fine, which is why this survived: it is only wrong for two days
  # out of every ten, and it takes out the runaway check on exactly those days.
  echo $(( s + 10#$days * 86400 ))
}

http_code() {
  "$CURL_BIN" -s -o /dev/null -w '%{http_code}' --max-time "${2:-4}" "$1" 2>/dev/null || true
}

# --- Components -------------------------------------------------------------
# Each returns 0 and echoes a short OK detail, or returns 1 and echoes why.

check_tailscale() {
  local out state days
  out=$(tailscale_self) || out=""
  state=${out%%|*}
  days=${out##*|}
  [[ "$state" == "Running" ]] || { echo "tailscaled not Running (state=${state:-unreachable})"; return 1; }

  # THE CONTESTED-STACK CHECK. Nothing else here can see this failure, and it is
  # the worst-shaped one on this host. On 2026-08-06's first post-migration
  # reboot macOS relaunched the old macsys app as the container for its still
  # activated system extension, and two Tailscale stacks fought over the tunnel.
  # Every signal above stayed GREEN — BackendState Running, correct IP and tags,
  # 29 peers, `tailscale ping` 25ms — while sshd, caddy and even ICMP were
  # silently dropped. Only `tailscale serve` kept answering, because it
  # terminates inside tailscaled and never touches the host network stack.
  #
  # So this asserts the CAUSE, not the symptom. Probing a host port is the
  # obvious alternative and is strictly worse: this heartbeat runs ON the mini,
  # so it reaches every one of those ports over loopback and sees nothing wrong.
  if [[ "$TAILSCALE_BIN" == "/opt/homebrew/bin/tailscale" ]] \
     && /usr/bin/pgrep -x Tailscale >/dev/null 2>&1; then
    echo "the macsys Tailscale app is RUNNING alongside the brew daemon — two stacks contesting the tunnel; sshd/caddy/ICMP over the tailnet are being dropped right now even though everything else looks healthy (fix: quit it, move /Applications/Tailscale.app aside — docs/remote-dev.md §8)"
    return 1
  fi

  # Node-key expiry, which BackendState cannot see: it flips to a non-Running
  # state only AFTER the key expires, i.e. after the machine has already
  # dropped off the tailnet and taken ssh, every dev door and this very
  # push with it. There is no remote fix at that point — reauth is a browser on
  # the machine. So the useful assertion is days of lead time, not liveness.
  #
  # An EMPTY days field means the key does not expire (WP1 turns that on for
  # this node) and is SKIPPED, silently and permanently. That is the correct
  # steady state, not a degraded one — a check that nagged about a disabled
  # expiry would be pure noise on the machine it was written for.
  if [[ -z "$days" ]]; then
    echo "tailnet up (key expiry disabled)"
    return 0
  fi
  if [[ "$days" == "?" ]]; then
    # Surfaced rather than failed: an unreadable timestamp is a tailscale
    # output change, not an outage, and it is visible in the msg every run.
    echo "tailnet up (key expiry unreadable)"
    return 0
  fi
  (( days > TS_KEY_EXPIRY_DAYS_MIN )) \
    || { echo "tailnet node key expires in ${days}d (< ${TS_KEY_EXPIRY_DAYS_MIN}d) — reauth needs a browser ON the mini, so this is not remotely fixable once it lapses"; return 1; }
  echo "tailnet up (key ${days}d)"
}

# --- Peer node keys (check_tailnet_keys) ------------------------------------
# check_tailscale grades the MINI's own node key. Each phone and laptop has a key of its own: when one lapses, that
# device drops off the tailnet and nothing on the mini sees it coming, and the owner's route to the mini can go with it.
# So every peer that has a key end (iOS, macOS, android; online or not) is graded here. It never fails: a WARN in the
# msg at TS_KEY_EXPIRY_DAYS_MIN days or fewer, and one renewal Errand per device and end date (${ASK_HUMAN_BIN} --no-push:
# it reaches the factory and opens no dialog on the MacBook). A renewed key has a later end date, so it is silent.
# Labels name the OS and a number, never the device: the hashed peer id is the only thing that tells peers apart.
ASK_HUMAN_BIN="${DEVHOST_ASK_HUMAN_BIN:-${HOME}/.local/bin/ask-human}"
TAILNET_KEY_ASK_TIMEOUT="${DEVHOST_TAILNET_KEY_ASK_TIMEOUT:-15}"
# A refused or hung ask is tried again after this long, not on every five-minute run.
TAILNET_KEY_RETRY_SECONDS=3600

# One line per peer that has a key end: <OS>|<n among its OS>|<days left, or ?>|<end date, or ?>|<8 hex of sha256 of its id>.
# rc 1 when the status cannot be read; check_tailnet_keys names that state.
_tailnet_peer_keys() {
  local json
  json=$(ts_run status --json) || return 1
  [[ -n "$json" ]] || return 1
  "$PYTHON_BIN" -c '
import datetime, hashlib, json, sys
d = json.load(sys.stdin)
now = datetime.datetime.now(datetime.timezone.utc)
peers = d.get("Peer") or {}
counts = {}
for pkey, p in sorted(peers.items(), key=lambda kv: str((kv[1] or {}).get("ID") or kv[0])):
    p = p or {}
    os_name = p.get("OS") or ""
    ke = p.get("KeyExpiry")
    if os_name not in ("iOS", "macOS", "android") or not ke:
        continue
    counts[os_name] = counts.get(os_name, 0) + 1
    short = hashlib.sha256(str(p.get("ID") or pkey).encode()).hexdigest()[:8]
    days, end = "?", "?"
    try:
        # The parse _ts_snapshot uses: sub-second digits trimmed, the Z normalised.
        head, _, tail = str(ke).partition(".")
        ke = head + "+00:00" if tail else str(ke).replace("Z", "+00:00")
        when = datetime.datetime.fromisoformat(ke)
        days = str((when - now).days)
        end = when.strftime("%Y-%m-%d")
    except Exception:
        pass
    print("%s|%d|%s|%s|%s" % (os_name, counts[os_name], days, end, short))
' <<<"$json" || return 1
}

# True when an Errand was already raised for this device and end date.
tailnet_key_asked() { [[ -f "${STATE_DIR}/tailnet-key-asked" ]] && /usr/bin/grep -qxF "$1" "${STATE_DIR}/tailnet-key-asked"; }

# Raises the renewal Errand once per device and end date and echoes the words the msg carries. rc 1 when the ask did not
# answer, so the caller asks no more peers in this run (each hung ask costs its bound; the component has one).
tailnet_key_errand() {
  local key="$1" os="$2" n="$3" days="$4" noun expires marker mtime rc=0
  if tailnet_key_asked "$key"; then
    return 0   # asked for this device and end date already: a Done without a renewal asks nothing more
  fi
  marker="${STATE_DIR}/tailnet-key-ask-failed-$key"
  if [[ -f "$marker" ]]; then
    mtime=$(stat -f %m "$marker" 2>/dev/null || echo 0)
    if (( $(date +%s) - mtime < TAILNET_KEY_RETRY_SECONDS )); then
      echo " (renewal Errand not raised: ask-human failed, retry in an hour)"
      return 0
    fi
  fi
  case "$os" in iOS) noun=iPhone ;; macOS) noun=Mac ;; *) noun=Android ;; esac
  expires=$days
  (( expires >= 1 )) || expires=1
  # </dev/null: the caller is inside a while-read over the peer rows, and ask-human must not eat them.
  run_bounded "$TAILNET_KEY_ASK_TIMEOUT" "$ASK_HUMAN_BIN" ask "Renew the network key of the $noun ($os $n): Tailscale app, sign in again" \
    --need hands --no-push --key "$key" --expires "${expires}d" >/dev/null </dev/null || rc=$?
  if (( rc == 0 )); then
    printf '%s\n' "$key" >> "${STATE_DIR}/tailnet-key-asked" 2>/dev/null || true
    rm -f "$marker" 2>/dev/null || true
    echo " (renewal Errand raised)"
    return 0
  fi
  : > "$marker" 2>/dev/null || true
  echo " (renewal Errand not raised: ask-human failed, retry in an hour)"
  return 1
}

# Grade: 0 silent, or a named unreadable state; 2 WARN (named in the msg); never 1.
check_tailnet_keys() {
  local os n days end short label text note key warns="" unreadable="" out rows ask_failed=0
  rows=$(_tailnet_peer_keys) || { echo "tailnet peer key expiry not read (tailscale status did not answer)"; return 0; }
  while IFS='|' read -r os n days end short; do
    [[ -n "$os" ]] || continue
    label="${os} ${n}"
    if [[ "$days" == "?" ]]; then
      unreadable="${unreadable:+${unreadable}; }$label key expiry unreadable"
      continue
    fi
    if (( days > TS_KEY_EXPIRY_DAYS_MIN )); then continue; fi
    if (( days < 0 )); then text="$label key has expired"; else text="$label key ends in ${days}d"; fi
    key="tailnet-key-$short-$end"
    if (( ask_failed )) && ! tailnet_key_asked "$key"; then
      note=" (renewal Errand waits for the next run: an earlier ask did not answer)"
    else
      note=$(tailnet_key_errand "$key" "$os" "$n" "$days") || ask_failed=1
    fi
    warns="${warns:+${warns}; }$text$note"
  done <<<"$rows"
  out="$warns"
  if [[ -n "$unreadable" ]]; then out="${out:+${out}; }$unreadable"; fi
  if [[ -n "$out" ]]; then echo "$out"; fi
  if [[ -n "$warns" ]]; then return 2; fi
  return 0
}

check_sshd() {
  # Inbound auth is always the *connecting* machine's key — the mini has no
  # key for itself and cannot ssh to itself — so liveness here is "is something
  # listening on 22", not "can I authenticate". Note sshd is socket-activated:
  # `launchctl print` reports "not running" while idle, which is NOT a fault, so
  # the listening socket is the only honest signal.
  #
  # Capture first, match second. Piping into `grep -q` makes grep exit on the
  # first hit, netstat die of SIGPIPE, and `set -o pipefail` report the whole
  # pipeline as failed — a permanent false "sshd down" on a healthy machine.
  local netstat_out
  netstat_out=$(/usr/sbin/netstat -an 2>/dev/null) || true
  /usr/bin/grep -qE '\.22[[:space:]]+.*LISTEN' <<<"$netstat_out" \
    || { echo "sshd not listening on 22"; return 1; }
  echo "sshd listening"
}

# The herdr-core (`hc`) — the multiplexer every agent runs in.
# FAIL when core_up is false (nothing answers, or the core that answers was not started by launchd = stray) or
# `hc server status` does not answer; WARN (rc 2) when the core or a holder is not attributed to Herdr Core.app
# or the other machine runs a different version. The peer version is
# cached 30 min in STATE_DIR so a 300 s heartbeat does not ssh to a laptop every run.
#
# Recovery sub-check (issue 1126): only in the first 45 minutes after a boot, read-only, one bounded `terminal.list`
# (scripts/recovery-check.sh): "recovery: 25 resumable, 10 running claude, 12 waiting, 3 skipped" is appended to the core
# line and to the snapshot log. WARN (rc 2, never a FAIL) when fewer run claude than are resumable, from 10 minutes after
# the tailnet came up. DEVHOST_RECOVERY=0 turns it off. Nothing here runs when the core check itself FAILs.
check_core() {
  local out rc=0 rec rrc=0 ts_running=0
  out=$(CORE_PEER_CACHE_FILE="$STATE_DIR/core-peer-version" core_health_check) || rc=$?
  if (( rc != 1 )); then
    [[ "${_TS_SELF%%|*}" != "Running" ]] || ts_running=1
    rec=$(recovery_heartbeat "$uptime_s" "$STATE_DIR/tailnet-up-at" "$ts_running") || rrc=$?
    [[ -z "$rec" ]] || out="$out; $rec"
    if (( rc == 0 && rrc == 2 )); then rc=2; fi
  fi
  echo "$out"
  return "$rc"
}

check_agents_md_flag() {
  # Repos carry AGENTS.md only (no @AGENTS.md shim since setup round 4), and
  # Claude Code reads it only while the cached GrowthBook flag
  # tengu_agents_md_mod is true in ~/.claude.json (measured 2026-10-10 on
  # 2.1.296: a cold config dir loads no AGENTS.md). If the flag flips, every
  # repo silently loses its instructions — WARN, it is not a host outage.
  local v
  v=$(/usr/bin/python3 -c 'import json,os; print(json.load(open(os.path.expanduser("~/.claude.json"))).get("cachedGrowthBookFeatures",{}).get("tengu_agents_md_mod"))' 2>/dev/null) || true
  [[ "$v" == "True" ]] \
    || { echo "tengu_agents_md_mod=$v: Claude Code may not load AGENTS.md (docs/agents-md.md)"; return 2; }
  echo "AGENTS.md flag on"
}

check_boot_path() {
  # The colima plist gap, made impossible to repeat. On 2026-08-29 both
  # plists were observed missing from disk while launchd kept running the jobs
  # from its cached definition — every liveness probe stayed green, and the
  # next power cut would have brought the VM and every agent terminal up dead, with
  # nothing paging. `launchctl print` does NOT re-read the file, so a loaded
  # job with no plist behind it is indistinguishable from a healthy one until
  # the machine reboots.
  #
  # The assertable fact, per KeepAlive job in LAUNCHD_KEEPALIVE: the plist file
  # EXISTS, and launchd's own `path =` line points at THAT file — not at a
  # stale/duplicate location. This catches three distinct failures:
  #   1. plist deleted (the observed gap; launchd keeps the cached job)
  #   2. plist deleted AND job unloaded (nothing restarts it at boot)
  #   3. launchd running the job from a different path than the file this repo
  #      converges — e.g. a regenerated copy, so edits to ours do nothing
  #      until the next boot (the kickstart-vs-bootout trap, as a path).
  #
  # A job that is neither loaded nor on disk means the feature was never
  # installed here — but every label in LAUNCHD_KEEPALIVE is one THIS script's
  # other components already depend on (colima/agent-workflows/hermes are
  # probed for liveness elsewhere), so absent here is a genuine failure, not a
  # skip.
  local uid label plist want missing="" mismatched="" stale="" path program
  uid=$(/usr/bin/id -u)
  while IFS='|' read -r label plist want; do
    [[ -n "$label" ]] || continue
    if [[ ! -f "$plist" ]]; then
      missing="${missing:+$missing, }${label##*.}"
      # A label that is not even loaded alongside its missing file is the
      # quieter failure — say so, so the fix differs by state.
      "$LAUNCHCTL_BIN" print "gui/$uid/$label" >/dev/null 2>&1 \
        || missing="${missing}(not loaded)"
      continue
    fi
    # shellcheck disable=SC2016  # $2 is an awk field, not a shell expansion
    path=$("$LAUNCHCTL_BIN" print "gui/$uid/$label" 2>/dev/null \
      | "$AWK_BIN" -F' = ' '/^[[:space:]]*path = /{ print $2; exit }') || path=""
    if [[ -z "$path" ]]; then
      missing="${missing:+$missing, }${label##*.}(not loaded)"
    elif [[ "$path" != "$plist" ]]; then
      mismatched="${mismatched:+$mismatched, }${label##*.} runs from $path"
    elif [[ -n "$want" ]]; then
      # shellcheck disable=SC2016
      program=$("$LAUNCHCTL_BIN" print "gui/$uid/$label" 2>/dev/null \
        | "$AWK_BIN" -F' = ' '/^[[:space:]]*program = /{ print $2; exit }') || program=""
      [[ "$program" == "$want" ]] \
        || stale="${stale:+$stale, }${label##*.} loaded as ${program:-?}"
    fi
  done <<<"$LAUNCHD_KEEPALIVE"

  [[ -z "$missing" ]] || { echo "boot path BROKEN — plist missing/unloaded: $missing (re-run the owning make target)"; return 1; }
  [[ -z "$mismatched" ]] || { echo "boot path DRIFTED — launchd runs a different file than on disk: $mismatched (bootout+bootstrap to reload, never kickstart -k)"; return 1; }
  [[ -z "$stale" ]] || { echo "boot path STALE — file converged but launchd still runs the stock command: $stale (make colima-restart, never brew services restart)"; return 1; }
  echo "boot path ok ($(printf '%s\n' "$LAUNCHD_KEEPALIVE" | grep -c .) jobs)"
}

check_git_push() {
  # A dev host that cannot push is not a working dev host, and this is the one
  # component here that fails SILENTLY and INDEPENDENTLY of the other four.
  # That breaks the "one composite monitor" reasoning above slightly — it is
  # included anyway because the alternative was finding out during real work,
  # which is exactly what happened on 2026-07-26 when the old `gh` keyring token
  # expired unnoticed. The msg names the component, so the page is still
  # diagnosable.
  #
  # Ask the credential helper the same question git asks, rather than checking
  # the token some other way: the previous failure was precisely a helper that
  # exited 0 while returning nothing, which every liveness check short of this
  # one would have called healthy.
  #
  # Deliberately NO network call to GitHub. Validating the token upstream would
  # make a GitHub outage or a flaky link page as "dev host down", and the
  # monitor allows only one retry (maxretries 1).
  #
  # So this asserts RESOLVABILITY, not push rights, and the message says
  # "credential ready" rather than "push ready" on purpose — a check that claims
  # more than it tested is the same silent-rot failure it exists to prevent. An
  # under-scoped or server-side-revoked token still surfaces on first push.
  [[ -x "$GIT_CRED_HELPER_BIN" ]] || { echo "git credential helper missing (run: make git-headless)"; return 1; }
  local out
  out=$(printf 'protocol=https\nhost=github.com\n\n' | "$GIT_CRED_HELPER_BIN" get 2>/dev/null) || true
  /usr/bin/grep -q '^password=.' <<<"$out" \
    || { echo "github credential unresolvable (reseed: make secrets-seed from the MacBook)"; return 1; }
  echo "git credential ready"
}

check_dev_vhosts() {
  # The clean dev-vhost door (https://<app>.$DEV_DOMAIN, scripts/caddy-tailnet.sh
  # + `make caddy-dns-build`). Folded into the COMPOSITE monitor below, not a
  # dedicated one — same exception check_git_push already is: this does NOT
  # fail together with tailscaled/sshd/the core (a reverted DNS module, a
  # cert nearing expiry, or a drifted A record can all happen on an otherwise
  # perfectly healthy dev host), but it is one component, and a second Kuma
  # push monitor wasn't worth it for this one either. Revisit only if it ever
  # pages independently often enough to be noise, same as that comment says.
  #
  # SKIP silently, like an absent push-URL file: a machine that
  # never set DEV_DOMAIN in caddy-tailnet.conf has no clean door and must not
  # fail this heartbeat over a feature it doesn't use.
  [[ -f "$CADDY_TAILNET_CONF" ]] || { echo "dev vhosts not configured (skipped)"; return 0; }
  local DEV_DOMAIN="" CF_TOKEN_FILE=""
  # shellcheck disable=SC1090,SC1091
  source "$CADDY_TAILNET_CONF"
  [[ -n "${DEV_DOMAIN:-}" ]] || { echo "dev vhosts not configured (skipped)"; return 0; }

  # 1. The brew-upgrade trap: `brew upgrade caddy` silently reverts the
  # binary to the module-less stock build, and nothing errors until the
  # wildcard cert fails to renew ~60 days out. This is the only thing here
  # that catches it before then. Capture first, match second — piping
  # straight into `grep -q` would SIGPIPE the producer and, under
  # `set -o pipefail`, misreport a healthy module list as a failure.
  local modules
  modules=$("$CADDY_BIN" list-modules 2>/dev/null) || true
  /usr/bin/grep -q 'dns.providers.cloudflare' <<<"$modules" \
    || { echo "caddy missing dns.providers.cloudflare (brew upgrade reverted it — fix: make caddy-dns-build)"; return 1; }

  # 2. Cert lifetime, probed LOCALLY. Deliberately no outbound call to
  # Cloudflare or Let's Encrypt — same restraint as check_git_push's comment
  # above: at a 300s cadence with maxretries 1, a third-party API wobble must
  # not page "dev host down". `health.$DEV_DOMAIN` need not resolve to
  # anything real; SNI alone is enough for the wildcard cert to be served.
  local ip
  ip=$(tailnet_ip) || ip=""
  [[ -n "$ip" ]] || { echo "dev vhosts: could not read this machine's tailnet IP"; return 1; }

  local enddate
  enddate=$(echo | "$OPENSSL_BIN" s_client -connect "$ip:443" -servername "health.$DEV_DOMAIN" 2>/dev/null \
    | "$OPENSSL_BIN" x509 -noout -enddate 2>/dev/null) || true
  enddate=${enddate#notAfter=}
  [[ -n "$enddate" ]] || { echo "dev vhosts: could not read the wildcard cert's expiry (is caddy serving *.${DEV_DOMAIN}?)"; return 1; }

  local end_epoch days_left
  end_epoch=$("$DATE_BIN" -j -f '%b %d %T %Y %Z' "$enddate" +%s 2>/dev/null) || true
  [[ -n "$end_epoch" ]] || { echo "dev vhosts: could not parse cert expiry '$enddate'"; return 1; }
  days_left=$(( (end_epoch - $("$DATE_BIN" +%s)) / 86400 ))
  (( days_left > 21 )) \
    || { echo "dev vhosts: wildcard cert has ${days_left}d left (< 21d)"; return 1; }

  # 3. A-record drift: the node's Tailscale IP can change (rename, re-key,
  # relocation) and nothing else in this stack notices — the clean door just
  # times out, silently, everywhere, with no error on either end. Same lesson
  # as any missing-ACL-grant failure mode: the listener/record is the thing
  # that has to be checked, because nothing upstream of it complains when it
  # goes stale.
  #
  # BOTH records are checked, because they are two records. `health.$DEV_DOMAIN`
  # answers from the wildcard and covers every app door; the bare $DEV_DOMAIN —
  # the app index — has its own A record, since a wildcard does not answer for
  # the name it hangs off. Only the apex going stale is the quiet one: every app
  # keeps working and just the front page dies.
  local name published
  for name in "health.$DEV_DOMAIN" "$DEV_DOMAIN"; do
    published=$("$DIG_BIN" +short "$name" 2>/dev/null | tail -1) || true
    [[ "$published" == "$ip" ]] \
      || { echo "dev vhosts: ${name} resolves to ${published:-nothing}, tailnet IP is $ip (DNS record drifted)"; return 1; }
  done

  # 4. The token and the generated include must both stay 600. Unlike 1-3,
  # this is a live secret-handling misconfiguration if it ever fails, not a
  # transient condition — so it is asserted every run, not just at generation
  # time in caddy-tailnet.sh.
  local token_perm out_perm
  token_perm=$("$STAT_BIN" -f '%Lp' "${CF_TOKEN_FILE:-}" 2>/dev/null || echo "")
  out_perm=$("$STAT_BIN" -f '%Lp' "$CADDY_TAILNET_INCLUDE" 2>/dev/null || echo "")
  [[ "$token_perm" == "600" ]] \
    || { echo "dev vhosts: ${CF_TOKEN_FILE:-<unset>} is mode ${token_perm:-missing}, expected 600"; return 1; }
  [[ "$out_perm" == "600" ]] \
    || { echo "dev vhosts: $CADDY_TAILNET_INCLUDE is mode ${out_perm:-missing}, expected 600"; return 1; }

  echo "dev vhosts up (cert ${days_left}d left, DNS in sync)"
}

# shellcheck source=lib/fseventsd-mem.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/fseventsd-mem.sh"

check_memory() {
  # The single most likely thing to break this machine, and until now nothing
  # watched it. An OOM kill has already taken the terminal server once — and the monitor
  # reported "up" straight through it, in BOTH directions: healthy before
  # the kill, healthy again seconds later once KeepAlive restarted an EMPTY
  # layout. Every process in every terminal was gone and no check could tell.
  #
  # Two signals, both single sysctl reads, and NEITHER is a raw swap number.
  # macOS grows AND SHRINKS the swap file on demand, so "3.7G of 5.1G used"
  # reads alarming while being the steady state right after a cleanup — a
  # threshold on that number would alarm on a healthy machine and go quiet on a
  # sick one whose swap file happened to grow. Threshold on what is scarce:
  #   1. kern.memorystatus_vm_pressure_level — the kernel's own verdict
  #      (1 normal, 2 warn, 4 critical). This is the signal that PRECEDES a
  #      jetsam kill, which is exactly the event that cost us the server.
  #   2. swap in use as a fraction of PHYSICAL RAM, which does not move when
  #      the swap file is resized underneath it.
  local level swap phys
  level=$("$SYSCTL_BIN" -n kern.memorystatus_vm_pressure_level 2>/dev/null) || level=""
  swap=$("$SYSCTL_BIN" -n vm.swapusage 2>/dev/null) || swap=""
  phys=$("$SYSCTL_BIN" -n hw.memsize 2>/dev/null) || phys=""
  [[ -n "$level" && -n "$swap" && -n "$phys" ]] \
    || { echo "memory: sysctl unreadable (pressure=${level:-?} swap=${swap:+set} memsize=${phys:+set})"; return 1; }

  # vm.swapusage is a human string: "total = 5120.00M  used = 3672.38M  ...".
  # awk both parses it and does the division — the value is fractional and
  # bash has no floats.
  local parsed used_mb pct phys_gb
  # shellcheck disable=SC2016  # $i/$(i+2) are awk fields, not shell expansions
  parsed=$("$AWK_BIN" -v phys="$phys" '{
      for (i = 1; i <= NF; i++) if ($i == "used") { v = $(i + 2); break }
      u = v + 0
      unit = substr(v, length(v), 1)
      if (unit == "G") u *= 1024; else if (unit == "K") u /= 1024
      printf "%d %d", u, (u * 1048576.0 / phys) * 100
    }' <<<"$swap") || parsed=""
  used_mb=${parsed%% *}
  pct=${parsed##* }
  [[ -n "$used_mb" && -n "$pct" ]] || { echo "memory: could not parse vm.swapusage '$swap'"; return 1; }
  phys_gb=$(( phys / 1073741824 ))

  local level_name
  case "$level" in
    1) level_name="normal" ;;
    2) level_name="WARN" ;;
    4) level_name="CRITICAL" ;;
    *) level_name="level=$level" ;;
  esac

  # Level 2 (WARN) is routine here — weatherorb's blendfield job trips it
  # regularly with no jetsam kill following. Only level 4 (CRITICAL) is the
  # signal that actually precedes one, so only it pages; level 2 still gets
  # reported (a WARN, never silent). It is NOT evidence that nothing is paging,
  # though: the 2026-09-27 storm sat at level 2 for eight hours while swapping
  # 19-107 GiB per 300 s, so the WARN text must not claim otherwise and the
  # actual thrashing signal is check_swapouts' rate.
  local leak
  leak=$(fseventsd_leak_note)
  leak=${leak:+; $leak}
  if (( level >= 4 )); then
    echo "memory pressure ${level_name} — the kernel is about to start jetsam-killing (swap ${used_mb}M = ${pct}% of ${phys_gb}G RAM)${leak}"
    return 1
  fi
  if (( level >= 2 )); then
    echo "memory pressure ${level_name} (swap ${used_mb}M = ${pct}% of ${phys_gb}G RAM)${leak}"
    return 2
  fi
  if (( pct > MEM_SWAP_PCT_FAIL )); then
    echo "swap ${used_mb}M = ${pct}% of ${phys_gb}G RAM (max ${MEM_SWAP_PCT_FAIL}%) — something is leaking${leak}"
    return 1
  fi
  if (( pct > MEM_SWAP_PCT_MAX )); then
    echo "swap ${used_mb}M = ${pct}% of ${phys_gb}G RAM (warn ${MEM_SWAP_PCT_MAX}%; parked pages, not thrashing — check_swapouts is the rate)${leak}"
    return 2
  fi
  echo "memory ok (pressure ${level_name}, swap ${used_mb}M = ${pct}% of ${phys_gb}G)${leak}"
  [[ -z "$leak" ]] || return 2
}

check_kernel_panics() {
  # A kernel panic was the one host-level fault with no trace anywhere. The
  # machine reboots (pmset autorestart), every service comes back, and the only
  # record is a `.panic` file in /Library/Logs/DiagnosticReports that nothing
  # read. The `host rebooted Ns ago` note above says a reboot happened for ten
  # minutes and never says WHY, and check_launchd_restarts deltas AGENTS rather
  # than the host — so a 3am panic that recovered perfectly left the same
  # footprint as a power blip.
  #
  # WARN, never FAIL, and the file's own doctrine decides it. A panic is
  # EDGE-triggered and already recovered: autorestart brought the host back and
  # every other component is healthy, so grading it FAIL would mark the dev host
  # DOWN and implicate fifteen healthy components in an event that is over. That
  # is the secrets-freshness argument one step further out — the same
  # asymmetry check_memory already leans on in the other direction, where the
  # signal PRECEDES the damage and therefore does page.
  #
  # An AGE WINDOW, not a state-file delta, even though check_launchd_restarts is
  # the precedent for edges. A delta reports once, in a single heartbeat, while
  # the human who needs it is asleep; the window keeps naming the panic for
  # PANIC_MAX_AGE_DAYS so it is still in the log when someone reads it. WARN
  # ignores the streak machinery entirely, so a sustained WARN costs nothing.
  #
  # Globbed by explicit name and never a bare `*.ips` — that directory also
  # holds `tailscaled-*.ips` and dozens of `*_mini.diag` resource scans, and a
  # broad glob would WARN on a perfectly healthy host. JetsamEvent-*.ips is
  # deliberately NOT matched: check_memory FAILs at pressure level 4, the signal
  # that PRECEDES a jetsam kill, and check_launchd_restarts surfaces `Killed: 9`
  # for every KeepAlive job — so both jetsam cases this host actually hits are
  # already covered, and re-raising one days later under a component named for
  # panics would read as an event that just happened.
  #
  # (The globs live in panic_newest_report, lib/devhost-forensics.sh; `panic-*` since the 2026-11-13 panic was
  # `panic-base+socd-*.panic`, which `panic-full-*` missed.)
  # EVERY spelling macOS has used for a panic report, because this check must
  # not depend on the OS version's naming. `panic-full-*` is the modern name and
  # is what this host wrote for the 2026-09-21 panic (macOS 26, `.panic`
  # extension over a unified-IPS body); `.ips` is the same report's name where
  # the OS emits it as a plain unified file; and the pre-Big-Sur form is
  # `Kernel_*` with an UNDERSCORE, which `Kernel-*.panic` alone never matched.
  # Matching one spelling only fails SILENTLY in the one direction that matters:
  # zero matches falls through to "no kernel panic on record" and pushes the
  # composite UP. A pattern that matches nothing expands to itself and is
  # dropped by the `-f` test below, so carrying all four costs nothing.
  local dir="$DIAGNOSTIC_REPORTS_DIR" found newest newest_mtime
  [[ -d "$dir" ]] || { echo "kernel panics n/a (no $dir)"; return 0; }
  # An unreadable dir globs to nothing and would read as "no panic" — the one
  # silent failure this check must not have.
  [[ -r "$dir" && -x "$dir" ]] || { echo "kernel panics unreadable ($dir not listable)"; return 2; }
  found=$(panic_newest_report)
  newest=${found#*$'\t'}
  newest_mtime=${found%%$'\t'*}
  [[ -n "$found" ]] || { echo "no kernel panic on record"; return 0; }

  # Compared in seconds, not floored days (3d23h is outside a 3-day window), and
  # clamped at 0 so a report stamped in the future (clock step) never reads "-1d".
  local age_s age_days
  age_s=$(( $("$DATE_BIN" -u +%s) - newest_mtime ))
  (( age_s >= 0 )) || age_s=0
  age_days=$(( age_s / 86400 ))
  (( age_s < PANIC_MAX_AGE_DAYS * 86400 )) \
    || { echo "no kernel panic in ${PANIC_MAX_AGE_DAYS}d (last ${age_days}d ago)"; return 0; }

  # The panic's own one-line headline (the string before the first newline of
  # `panicString`, lib/devhost-forensics.sh): it becomes one msg in the heartbeat
  # and in the reboot push, so it never contains a newline, which would split the
  # summary into two lines in the Kuma UI and every downstream Slack notification.
  local headline
  headline=$(panic_headline "$newest")
  echo "kernel panic ${age_days}d ago: ${headline:0:160} (autorestart recovered, report ${newest##*/})"
  return 2
}

# label|plist|program — program is the ProgramArguments:0 launchd must be
# RUNNING (empty = not asserted). A converged file behind a stale loaded job
# is the `brew services restart` trap: the file looks right, launchd still runs
# the stock command until bootout + bootstrap.
LAUNCHD_KEEPALIVE="\
com.jkrumm.docker-ondemand|$DOCKER_ONDEMAND_PLIST
com.jkrumm.agent-workflows-host|$HOME/Library/LaunchAgents/com.jkrumm.agent-workflows-host.plist
com.jkrumm.agent-workflows-audio|$HOME/Library/LaunchAgents/com.jkrumm.agent-workflows-audio.plist
ai.hermes.gateway|$HOME/Library/LaunchAgents/ai.hermes.gateway.plist
com.jkrumm.claude-accounts-poll|$HOME/Library/LaunchAgents/com.jkrumm.claude-accounts-poll.plist"

# check_launchd_restarts lives in its own lib so the classification can be
# driven hermetically (scripts/launchd-restarts.test.sh) — it reads
# LAUNCHD_KEEPALIVE, STATE_DIR and the *_BIN overrides above.
# shellcheck source=lib/launchd-restarts.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/launchd-restarts.sh"

# check_swapouts lives in its own lib for the same reason: the cumulative
# counter's delta/reset logic can be driven hermetically
# (scripts/swapout-rate.test.sh) over STATE_DIR and a stubbed SYSCTL_BIN.
# shellcheck source=lib/swapout-rate.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/swapout-rate.sh"

# name|gate path whose absence means "not installed here"|probe function
# agent-workflows (host + audio + gateway), brain-web and walkingpad are NOT here: Kuma pulls their health
# through the Kuma door (kuma-door/registry.json), so probing them again would be a second,
# louder copy of the same signal. Only door liveness (probe_kuma_door) and what the door does
# not cover are probed.
DEVHOST_SERVICES="\
hermes|$HOME/Library/LaunchAgents/ai.hermes.gateway.plist|probe_hermes
colima|$DOCKER_ONDEMAND_PLIST|probe_colima
caddy|$(brew_service_plist caddy system 2>/dev/null || brew_service_expected_plist caddy system)|probe_caddy
dnsmasq|$(brew_service_plist dnsmasq system 2>/dev/null || brew_service_expected_plist dnsmasq system)|probe_dnsmasq
kuma-door|$HOME/Library/LaunchAgents/com.jkrumm.kuma-door.plist|probe_kuma_door
postgres|$HOME/Library/LaunchAgents/com.jkrumm.vps-pg-backup.plist|probe_postgres"

probe_hermes() {
  # Hermes binds the TAILNET address, not loopback, so unlike every other probe
  # here this one needs the node IP. Still no network hop — it is this machine's
  # own interface.
  local ip code
  ip=$(tailnet_ip) || ip=""
  [[ -n "$ip" ]] || { echo "hermes: no tailnet IP to probe (tailscaled down?)"; return 1; }
  code=$(http_code "http://${ip}:${HERMES_PORT}/health")
  [[ "$code" == "200" ]] && return 0
  # NAME THE FIREWALL CASE, because its symptom lies. An Application Firewall
  # block does not refuse the connection: the kernel completes the handshake and
  # the app never sees it, so curl reports "Connected" and then times out on
  # EVERY path — which reads as a hung or broken service and sends you into the
  # app's own logs, where the API server has cheerfully logged "listening on …".
  # ALF keys on the BINARY, so replacing it drops the grant, and a running
  # process keeps its old one until it restarts: that is why this can break at a
  # reboot days after the actual change. Diagnosed 2026-08-29 by serving
  # http.server off the same address with an allow-listed python (200 in 24ms)
  # and hermes's own (hung) — 5 hours after the reboot that surfaced it.
  local hint="" hermes_bin
  hermes_bin="$HOME/.hermes/hermes-agent/venv/bin/python"
  if [[ -x "$hermes_bin" ]] && [[ "$("$ALF_BIN" --getglobalstate 2>/dev/null)" == *"State = 1"* ]]; then
    grep -qF "$hermes_bin" < <("$ALF_BIN" --listapps 2>/dev/null) \
      || hint=" — its binary is NOT in the Application Firewall allow list (fix: sudo $ALF_BIN --add $hermes_bin && sudo $ALF_BIN --unblockapp $hermes_bin)"
  fi
  echo "hermes gateway not answering on :${HERMES_PORT} (got ${code:-000})${hint}"
  return 1
}

probe_colima() {
  # A stopped VM is healthy: only a hand starts it. The daemon's own check covers the rest: it writes its state, owns
  # the public socket and listens.
  local out target
  out=$(PATH="$PATH:/usr/sbin" "$DOCKER_ONDEMAND" check 2>&1) || { echo "${out:-docker-ondemand check failed}"; return 1; }
  target=$(readlink "$DOCKER_SOCK" 2>/dev/null) || target=""
  # The public socket still passes: it works between starts, and the root plist is replaced only by the owner.
  [[ "$target" == "$DOCKER_FRONT_SOCK" || "$target" == "$DOCKER_PUBLIC_SOCK" ]] \
    || { echo "$DOCKER_SOCK points at '${target:-nothing}', not $DOCKER_FRONT_SOCK (make setup: docker-socket daemon)"; return 1; }
  [[ "$out" == "docker VM up"* ]] || return 0

  # A name RESOLVES inside the default VM. A running VM with a live docker socket says nothing
  # about its resolver: on 2026-11-14 the file colima wrote once at provisioning went stale when a second
  # profile took its gateway address, the VPN container looped on `could not resolve` for five minutes, and
  # everything above stayed green. The failure line names the resolver in the file and the gateway.
  local dns
  [[ -x "$COLIMA_VM_DNS" ]] || return 0
  dns=$("$COLIMA_VM_DNS" check 2>&1) || { echo "${dns:-colima VM resolver check failed}"; return 1; }

  # The VM runs the mounts colima/mounts.mini.txt names. A mount added to the list is applied by the next
  # VM START only: a reboot keeps the old one, and the container shows an EMPTY directory with no error
  # (2026-11-23: the import dashboard's 04:00 and 06:00 runs failed on "bind source path does not exist").
  local mounts
  [[ -x "$COLIMA_MOUNTS_CHECK" ]] || return 0
  mounts=$("$COLIMA_MOUNTS_CHECK" "$COLIMA_MOUNTS_LIST" 2>&1) || { echo "${mounts:-colima VM mounts check failed}"; return 1; }
}

probe_caddy() {
  # check_dev_vhosts proves caddy answers TLS on the TAILNET door — but only
  # when DEV_DOMAIN is seeded, and it says nothing about the LOCAL *.test proxy
  # every app on this machine is actually reached through. That asymmetry is
  # what this closes, with two assertions:
  #   1. the admin API answers → the process is alive and serving
  #   2. a *.test Host on :80 gets the http→https redirect → the config it
  #      loaded is the dev proxy, not an empty or half-written one. Caddy
  #      starting clean with a broken config is the failure that assertion 1
  #      alone would call healthy.
  local code
  code=$(http_code "$CADDY_ADMIN_URL/config/")
  [[ "$code" == "200" ]] || { echo "caddy admin API not answering on $CADDY_ADMIN_URL (got ${code:-000})"; return 1; }
  code=$("$CURL_BIN" -s -o /dev/null -w '%{http_code}' --max-time 4 \
    -H 'Host: devhost-health-probe.test' 'http://127.0.0.1/' 2>/dev/null) || true
  [[ "$code" == 3* ]] \
    || { echo "caddy is up but not serving the *.test proxy (got ${code:-000}, expected a 3xx redirect to https)"; return 1; }
}

probe_dnsmasq() {
  # dnsmasq going down takes every *.test name with it, silently: caddy keeps
  # serving perfectly, nothing logs anything, and every local dev URL just
  # stops resolving. Query a name that exists nowhere else, so a 127.0.0.1
  # answer can only have come from the wildcard.
  local answer
  answer=$("$DIG_BIN" +short +time=2 +tries=1 @127.0.0.1 devhost-health-probe.test 2>/dev/null | tail -1) || true
  [[ "$answer" == "127.0.0.1" ]] \
    || { echo "dnsmasq not resolving *.test (got ${answer:-nothing}) — every .test name on this machine is dead"; return 1; }
}

probe_kuma_door() {
  # The door's own liveness, not an upstream's: Kuma pulls each service through it, so a dead
  # door reads there as every service down at once. /healthz never touches an upstream.
  local code
  code=$(http_code "$KUMA_DOOR_URL/healthz")
  [[ "$code" == "200" ]] || { echo "kuma-door not answering on $KUMA_DOOR_URL (got ${code:-000})"; return 1; }
}

probe_postgres() {
  # The mini's maintained Postgres (vps repo, agent_workflows lives there). Gated on its
  # backup agent: a machine that never installed the backup is not a maintained host.
  local out
  out=$("$HOME/SourceRoot/vps/scripts/health-pg-dev.sh" 2>&1) || { echo "${out:-postgres probe failed}"; return 1; }
}

check_services() {
  # Always-on services that nothing watched. Each is gated on its own plist,
  # so a machine that never installed one SKIPS it rather than failing — the
  # absent-is-not-a-failure rule, applied once per service.
  local entry name rest gate probe reason up=0 skipped=0 down=""
  while IFS= read -r entry; do
    [[ -n "$entry" ]] || continue
    name=${entry%%|*}; rest=${entry#*|}
    gate=${rest%%|*}; probe=${rest##*|}
    if [[ ! -e "$gate" ]]; then skipped=$(( skipped + 1 )); continue; fi
    # A probe can read stdin (colima ssh does, and would eat the rest of this list): give it none.
    if reason=$("$probe" </dev/null); then
      up=$(( up + 1 ))
    else
      down="${down:+$down, }$reason"
    fi
  done <<<"$DEVHOST_SERVICES"

  [[ -z "$down" ]] || { echo "$down"; return 1; }
  # `${skipped:+…}` would fire on the string "0" — count, don't test emptiness.
  local skip_note=""
  (( skipped == 0 )) || skip_note=", $skipped not installed"
  echo "services up (${up}${skip_note})"
}

# Max quota utilisation, appended to the push msg so the heartbeat carries the
# one number every agent decision on this host depends on. Reported, not
# graded: a spent window is a scheduling fact, not a broken machine. The one
# exception is a WARN at QUOTA_5H_WARN_PCT — still never a FAIL.
check_quota() {
  # Both Claude accounts from the picker's cache (docs/claude-accounts.md), read locally from `claude-account usage --json`:
  # "iu 5h 8% · 7d 88% | me 5h 3% · 7d 12%". WARN (never FAIL) at QUOTA_5H_WARN_PCT on the account interactive
  # sessions land on (the default one) only: the picker routes bulk lanes around a spent window.
  # Falls back to the host's `agw quota` (default account iu) when the picker is not installed or unreadable.
  # Each account carries its mode mark right after the id (drain ↓, reserve ◆, paused ‖; normal none) and, when it will not be
  # full at its reset, the forecast in words, both from `claude-account status --json` (the one definition: nothing here
  # decides a mode or a limit). A failed status read leaves the row as it was.
  local body five seven text usage status marks
  if [[ -x "$CLAUDE_ACCOUNT_BIN" ]]; then
    usage=$(PATH="$HOME/.local/bin:/opt/homebrew/bin:$PATH" "$CLAUDE_ACCOUNT_BIN" usage --json 2>/dev/null) || usage=""
    status=$(PATH="$HOME/.local/bin:/opt/homebrew/bin:$PATH" "$CLAUDE_ACCOUNT_BIN" status --json 2>/dev/null) || status=""
    marks=$("$JQ_BIN" -c '[.accounts[] | {key: .id, value: {
        mark: (if (.mode.expired // false) then "" else ({drain: "↓", reserve: "◆", paused: "‖"}[.mode.kind // ""] // "") end),
        words: (.forecast as $f | if $f == null or $f.full_at != null or (($f.waste_percent // 0) <= 0) or $f.weekly_at_reset == null then ""
                else "ends the week at \($f.weekly_at_reset | round)%, \($f.waste_percent | round)% unused at reset" end)}}] | from_entries' <<<"$status" 2>/dev/null) || marks=""
    [[ -n "$marks" ]] || marks='{}'
    # Only accounts with a five_hour or seven_day sample count (a weekly-only Ultra account has no 5h part); none = unavailable, fall through to the host view.
    text=$("$JQ_BIN" -r --argjson m "$marks" '[.accounts[] | select(.enabled and (.five_hour != null or .seven_day != null)) |
      "\(.id)\($m[.id].mark // "") \(if .five_hour == null then "" else "5h " + (.five_hour | floor | tostring) + "% · " end)7d \(if .seven_day == null then "?" else (.seven_day | floor | tostring) end)%\(if (.age_s // 0) > 21600 then " (stale " + ((.age_s / 3600) | floor | tostring) + "h)" else "" end)\(if ($m[.id].words // "") == "" then "" else " — " + $m[.id].words end)"
      ] | join(" | ")' <<<"$usage" 2>/dev/null) || text=""
    if [[ -n "$text" ]]; then
      if [[ "$("$JQ_BIN" -r --argjson t "$QUOTA_5H_WARN_PCT" '.default_account as $d | [.accounts[] | select(.id == $d and .enabled and .five_hour != null and .five_hour >= $t)] | length > 0' <<<"$usage" 2>/dev/null)" == "true" ]]; then
        echo "quota $text — 5h window nearly spent on the interactive account"
        return 2
      fi
      if [[ "$text" == *"(stale "* ]]; then
        echo "quota $text — sample older than 6h"
        return 2
      fi
      echo "quota $text"
      return 0
    fi
  fi
  body=""
  [[ -x "$AGW_BIN" ]] && body=$(AGW_TIMEOUT_S=5 PATH="$HOME/.local/bin:/opt/homebrew/bin:$PATH" "$AGW_BIN" quota 2>/dev/null) || body=""
  five=$("$JQ_BIN" -r '.accounts.iu.five_hour_pct // empty | floor' <<<"$body" 2>/dev/null) || five=""
  seven=$("$JQ_BIN" -r '.accounts.iu.seven_day_pct // empty | floor' <<<"$body" 2>/dev/null) || seven=""
  case "$five" in ''|*[!0-9]*) echo "quota unavailable"; return 0 ;; esac
  case "$seven" in ''|*[!0-9]*) seven="?" ;; esac
  text="quota 5h ${five}% · 7d ${seven}%"
  if (( five >= QUOTA_5H_WARN_PCT )); then
    echo "$text — 5h window nearly spent"
    return 2
  fi
  echo "$text"
}

# check_claude_auth (and its login-expiry grading) lives in its own lib so it can be
# driven hermetically (scripts/devhost-login-expiry.test.sh) — it reads SECRETS_RUN_BIN,
# CLAUDE_BIN, JQ_BIN, CLAUDE_ACCOUNT_BIN and CLAUDE_ACCOUNTS_REGISTRY from above.
# shellcheck source=lib/claude-auth-check.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/claude-auth-check.sh"

check_obsidian() {
  # The CLI door /brain and Hermes reach the vault through. Two ways it breaks,
  # and this one call covers both — which is why it is `version` and not a
  # file test:
  #   1. the symlink into the app bundle goes stale (app update, moved bundle),
  #   2. the app is not RUNNING. obsidian-cli is a client of the live app, not a
  #      standalone tool — it talks to ~/.obsidian-cli.sock, and `version`
  #      itself exits 1 with "make sure Obsidian is running" when the app is
  #      down (verified 2026-07-31 against an empty HOME, and re-verified the
  #      same day on 1.13.4 after the 1.1.9 → 1.13.4 cask jump). So a quit
  #      Obsidian is a dead agent door, and this check sees it.
  #      `make obsidian-autostart` is what keeps the app up across a reboot.
  #
  # Do NOT extend this to a richer subcommand without checking its exit code
  # first: obsidian-cli exits **0** on an unknown command AND on a missing
  # required argument, printing the error to stdout (measured on 1.13.4 —
  # `obsidian definitely-not-a-command` and a bare `obsidian search` both
  # return 0). A check gated on `$?` would therefore pass forever the moment a
  # subcommand is renamed upstream. `version` is safe because it is real and
  # its failure path is the socket, not the argument parser.
  [[ -x "$OBSIDIAN_BIN" ]] || { echo "obsidian cli not installed (skipped)"; return 0; }
  local version
  version=$("$OBSIDIAN_BIN" version 2>/dev/null) || \
    { echo "obsidian cli failing — app not running, or the $OBSIDIAN_BIN symlink is stale; /brain and Hermes cannot reach the vault (fix: open -a Obsidian, then make obsidian-autostart)"; return 1; }
  echo "obsidian cli ok (${version%% *})"
}

check_research_chrome() {
  # The headed Chrome `agw web fetch` falls back to for pages a plain client cannot read
  # (com.jkrumm.research-chrome, agent-workflows' `make research-chrome`; DevTools on loopback :9222).
  # WARN, never FAIL: without it the fetch chain loses its browser leg and degrades to the other legs
  # (direct, Tavily Extract); work goes on. Kept off the Kuma door on purpose — a door monitor goes DOWN
  # and pages, and a missing browser leg is not worth a page. Gated on the plist, so a machine that
  # never ran `make research-chrome` says nothing.
  [[ -f "$RESEARCH_CHROME_PLIST" ]] || { echo "research chrome not installed (skipped)"; return 0; }
  "$CURL_BIN" -fs --max-time 2 -o /dev/null "$RESEARCH_CHROME_URL/json/version" 2>/dev/null \
    || { echo "research chrome not answering on $RESEARCH_CHROME_URL — agw web fetch lost its browser leg (fix: make research-chrome in agent-workflows)"; return 2; }
  echo "research chrome up"
}

check_disk() {
  # Hourly SQLite snapshots and unrotated logs both grow without anyone
  # deciding to grow them, and a full data volume takes down every service on
  # this host at once with errors that name anything but the disk.
  #
  # Both a percentage and an absolute floor, because neither alone is right on
  # a 926G volume: 93% still leaves ~65G (plenty of warning), while a small
  # volume at 85% can have less headroom than a day of snapshots.
  #
  # The ceiling is NOT raised when the volume's band climbs into it. It was 90
  # until 2026-10-10, when df read 90% used (8b4dd91); the oldest rotated
  # devhost-health.log entries still on disk read 81-84% used, and today reads
  # 92-94%. A ceiling moved up to track that climb turns a genuinely near-full
  # volume green — the one outcome this check exists to prevent — and the 20G
  # floor only fires near 98% on a volume this size. The climb is a reclamation
  # signal (docker images, build cache, unrotated logs), not a miscalibration:
  # reclaim, and 93 sits above the reduced band again.
  local line parsed pct free_gb
  line=$("$DF_BIN" -kP "$HOME" 2>/dev/null | tail -1) || true
  [[ -n "$line" ]] || { echo "disk: could not read df for $HOME"; return 1; }
  # shellcheck disable=SC2016  # $4/$5 are awk fields, not shell expansions
  parsed=$("$AWK_BIN" '{ gsub(/%/, "", $5); printf "%d %d", $5, $4 / 1048576 }' <<<"$line") || parsed=""
  pct=${parsed%% *}
  free_gb=${parsed##* }
  [[ -n "$pct" && -n "$free_gb" ]] || { echo "disk: could not parse df output '$line'"; return 1; }
  (( pct < DISK_USED_PCT_MAX )) \
    || { echo "disk ${pct}% used (max ${DISK_USED_PCT_MAX}%), ${free_gb}G free"; return 1; }
  (( free_gb >= DISK_FREE_GB_MIN )) \
    || { echo "disk has ${free_gb}G free (min ${DISK_FREE_GB_MIN}G), ${pct}% used"; return 1; }
  echo "disk ok (${pct}% used, ${free_gb}G free)"
}

check_external_volume() {
  # The external volume (docs/external-ssd.md): absent from the output while attached=false; WARN (rc 2, never a page)
  # when it is absent, locked or unreadable. Its own script, so doctor shows the same line.
  bash "$(dirname "${BASH_SOURCE[0]}")/external-volume-check.sh"
}

check_ext_mirror() {
  # Every EXT mirror share has synced clean within 36 h (docs/storage.md §EXT mirror). FAIL when not: the detail monitor goes DOWN
  # and the factory door files it. Silent while attached=false. Its own script, so `make doctor` can show the same line.
  bash "$(dirname "${BASH_SOURCE[0]}")/ext-mirror-check.sh"
}

check_runaways() {
  # A leaked agent-spawned process burned 1001 CPU-minutes on this machine
  # before anyone noticed. It REPORTS ONLY — nothing running unattended every
  # five minutes should be allowed to kill a process it merely INFERRED was a
  # runaway, and the inference below is explicitly heuristic.
  #
  # Gate on ACCUMULATED CPU time, never instantaneous %CPU: a compile, a test
  # run and an agent thinking hard all peg a core for a minute, and a sampler
  # would page for each.
  #
  # Accumulated time alone is not enough either, and the reason is specific to
  # this host: the always-on services here are PPID 1 with a cwd under
  # ~/SourceRoot too, so given enough uptime a perfectly healthy agent-workflows
  # crosses ANY fixed CPU-minute line and then pages forever until someone
  # restarts it. The second gate is therefore the process's LIFETIME AVERAGE
  # (cputime / elapsed) — still computed from accumulated time, not sampled: a
  # runaway spins near 100% for its whole life, an idle service sits near 0.
  #
  # `claude` is EXCLUDED by name. A `claude --bg` daemon reparents to PID 1 by
  # design, sits in a SourceRoot repo, and runs for days — it is the thing this
  # host exists to run, and a reaper that flagged it would be worse than none.
  local hits="" ppid pid cputime etime cmd exe cpu_s el_s pct cwd
  while read -r ppid pid cputime etime cmd; do
    [[ "$ppid" == "1" ]] || continue
    exe=${cmd%% *}
    case "${exe##*/}" in claude) continue ;; esac
    cpu_s=$(hms_to_seconds "$cputime")
    (( cpu_s >= RUNAWAY_CPU_MINUTES * 60 )) || continue
    el_s=$(hms_to_seconds "$etime")
    (( el_s > 0 )) || continue
    pct=$(( cpu_s * 100 / el_s ))
    (( pct >= RUNAWAY_CPU_PCT_MIN )) || continue
    # lsof is the expensive call, so it runs LAST — only on the handful of
    # processes that already cleared both CPU gates, never on all ~480 PPID-1
    # processes this machine has.
    cwd=$("$LSOF_BIN" -a -p "$pid" -d cwd -Fn 2>/dev/null | "$SED_BIN" -n 's/^n//p' | tail -1) || cwd=""
    case "$cwd" in "$HOME"/SourceRoot*) ;; *) continue ;; esac
    hits="${hits:+$hits, }pid $pid ${exe##*/} $(( cpu_s / 60 ))min cpu at ${pct}% lifetime in ${cwd##*/}"
  done < <("$PS_BIN" -Ao ppid=,pid=,time=,etime=,command= 2>/dev/null)

  [[ -z "$hits" ]] || { echo "runaway candidates (NOT killed, investigate): $hits"; return 1; }
  echo "no runaways"
}

# Graded background jobs (jobrun state dir -> scripts/lib/jobs-grade.ts, the only grading
# logic). WARN-only in the composite by design (exit 2, never DOWN), so Kuma stays calm
# (ops-signals.md §2/§3); job failures reach a LEAD through `jobs-grade --report`, which files a signal on the
# job's owner repo after 2 consecutive not-ok grades (ntfy only if the factory is unreachable). A grader that
# cannot run is also a WARN, never a page.
check_jobs() {
  local bun_dir out rc=0
  bun_dir=$(/bin/bash "$(dirname "${BASH_SOURCE[0]}")/lib/bun-bin.sh" 2>/dev/null) || { echo "jobs: bun not found, not graded"; return 2; }
  out=$("$bun_dir/bun" "${JOBS_GRADE_TS:-$(dirname "${BASH_SOURCE[0]}")/lib/jobs-grade.ts}" --summary --report) || rc=$?
  case "$rc" in
    0|2) echo "$out"; return "$rc" ;;
    *)   echo "jobs: jobs-grade failed (rc=$rc), not graded"; return 2 ;;
  esac
}

# Spotlight indexing is off on every volume (scripts/spotlight-check.sh, docs/spotlight.md): FAIL when a volume has it on
# again, which a macOS update can do. The owner switched it off on purpose (2026-11-14) because mds and its workers took CPU
# from tests; the undo is in the docs.
check_spotlight() {
  /bin/bash "$(dirname "${BASH_SOURCE[0]}")/spotlight-check.sh" check
}

# The service registry (config/mini/services.yaml, docs/mini-registry.md): a loaded job the registry does not know and a
# job whose program lives in a worktree, a service running below its declared process_type and a plist that lost it FAIL (the detail monitor goes DOWN and the factory door files an Issue); a memory
# budget breach is a WARN. `make doctor` runs the same check on demand; this is what makes it reach the factory on its own.
# An OK or WARN answer that graded every probe is replayed for an hour (DEVHOST_REGISTRY_CACHE_SECS): the check costs
# 5 CPU s and up to 58 s wall at load 270, and com.jkrumm.doctor runs it daily and files the same findings. A FAIL, a run
# with a probe that failed ("probes failed:"), a "not graded" answer, a refusal or a timeout is never stored: the next heartbeat runs it.
REGISTRY_CACHE_SECS="${DEVHOST_REGISTRY_CACHE_SECS:-3600}"
REGISTRY_VERDICT_FILE="$STATE_DIR/registry-verdict"

check_registry() {
  local bun_dir out line rc=0 now at stored_rc detail
  now=$("$DATE_BIN" +%s)
  if read -r at stored_rc detail 2>/dev/null < "$REGISTRY_VERDICT_FILE" \
    && [[ "$at" =~ ^[0-9]+$ && "$stored_rc" =~ ^[02]$ ]] && (( now - at >= 0 && now - at < REGISTRY_CACHE_SECS )); then
    printf '%s\n' "$detail"
    return "$stored_rc"
  fi
  bun_dir=$(/bin/bash "$(dirname "${BASH_SOURCE[0]}")/lib/bun-bin.sh" 2>/dev/null) || { echo "registry: bun not found, not checked"; return 2; }
  out=$("$bun_dir/bun" "${MINI_REGISTRY_TS:-$(dirname "${BASH_SOURCE[0]}")/mini-registry.ts}" check 2>&1) || rc=$?
  case "$rc" in
    0|1|2)
      line=$(printf '%s\n' "$out" | tr '\n' ';' | sed 's/;$//; s/;/; /g')
      printf '%s\n' "$line"
      if [[ "$line" != *"probes failed:"* && "$line" != *"not graded"* ]] && { (( rc == 0 )) || { (( rc == 2 )) && [[ "$line" == *"finding(s) over "* ]]; }; }; then
        _factory_put "$REGISTRY_VERDICT_FILE" "$now $rc $line" || true
      fi
      return "$rc" ;;
    *)     echo "registry: check did not finish (rc=$rc), not graded"; return 2 ;;
  esac
}

# --- Side monitors: their OWN Kuma monitors, same scheduler -------------------
# They run BEFORE the composite on purpose: the composite is the long, many-tool
# part, and a hang there must never starve a monitor that is one cheap probe.
# Each produces its detail through run_bounded and pushes independently; a side
# monitor's verdict never touches the composite's.

# A deploy restarts the factory by bootout+bootstrap, so a probe can land in the
# gap (four deploys in five minutes paged on 2026-11-06). A transport failure is
# therefore not yet a verdict: a fresh deliberate-restart mark for the job
# (read only — the launchd check owns consuming it) reports it as restarting,
# otherwise the probe is retried (3 x 3 s + 2 x 4 s pauses = 17 s, inside
# SIDE_MONITOR_TIMEOUT). Still silent after that, with no mark, is DOWN.
FACTORY_LABEL="com.jkrumm.software-factory"
FACTORY_PROBE_TRIES="${FACTORY_PROBE_TRIES:-3}"
FACTORY_PROBE_PAUSE="${FACTORY_PROBE_PAUSE:-4}"
FACTORY_ROUTE_P95_MAX_MS="${FACTORY_ROUTE_P95_MAX_MS:-2000}"
FACTORY_ROUTE_MIN_SAMPLES="${FACTORY_ROUTE_MIN_SAMPLES:-20}"
# Slow routes page only after this many runs in a row (3 x 300 s = 15 min). One slow window is a busy host (load 40 on
# 12 cores while many leads build), not a broken factory: 35 of 36 DOWNs from 2026-11-18 to 2026-12-19 were single
# windows that cleared on the next run, and only one episode reached three. The day every route timed out
# (2026-11-14) still pages after 15 minutes.
FACTORY_ROUTE_SLOW_RUNS="${FACTORY_ROUTE_SLOW_RUNS:-3}"
FACTORY_ROUTE_SLOW_FILE="$STATE_DIR/factory-routes-slow"
# Whether this run got any answer at all, for factory_watchdog: a file, because the probe runs in a subshell.
FACTORY_PROBE_FILE="$STATE_DIR/factory-probe"
# shellcheck source=lib/factory-watchdog.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/factory-watchdog.sh"

# Counts this run in the slow-routes streak and prints its length. "In a row" as the watchdog reads it: a run closer
# than FACTORY_SILENT_MIN_SECS to the last counted one is the same run, one later than FACTORY_SILENT_MAX_SECS starts over.
_factory_slow_runs() {
  local now n=0 at=0 age
  now=$("$DATE_BIN" +%s)
  read -r n at 2>/dev/null < "$FACTORY_ROUTE_SLOW_FILE" || true
  [[ "$n" =~ ^[0-9]+$ && "$at" =~ ^[0-9]+$ ]] || { n=0; at=0; }
  age=$(( now - at ))
  if (( n > 0 && age >= 0 && age < FACTORY_SILENT_MIN_SECS )); then
    echo "$n"
    return 0
  fi
  if (( n > 0 && age >= 0 && age <= FACTORY_SILENT_MAX_SECS )); then n=$(( n + 1 )); else n=1; fi
  _factory_put "$FACTORY_ROUTE_SLOW_FILE" "$n $now" || true
  echo "$n"
}

factory_health_detail() {
  # A 503 still carries a body; only a transport failure leaves it empty.
  local body try=1 marks curl_rc heard=""
  while :; do
    curl_rc=0
    body=$("$CURL_BIN" -s -m 3 "$FACTORY_HEALTH_URL" 2>/dev/null) || curl_rc=$?
    # Any HTTP answer is "answered". Silence is only a transport failure (refused, timeout, empty reply, reset);
    # any other curl failure says nothing about the server and records nothing.
    case "$curl_rc" in
      0) heard=answered ;;
      7|28|52|56) [[ "$heard" == answered ]] || heard=silent ;;
    esac
    [[ -z "$heard" ]] || echo "$heard" > "$FACTORY_PROBE_FILE" 2>/dev/null || true
    if (( curl_rc == 0 )) && [[ -n "$body" ]]; then
      if [[ "$("$JQ_BIN" -r '.heartbeat.ok // false' <<<"$body" 2>/dev/null)" == "true" ]]; then
        # /health never queries the database, so ok can hold while every DB-backed route times out
        # (2026-11-14). Slow = p95 over FACTORY_ROUTE_P95_MAX_MS with at least FACTORY_ROUTE_MIN_SAMPLES
        # requests behind it (the factory's own routes_slow line). Either field absent (older server) or
        # not a number = unknown, never down.
        if [[ "$("$JQ_BIN" -r --argjson max "$FACTORY_ROUTE_P95_MAX_MS" --argjson min "$FACTORY_ROUTE_MIN_SAMPLES" \
          '(.heartbeat.routeP95Ms) as $p | (.heartbeat.routeSamples) as $n
           | (($p | type) == "number" and ($n | type) == "number" and $p > $max and $n >= $min)' <<<"$body" 2>/dev/null)" == "true" ]]; then
          local slow runs
          slow=$("$JQ_BIN" -r '"factory routes slow: p95 \(.heartbeat.routeP95Ms) ms over \(.heartbeat.routeSamples) requests in 5 min"' <<<"$body")
          runs=$(_factory_slow_runs)
          if (( runs >= FACTORY_ROUTE_SLOW_RUNS )); then
            echo "$slow, $runs runs in a row"
            return 1
          fi
          echo "$slow, run $runs of $FACTORY_ROUTE_SLOW_RUNS before down"
          return 0
        fi
        rm -f "$FACTORY_ROUTE_SLOW_FILE" 2>/dev/null || true
        "$JQ_BIN" -r '"tick \(.heartbeat.tickAt // "?"), queue moved \(.heartbeat.queueMovedAt // "?")"' <<<"$body" 2>/dev/null \
          || echo "heartbeat ok"
        return 0
      fi
      "$JQ_BIN" -r '.heartbeat.reason // "no heartbeat in the factory health answer"' <<<"$body" 2>/dev/null \
        || echo "factory health answer is not JSON"
      return 1
    fi
    marks=$(_deliberate_marks "$FACTORY_LABEL" "$("$DATE_BIN" +%s)")
    if (( marks > 0 )); then
      echo "factory restarting (deliberate-restart mark), not answering at $FACTORY_HEALTH_URL"
      return 0
    fi
    (( try < FACTORY_PROBE_TRIES )) || break
    try=$(( try + 1 ))
    /bin/sleep "$FACTORY_PROBE_PAUSE"
  done
  echo "factory not answering at $FACTORY_HEALTH_URL (${FACTORY_PROBE_TRIES} tries)"
  return 1
}

# Software factory.
# The factory judges its own liveness: GET /health on loopback (no token) carries
# heartbeat.ok = "the tick advanced and the queue moved within 30 minutes". This
# only relays that verdict. Opt-in: no URL file, no monitor, silent
# skip (the monitor and the file are made elsewhere, never here).

# Secrets freshness.
# Moved here from com.jkrumm.secrets-freshness, which ran ONCE A WEEK (Mon
# 09:15). A cache going stale on a Tuesday was therefore invisible for six
# days — and the cache is what every headless secret on this machine resolves
# through, so those six days are six days of a service coming up
# credential-less with nothing reporting it. The 300s agent already exists;
# only the push target differs. Same "one scheduler, two monitors" argument
# already made for the factory monitor.
#
# It keeps its OWN monitor for the same reason the factory monitor does, not as an
# afterthought: a stale cache does not fail with tailscaled/sshd/the core, so
# folding it into the composite would mark the dev host DOWN and implicate
# healthy components for a reseed reminder.
#
# Threshold unchanged at 8 days — one day of slack past a weekly ritual.
# Reads MTIME only, never decrypts: a health check must not touch a secret
# value. The seed writes atomically (temp + mv), so mtime is the seed time.
secrets_freshness_detail() {
  [[ -f "$SECRETS_CACHE_FILE" ]] \
    || { echo "no secrets cache at $SECRETS_CACHE_FILE — run make secrets-seed from the MacBook"; return 1; }
  local mtime age
  mtime=$("$STAT_BIN" -f %m "$SECRETS_CACHE_FILE" 2>/dev/null) || mtime=0
  (( mtime > 0 )) || { echo "secrets cache mtime unreadable at $SECRETS_CACHE_FILE"; return 1; }
  age=$(( ($("$DATE_BIN" -u +%s) - mtime) / 86400 ))
  (( age <= SECRETS_FRESHNESS_MAX_AGE_DAYS )) \
    || { echo "secrets cache ${age}d old (max ${SECRETS_FRESHNESS_MAX_AGE_DAYS}d) — reseed with make secrets-seed"; return 1; }
  echo "secrets cache ${age}d old"
}


# side_monitor <label> <push-url-file> <push-url-env-value> <detail-fn>
# Opt-in: no URL file (or an unresolvable URL), no monitor, silent skip. The detail
# function is bounded; a timeout is a DOWN with the timeout message. Sets
# side_push_rc to the last failed push's rc (never reset to 0 by a later success).
side_push_rc=0
side_monitor() {
  local label="$1" url_file="$2" env_url="$3" fn="$4" url detail rc=0 prc=0
  [[ -f "$url_file" ]] || return 0
  url=$(kuma_resolve_push_url "$env_url" "$url_file") || return 0
  detail=$(run_bounded "$SIDE_MONITOR_TIMEOUT" "$fn") || rc=$?
  if (( rc == 0 )); then
    kuma_push "$url" up "$detail" || prc=$?
    echo "✓ $label monitor: $detail"
  else
    kuma_push "$url" down "$detail" || prc=$?
    echo "✗ $label monitor: $detail" >&2
  fi
  (( prc == 0 )) || side_push_rc=$prc
  return 0
}

FACTORY_PUSH_URL_FILE="${FACTORY_PUSH_URL_FILE:-$HOME/.config/uptime-kuma/factory-push-url}"
FACTORY_HEALTH_URL="${FACTORY_HEALTH_URL:-http://127.0.0.1:7793/health}"
SECRETS_FRESHNESS_PUSH_URL_FILE="${SECRETS_FRESHNESS_PUSH_URL_FILE:-$HOME/.config/secrets/freshness-push-url}"
DETAIL_PUSH_URL_FILE="${DEVHOST_DETAIL_PUSH_URL_FILE:-$HOME/.config/uptime-kuma/devhost-detail-push-url}"

# --- Liveness first ------------------------------------------------------------
# `MacMini Dev Host - Push` means ONE thing: the mini is reachable and its core is alive. It does not mean
# "healthy", and it must never mean "slow". 2026-11-10..12: nine DOWN/UP pairs, every one a swap-thrashing host
# (swapouts 5 GB per 300 s, load 200+) whose slow components (check_core 40 s, factory 20 s, the budget spent)
# delayed or lost the one push at the END of the run. None was a dead mini.
#
# So the order is: the dead-machine checks (tailnet up, sshd listening, herdr-core socket answers; each bounded at
# LIVENESS_STEP_TIMEOUT, ~15 s in all) -> push THAT verdict at once -> only then the side monitors and the slow
# components, whose result goes in a second push. A hung or slow component, swap pressure or a spent budget can no
# longer withhold or delay the liveness push, and never turn the monitor DOWN: it is WARN text in the second push (and, when the
# optional detail monitor exists, that monitor's DOWN, which the factory door routes to a lead).
#
# Only a definite failure of a dead-machine check pushes `down`, after the usual transient streak (and never inside
# the boot grace). A check that merely TIMED OUT is inconclusive (slow, not dead) and needs a much longer streak.
LIVENESS_CHECKS="${DEVHOST_LIVENESS-liveness_tailnet liveness_sshd liveness_core}"
LIVENESS_TIMEOUT_STREAK="${DEVHOST_LIVENESS_TIMEOUT_STREAK:-6}"

liveness_tailnet() {
  local state=${_TS_SELF%%|*}
  if [[ "$state" == "Running" ]]; then echo "tailnet up"; return 0; fi
  if (( _TS_SNAPSHOT_RC == 124 )); then echo "tailscale status timed out after ${LIVENESS_STEP_TIMEOUT}s (slow, not proven dead)"; return 124; fi
  echo "tailscaled not Running (state=${state:-unreachable})"
  return 1
}
liveness_sshd() { check_sshd; }
# core_up is a bare socket connect + ps (lib/core-up.sh): no `hc` call, which would auto-start a stray core.
liveness_core() {
  core_up || { echo "$CORE_UP_WHY"; return 1; }
  echo "core answering"
}

# 1-minute load over LOAD_PER_CPU_MAX x CPUs. An unreadable load is "not overloaded": the normal streak applies.
host_overloaded() {
  local load ncpu
  load=$("$LOAD_SYSCTL_BIN" -n vm.loadavg 2>/dev/null) || return 1
  ncpu=$("$LOAD_SYSCTL_BIN" -n hw.ncpu 2>/dev/null) || return 1
  /usr/bin/awk -v load="$load" -v ncpu="$ncpu" -v max="$LOAD_PER_CPU_MAX" \
    'BEGIN { gsub(/[{}]/, "", load); split(load, one, " "); exit !(ncpu > 0 && one[1] + 0 > max * ncpu) }'
}

uptime_s=$(host_uptime_seconds)
# `if`, not `(( … )) && assign`: under `set -e` an arithmetic compound that
# evaluates false returns 1, and as the last command of an && list that exits
# the whole script — silently, in the COMMON case (a host that booted long ago).
in_boot_grace=0
if (( uptime_s < BOOT_GRACE_SECONDS )); then in_boot_grace=1; fi

# Test hook: a file of extra liveness functions (scripts/devhost-heartbeat.test.sh), sourced only when asked for.
# shellcheck disable=SC1090
[[ -z "${DEVHOST_TEST_LIB:-}" ]] || source "$DEVHOST_TEST_LIB"

liveness_down=""
liveness_notes=""
# Word-splitting is the point: $LIVENESS_CHECKS is a list of function names.
# shellcheck disable=SC2086
for lcheck in $LIVENESS_CHECKS; do
  lrc=0
  ldetail=$(run_bounded "$LIVENESS_STEP_TIMEOUT" "$lcheck") || lrc=$?
  lstreak_file="$STATE_DIR/fail-$lcheck"
  if (( lrc == 0 || lrc == 2 )); then
    rm -f "$lstreak_file" 2>/dev/null || true
    liveness_notes="${liveness_notes:+$liveness_notes; }$ldetail"
    continue
  fi
  if (( in_boot_grace )); then
    liveness_notes="${liveness_notes:+$liveness_notes; }$ldetail (starting, booted ${uptime_s}s ago)"
    continue
  fi
  lstreak=$(cat "$lstreak_file" 2>/dev/null || echo 0)
  case "$lstreak" in ''|*[!0-9]*) lstreak=0 ;; esac
  lstreak=$(( lstreak + 1 ))
  echo "$lstreak" > "$lstreak_file" 2>/dev/null || true
  lneed=$TRANSIENT_FAILS_BEFORE_ALERT
  if (( lrc == 124 )); then lneed=$LIVENESS_TIMEOUT_STREAK; fi
  if (( lstreak < lneed )); then
    liveness_notes="${liveness_notes:+$liveness_notes; }WARN: $ldetail (degraded ${lstreak}/${lneed}, may self-heal)"
    continue
  fi
  liveness_down="${liveness_down:-$ldetail}"
  liveness_notes="${liveness_notes:+$liveness_notes; }FAIL: $ldetail (persisted ${lstreak} runs)"
done

push_rc=0
if [[ -n "$liveness_down" ]]; then
  push down "dead machine: ${liveness_notes}" || push_rc=$?
  echo "✗ liveness: $liveness_notes" >&2
else
  push up "alive: ${liveness_notes:-no liveness checks}" || push_rc=$?
  echo "✓ liveness: ${liveness_notes:-no liveness checks}"
fi
echo "liveness pushed after ${SECONDS}s" >&2

# After the liveness push, so neither can delay it: the rolling pre-hang record, then the one push for a new panic
# report (lib/devhost-forensics.sh). Both are bounded and never fail the run.
if (( SECONDS < SNAPSHOT_START_LIMIT )); then
  devhost_snapshot || true
  devhost_boot_record "$uptime_s" || true
else
  echo "snapshot skipped: liveness phase already used ${SECONDS}s (limit ${SNAPSHOT_START_LIMIT}s)" >&2
fi
run_bounded "$SIDE_MONITOR_TIMEOUT" devhost_panic_notify "$uptime_s" "$liveness_down" >/dev/null || true

# The slow phase may need the real snapshot (check_tailscale, check_dev_vhosts): retake it with the full bound.
if [[ -z "$_TS_SELF" ]]; then
  _TS_SELF=$(run_bounded "$COMPONENT_TIMEOUT" _ts_snapshot) || _TS_SELF=""
fi

# --- Run --------------------------------------------------------------------

rm -f "$FACTORY_PROBE_FILE"
side_monitor factory "$FACTORY_PUSH_URL_FILE" "${FACTORY_PUSH_URL:-}" factory_health_detail
side_monitor secrets "$SECRETS_FRESHNESS_PUSH_URL_FILE" "${SECRETS_FRESHNESS_PUSH_URL:-}" secrets_freshness_detail

# The restart of a silent factory server (lib/factory-watchdog.sh). It probes by itself when no monitor did.
[[ -f "$FACTORY_PROBE_FILE" ]] || run_bounded "$SIDE_MONITOR_TIMEOUT" factory_health_detail >/dev/null || true
watchdog=$(run_bounded "$SIDE_MONITOR_TIMEOUT" factory_watchdog) || true
echo "factory watchdog: $watchdog" >&2

details=()
failure=""

# Reboots are otherwise invisible here: check_launchd_restarts does delta
# detection on AGENTS, not on the host, so a 3am power cut that recovers
# perfectly leaves no trace in any heartbeat. One line fixes that, and it is
# arguably worth more than the grace window itself.
(( uptime_s >= REBOOT_NOTE_SECONDS )) || details+=("host rebooted ${uptime_s}s ago")

# DEVHOST_COMPONENTS overrides the list (space-separated function names) so the bounded-run
# and budget paths can be driven hermetically (scripts/devhost-heartbeat.test.sh).
components="${DEVHOST_COMPONENTS:-check_tailscale check_tailnet_keys check_core check_git_push check_dev_vhosts \
                 check_memory check_swapouts check_kernel_panics check_launchd_restarts check_boot_path check_services check_claude_auth check_agents_md_flag \
                 check_obsidian check_research_chrome check_disk check_external_volume check_ext_mirror check_runaways \
                 check_jobs check_registry check_spotlight check_quota}"
# Word-splitting is the point: $components is a list of function names.
# shellcheck disable=SC2086
for component in $components; do
  # Substring match on space-padded strings — bash 3.2 has no associative
  # arrays, and this script must stay 3.2 (launchd hands it Apple's /bin/bash).
  is_transient=1
  if [[ " $IMMEDIATE_COMPONENTS " == *" $component "* ]]; then is_transient=0; fi
  streak_file="$STATE_DIR/fail-$component"

  # Three grades, by exit code: 0 healthy, 2 WARN (named in the msg, never a
  # page, no streak), anything else FAIL (subject to the grace and streak
  # rules below). `|| rc=$?` rather than `if cmd`: the status of an if-compound
  # whose branch did not run is 0, which would read every failure as healthy.
  # Bounded: a hung tool is this component's FAIL (rc 124; on an overloaded host it needs the longer streak).
  # Once the budget is spent the rest are not run, and a bound the budget cut short does not count either: a WARN
  # (rc 2). Not run is unknown, not failing, so a loaded host cannot page on a component it never checked. The
  # push below is always reached. Each run gets at most the budget that is left.
  rc=0
  not_run=0
  elapsed=$(( SECONDS - script_start ))
  if (( elapsed >= HEARTBEAT_BUDGET )); then
    detail="$component not run (heartbeat budget spent)"
    rc=2
    not_run=1
  else
    budget_left=$(( HEARTBEAT_BUDGET - elapsed ))
    full_timeout=$COMPONENT_TIMEOUT
    if [[ "$component" == check_claude_auth ]]; then full_timeout=$CLAUDE_AUTH_TIMEOUT; fi
    component_timeout=$full_timeout
    (( budget_left >= component_timeout )) || component_timeout=$budget_left
    component_start=$SECONDS
    detail=$(run_bounded "$component_timeout" "$component") || rc=$?
    component_took=$(( SECONDS - component_start ))
    if (( component_took >= SLOW_COMPONENT_LOG )); then
      echo "slow component: $component took ${component_took}s (rc=$rc, limit ${component_timeout}s)" >&2
    fi
    # A timeout the budget cut short measured the budget, not the tool: not run.
    if (( rc == 124 && component_timeout < full_timeout )); then
      detail="$component not finished in ${component_timeout}s (heartbeat budget spent)"
      rc=2
      not_run=1
    fi
  fi
  if (( rc == 0 )); then
    [[ -z "$detail" ]] || details+=("$detail")   # a check that does not exist yet (external volume, attached=false) says nothing
    rm -f "$streak_file" 2>/dev/null || true
    continue
  fi
  if (( rc == 2 )); then
    details+=("WARN: $detail")
    # Not checked is not a pass: a not-run component keeps the failure streak it had (no reset under overload).
    (( not_run )) || rm -f "$streak_file" 2>/dev/null || true
    continue
  fi

  # BOOT GRACE APPLIES TO EVERY COMPONENT, not just the transient ones — and
  # that asymmetry with the streak logic below is deliberate. Failures cascade
  # at boot: check_dev_vhosts needs the tailnet IP, so while tailscaled is still
  # coming up it fails too, and it is (correctly) NOT in the transient set
  # because cert expiry and DNS drift never self-heal. Restricting the grace to
  # the transient list therefore still pages on every reboot, via the cascade —
  # observed directly while testing this change. The window is short, bounded,
  # and anything genuinely broken FAILs on the very next run.
  if (( in_boot_grace )); then
    # Not a failure and not silence: the summary says what is still coming up.
    details+=("$detail (starting, booted ${uptime_s}s ago)")
    continue
  fi

  fails_needed=$TRANSIENT_FAILS_BEFORE_ALERT
  if (( rc == 124 )) && host_overloaded; then
    is_transient=1
    fails_needed=$LIVENESS_TIMEOUT_STREAK
    detail="$detail on an overloaded host"
  fi

  if (( is_transient )); then
    streak=$(cat "$streak_file" 2>/dev/null || echo 0)
    case "$streak" in ''|*[!0-9]*) streak=0 ;; esac
    streak=$(( streak + 1 ))
    echo "$streak" > "$streak_file" 2>/dev/null || true
    if (( streak < fails_needed )); then
      details+=("$detail (degraded ${streak}/${fails_needed}, may self-heal)")
      continue
    fi
    detail="$detail (persisted ${streak} runs)"
  fi

  # First failure wins the alert text; keep checking so the message can still
  # carry the full picture.
  [[ -n "$failure" ]] || failure="$detail"
  details+=("FAIL: $detail")
done

# `${arr[*]}` joins on the FIRST character of IFS only, so build the separator
# explicitly rather than setting IFS='; ' and silently getting ';'.
# bash 3.2 under set -u: an empty details array is unbound, so it expands only when it has elements.
summary=$(printf '%s; ' ${details[@]+"${details[@]}"}); summary=${summary%; }

# SECOND push: the detail. The liveness push above already told Kuma the mini is alive, so a component FAIL is
# WARN text on that monitor (never DOWN, and a DOWN verdict from the liveness phase is never overwritten by this).
# The optional detail monitor (`MacMini Dev Host Detail - Push`, URL file below, opt-in) carries the
# component verdict: its DOWN is what the factory door routes to a lead, not a page to the owner. No file, no monitor.
if [[ -n "$failure" ]]; then echo "✗ $summary" >&2; else echo "✓ $summary"; fi
detail_push_rc=0
if [[ -f "$DETAIL_PUSH_URL_FILE" ]] && detail_url=$(kuma_resolve_push_url "${DEVHOST_DETAIL_PUSH_URL:-}" "$DETAIL_PUSH_URL_FILE"); then
  if [[ -n "$failure" ]]; then kuma_push "$detail_url" down "$summary" || detail_push_rc=$?
  else kuma_push "$detail_url" up "$summary" || detail_push_rc=$?; fi
fi
if [[ -z "$liveness_down" ]]; then
  push up "$summary" || push_rc=$?
fi
(( detail_push_rc == 0 )) || push_rc=$detail_push_rc

if (( push_rc != 0 )); then
  echo "✗ push to Uptime Kuma failed (rc=$push_rc) — Kuma will alert on the missed heartbeat" >&2
fi

# --- Human-queue sweep --------------------------------------------------------
# `ask-human reap` tells an asker how its Errand ended (a lead's session note, a terminal's line) and posts queued
# requests; without this it only happens at the next ask-human call, which can be hours away. After the composite push,
# bounded, and never part of this heartbeat's verdict or exit code. The start limit keeps the run inside jobrun's 270 s
# (230 + timeout + 3 s grace); drift below has its own earlier limit.
HUMAN_REAP_TIMEOUT="${DEVHOST_HUMAN_REAP_TIMEOUT:-30}"
HUMAN_REAP_START_LIMIT=230
if [[ -x "$ASK_HUMAN_BIN" ]]; then
  if (( SECONDS > HUMAN_REAP_START_LIMIT )); then
    echo "human-queue sweep skipped: heartbeat already used ${SECONDS}s, retries next cycle" >&2
  else
    reap_rc=0
    run_bounded "$HUMAN_REAP_TIMEOUT" "$ASK_HUMAN_BIN" reap >&2 || reap_rc=$?
    (( reap_rc == 0 )) || echo "human-queue sweep failed (rc $reap_rc), retries next cycle" >&2
  fi
else
  echo "human-queue sweep skipped: no executable at $ASK_HUMAN_BIN" >&2
fi

# --- Daily drift sweep --------------------------------------------------------
# Rides this scheduler instead of its own LaunchAgent (retired 2026-11-06): every run here is
# bounded now, so drift's network calls cannot freeze the pusher, and a network failure inside
# drift-check.sh degrades to "skipped" on its own. It pushes to its OWN monitor (MacMini Drift -
# Push), so its rc never touches this heartbeat's verdict or exit code; a timeout is a stderr line.
# Stamp: a run that completes stamps "now" and waits 20 h; a timed-out run ALSO stamps, but
# backdated so it retries after 1 h (19 h old of the 20 h window) instead of hammering every 5 min.
DRIFT_STAMP="$STATE_DIR/drift-last-run"
DRIFT_INTERVAL=72000   # 20 h
DRIFT_RETRY=3600       # 1 h
drift_due=1
if [[ -f "$DRIFT_STAMP" ]]; then
  stamp_mtime=$(stat -f %m "$DRIFT_STAMP" 2>/dev/null || echo 0)
  case "$stamp_mtime" in ''|*[!0-9]*) stamp_mtime=0 ;; esac
  (( $(date +%s) - stamp_mtime >= DRIFT_INTERVAL )) || drift_due=0
fi
if (( drift_due )) && [[ -f "$DRIFT_CHECK_BIN" ]]; then
  if (( SECONDS > DRIFT_START_LIMIT )); then
    echo "drift-check skipped: heartbeat already used ${SECONDS}s (limit ${DRIFT_START_LIMIT}s), retries next cycle" >&2
  else
    mkdir -p "$STATE_DIR" 2>/dev/null || true
    drift_rc=0
    run_bounded "$DRIFT_TIMEOUT" /bin/bash "$DRIFT_CHECK_BIN" >/dev/null 2>&1 || drift_rc=$?
    if (( drift_rc == 124 )); then
      echo "drift-check timed out after ${DRIFT_TIMEOUT}s, retrying in ~1 h" >&2
      : > "$DRIFT_STAMP" 2>/dev/null || true
      touch -t "$(date -v-$(( DRIFT_INTERVAL - DRIFT_RETRY ))S '+%Y%m%d%H%M.%S')" "$DRIFT_STAMP" 2>/dev/null || true
    else
      : > "$DRIFT_STAMP" 2>/dev/null || true
    fi
  fi
fi

# Exit semantics (this runs under jobrun, where non-zero is a recorded job failure
# that jobs-grade files as a signal on dotfiles): a DOWN verdict is a DELIVERED state and Kuma
# alerts on it, so it exits 0. A push that did not go out is exit 75 (EX_TEMPFAIL, jobs-grade's PUSH_UNDELIVERED_RC): the
# check ran and Kuma was slow or down, so jobs-grade grades `undelivered` and files one signal naming the target, never
# "the job failed". An unresolvable push URL (above) stays exit 1: that is this job's own fault.
(( push_rc == 0 && side_push_rc == 0 )) || exit 75
