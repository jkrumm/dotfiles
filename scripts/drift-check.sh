#!/usr/bin/env bash
set +x
set -euo pipefail

# drift-check — reports what on this machine has fallen behind upstream, and
# fixes NOTHING. Pushed to its own Uptime Kuma monitor (`MacMini Drift - Push`).
#
# WHY THIS EXISTS. Two halves of the update story were already built and the
# middle was missing. `make brew-upgrade` is a guarded upgrader that asserts its
# own invariants afterwards; devhost-health-check.sh is a 300s heartbeat that
# fails loudly. Neither ever says "a pin has drifted" — so the collie plugin sat
# FIVE releases behind (0.17.0 → 0.22.0, two of them security fixes on a
# shell-equivalent surface) and was found by hand, months later, by accident.
# That is the gap this closes: notice, not repair.
#
# WHY IT DOES NOT SELF-HEAL, DELIBERATELY. The hazard on this machine is not a
# compromised release — scripts/brew-upgrade.sh spends forty lines establishing
# that, and it is right. The hazard is SILENT CONFIG REVERT: caddy loses its DNS
# module and nothing fails for ~60 days; colima's plist reverts and nothing fails
# until the next power cut. An unattended upgrader on the host that runs the herdr-core,
# colima, Hermes and every dev door is a mechanism for introducing
# exactly that class of fault at 3am with nobody watching. So this reports and a
# human applies — the same trade the caddy pin already makes, and the same one
# the runaway reaper in devhost-health-check.sh makes when it refuses to kill.
# The one place a lead applies is --findings (below): the factory's hygiene probe files a brew-upgrade or collie drift
# only, the two classes that run unattended by design (brew-upgrade.sh asserts its own invariants; collie-upgrade.sh
# refuses without COLLIE_UPGRADE_YES=1). This script itself still applies nothing.
#
# WHY IT RIDES THE HEARTBEAT, ONCE A DAY. It had its own LaunchAgent (retired
# 2026-11-06) because every check in here is a NETWORK call — GitHub for the pins,
# Apple's own scan results for the OS — and devhost-health-check.sh runs every 300s
# with maxretries 1 and deliberately refuses to call GitHub itself (see its
# check_git_push comment): a GitHub outage must not page as "dev host down". Now every
# heartbeat run is bounded, so the heartbeat runs this script as a side job AFTER its
# composite push, at most once per 20 h, capped at DEVHOST_DRIFT_TIMEOUT (60 s), and its
# exit code never touches the heartbeat's. It still pushes to its own monitor. Drift
# moves on a scale of days, and a network failure here degrades to "skipped", never to
# a page.
#
# WHY AGE GRACE RATHER THAN A BARE "IS IT BEHIND". A monitor that goes red the
# day upstream tags a release, for something you will look at next week, is a
# NAG — and this repo has already paid for that lesson once: the 1Password
# backup monitor "had spent large stretches red as a nag, which is how you train
# yourself to ignore it". So a drifted pin is reported in the msg immediately and
# only FAILS once it has been drifted for DRIFT_GRACE_DAYS. The clock is keyed on
# the component, not on the version, so a fast-releasing upstream cannot keep
# resetting it back to zero.
#
# BASH 3.2. Same constraint as devhost-health-check.sh and for the same reason:
# the plist sets no PATH, launchd hands over /usr/bin:/bin:/usr/sbin:/sbin, and
# `/usr/bin/env bash` there is Apple's 3.2. No mapfile, no ${var,,}, no
# "${arr[@]}" on a possibly-empty array under `set -u`. Newline-delimited strings
# instead of arrays throughout.

# --no-push: for an on-demand caller (scripts/doctor.sh) that wants the same
# report without touching Kuma — the daily heartbeat side job is still the only
# thing that pushes on a schedule.
# --findings: the factory's hygiene probe (project.yaml hygiene.probes, name mini-drift). It implies --no-push and
# prints one FACTORY-FINDING line per aged drift a lead can apply unattended: brew-upgrade and collie only. Every other
# class stays report-only. Exits 0 whenever the state could be read; it fails before any line when it could not.
NO_PUSH=0
FINDINGS=0
for arg in "$@"; do
  case "$arg" in
    --no-push) NO_PUSH=1 ;;
    --findings) FINDINGS=1; NO_PUSH=1 ;;
    *) echo "usage: $(basename "$0") [--no-push] [--findings]" >&2; exit 1 ;;
  esac
done

DOTFILES_DIR="${DOTFILES_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
# Read by makefile_var() in lib/github-tags.sh, not directly here.
# shellcheck disable=SC2034
MAKEFILE="${DRIFT_MAKEFILE:-$DOTFILES_DIR/Makefile}"

# Absolute paths: a LaunchAgent has no shell profile, and `tailscale`-style
# aliases do not exist for it. brew in particular is NOT on launchd's PATH.
GIT_BIN="${GIT_BIN:-/usr/bin/git}"
BREW_BIN="${BREW_BIN:-/opt/homebrew/bin/brew}"
PYTHON_BIN="${PYTHON_BIN:-/usr/bin/python3}"
DATE_BIN="${DATE_BIN:-/bin/date}"
DEFAULTS_BIN="${DEFAULTS_BIN:-/usr/bin/defaults}"
PMSET_BIN="${PMSET_BIN:-/usr/bin/pmset}"
SYSADMINCTL_BIN="${SYSADMINCTL_BIN:-/usr/sbin/sysadminctl}"
HC_BIN="${HC_BIN:-$HOME/.local/bin/hc}"
PLUTIL_BIN="${PLUTIL_BIN:-/usr/bin/plutil}"
APP_PLIST="${APP_PLIST:-$HOME/Applications/Herdr.app/Contents/Info.plist}"
BACKEND_FILE="${BACKEND_FILE:-${XDG_CONFIG_HOME:-$HOME/.config}/secrets/backend}"
SU_DOMAIN="/Library/Preferences/com.apple.SoftwareUpdate"

STATE_DIR="${DRIFT_STATE_DIR:-$HOME/.local/state/drift-check}"
FIRST_SEEN_FILE="$STATE_DIR/first-seen"
BREW_UPGRADE_STAMP="${BREW_UPGRADE_STAMP:-$HOME/.local/state/brew-upgrade/last-success}"

DRIFT_GRACE_DAYS="${DRIFT_GRACE_DAYS:-14}"
BREW_UPGRADE_MAX_AGE_DAYS="${BREW_UPGRADE_MAX_AGE_DAYS:-30}"

PUSH_URL_FILE="${DRIFT_PUSH_URL_FILE:-$HOME/.config/uptime-kuma/drift-push-url}"

# shellcheck source=lib/kuma-push.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/kuma-push.sh"

NOW=$("$DATE_BIN" -u +%s)

# Accumulators. Newline-delimited (bash 3.2), each entry `key<TAB>description`.
DRIFTED=""
SKIPPED=""
INFO=""

drift_add() { DRIFTED="${DRIFTED}${1}	${2}
"; }
# A drift with no grace: a setting that is wrong NOW costs more than a pending update ever does, so it
# pages on its first sight instead of after DRIFT_GRACE_DAYS (the 2026-11-15 restart came the night the
# setting was found on, not two weeks later).
IMMEDIATE_KEYS=""
STALE_KEYS=""
drift_now_add() { IMMEDIATE_KEYS="${IMMEDIATE_KEYS}${1}
"; drift_add "$1" "$2"; }
skip_add()  { SKIPPED="${SKIPPED}${1}
"; }
info_add()  { INFO="${INFO}${1}
"; }

# --- Makefile pin readers + remote tag resolution ----------------------------
# makefile_var / remote_tags / latest_tag / tag_commit live in the shared lib,
# because scripts/collie-upgrade.sh needs the same annotated-tag peel to APPLY
# what this file REPORTS — and two implementations of that peel is two chances
# to get it backwards. See the lib header for why that failure is invisible.
# shellcheck source=lib/github-tags.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/github-tags.sh"
# shellcheck source=lib/tailscale-cli.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/tailscale-cli.sh"
trap 'gh_tags_cleanup' EXIT

# --- Checks ------------------------------------------------------------------

# A commit-pinned upstream (collie). There is no `plugin update` — upgrading is a
# reviewed diff of the pin — so nothing anywhere notices these moving.
check_pinned_commit() {
  local key="$1" repo="$2" pinned="$3" fixup="$4" latest sha
  [[ -n "$pinned" ]] || { skip_add "$key (pin unreadable in Makefile)"; return; }
  latest=$(latest_tag "$repo") || { skip_add "$key (github unreachable)"; return; }
  [[ -n "$latest" ]] || { skip_add "$key (no tags found)"; return; }
  sha=$(tag_commit "$repo" "$latest") || { skip_add "$key (tag $latest unresolvable)"; return; }
  if [[ "$sha" == "$pinned" ]]; then
    info_add "$key current ($latest)"
  else
    drift_add "$key" "$key → $latest (pin ${pinned:0:7}, fix: $fixup)"
  fi
}

# A version-pinned Go module built into the caddy binary by `make caddy-dns-build`.
# Compared by tag name, since these pins are versions rather than commits.
check_pinned_version() {
  local key="$1" repo="$2" pinned="$3" fixup="$4" latest
  [[ -n "$pinned" ]] || { skip_add "$key (pin unreadable in Makefile)"; return; }
  latest=$(latest_tag "$repo") || { skip_add "$key (github unreachable)"; return; }
  [[ -n "$latest" ]] || { skip_add "$key (no tags found)"; return; }
  if [[ "$latest" == "$pinned" ]]; then
    info_add "$key current ($latest)"
  else
    drift_add "$key" "$key $pinned → $latest (fix: $fixup)"
  fi
}

# NOT "is anything outdated" — homebrew/core moves daily, so that is true almost
# always and would sit red permanently, which is the nag failure this file's
# header rejects. The alertable fact is that the guarded upgrader has not been
# RUN. Counts still ride along in the msg as context.
check_brew() {
  local outdated casks_n core_n age mtime
  if [[ ! -x "$BREW_BIN" ]]; then skip_add "brew (not installed)"; return; fi
  outdated=$("$BREW_BIN" outdated --quiet 2>/dev/null) || { skip_add "brew (outdated query failed)"; return; }
  core_n=$(echo "$outdated" | /usr/bin/grep -c . || true)
  casks_n=$("$BREW_BIN" outdated --cask --quiet 2>/dev/null | /usr/bin/grep -c . || true)
  info_add "brew: ${core_n} outdated (${casks_n} cask)"

  if [[ -f "$BREW_UPGRADE_STAMP" ]]; then
    mtime=$(/usr/bin/stat -f %m "$BREW_UPGRADE_STAMP" 2>/dev/null) || mtime=0
  else
    mtime=0
  fi
  if (( mtime == 0 )); then
    drift_add "brew-upgrade" "brew-upgrade has never run (fix: make brew-upgrade)"
    return
  fi
  age=$(( (NOW - mtime) / 86400 ))
  if (( age > BREW_UPGRADE_MAX_AGE_DAYS )); then
    drift_add "brew-upgrade" "brew-upgrade ${age}d ago (max ${BREW_UPGRADE_MAX_AGE_DAYS}d, fix: make brew-upgrade)"
  else
    info_add "brew-upgrade ${age}d ago"
  fi
}

# Reads macOS's OWN cached scan results, not `softwareupdate -l`. That command
# takes tens of seconds and hits Apple; the background scan already ran (the
# LastSuccessfulBackgroundMSUScanDate key), so the answer is sitting in a plist
# and costs nothing. Read-only either way.
check_macos() {
  local out
  out=$("$DEFAULTS_BIN" read /Library/Preferences/com.apple.SoftwareUpdate RecommendedUpdates 2>/dev/null) || {
    info_add "macOS: no pending updates"
    return
  }
  # A major (Identifier ending _major) is a deliberate owner decision, never
  # drift — the host stays on its current major until a human upgrades it, and
  # mini-macos-update never applies one remotely. Majors are reported, not flagged.
  local pending names majors
  pending=$(echo "$out" | /usr/bin/awk '
    /"Display Name" =/ { n=$0; sub(/.*"Display Name" = "?/, "", n); sub(/"?;.*/, "", n) }
    /Identifier =/     { id=$0 }
    /}/                { if (n != "") print (id ~ /_major/ ? "M" : "P") "\t" n; n=""; id="" }')
  names=$(echo "$pending" | /usr/bin/awk -F'\t' '$1=="P"{print $2}' \
    | /usr/bin/tr '\n' ',' | /usr/bin/sed 's/,$//; s/\\\{1,\}U00a0/ /g')
  majors=$(echo "$pending" | /usr/bin/awk -F'\t' '$1=="M"{print $2}' | /usr/bin/tr '\n' ',' | /usr/bin/sed 's/,$//')
  if [[ -n "$majors" ]]; then info_add "macOS major available, held by policy: $majors"; fi
  if [[ -z "$names" ]]; then
    info_add "macOS: no pending updates"
  else
    drift_add "macos" "macOS update pending: $names (needs a restart window)"
  fi
}

# Automatic macOS install must stay OFF on the dev host (secrets backend `cache`). On 2026-11-15 01:09
# softwareupdated ran its "tonight" install and restarted the mini at 01:11 with 12 leads working; 11 sessions
# stayed down for seven hours. Updates are applied in a planned window (`make planned-restart`, docs/recovery-drill.md
# §4), so the two keys that can end in a restart must read an explicit 0:
#   AutomaticallyInstallMacOSUpdates  the install that restarted the host
#   CriticalUpdateInstall             "security responses": the pre-Tahoe RSR path, which restarted every time
# ConfigDataInstall (XProtect and config data, Apple: no restart) and AutomaticDownload are not asserted; the
# policy is in docs/devhost-health.md §Update policy. An absent key is drift too: the OS default decides then, and
# sources disagree on what it is. A domain that cannot be read at all is skipped, never drift.
check_macos_autoinstall() {
  local backend key v
  backend=$(/usr/bin/tr -d '[:space:]' < "$BACKEND_FILE" 2>/dev/null || true)
  [[ "$backend" == "cache" ]] || return 0
  for key in AutomaticallyInstallMacOSUpdates CriticalUpdateInstall; do
    if v=$("$DEFAULTS_BIN" read "$SU_DOMAIN" "$key" 2>/dev/null); then
      v=$(printf '%s' "$v" | /usr/bin/tr -d '[:space:]')
      if [[ "$v" == "0" ]]; then info_add "macOS $key off"
      else drift_now_add "macos-$key" "macOS $key is $v, a macOS install can restart the mini mid-work (fix: sudo defaults write $SU_DOMAIN $key -bool false)"
      fi
    elif "$DEFAULTS_BIN" read "$SU_DOMAIN" >/dev/null 2>&1; then
      drift_now_add "macos-$key" "macOS $key is unset, the OS default decides and a macOS install can restart the mini mid-work (fix: sudo defaults write $SU_DOMAIN $key -bool false)"
    else
      skip_add "macOS $key (software update preferences unreadable)"
    fi
  done
}

# Tailscale version drift. The mini's client was in a blind spot that only
# became visible on 2026-08-05: it ran the STANDALONE (macsys) build, which
# `brew outdated` never saw and macOS software update never saw, while the two
# apt-managed Linux servers surfaced in their own tooling. Nothing reported that
# it sat two minor versions behind through five SSH CVEs.
#
# On 2026-08-06 that host moved to the brew tailscaled daemon precisely so its
# updates ride `brew upgrade` like everything else; the macsys app bundle is
# gone from the mini. The MacBook remains on the App Store build, which updates
# on Apple's schedule and cannot be advanced locally — so only the brew variant
# is policed against a channel; any app bundle is reported and left alone.
#
# THE INSTALLED VERSION COMES FROM THE RUNNING CLI, never from a bundle plist.
# Ask the thing that serves traffic, not the thing that happens to be on disk.
#
# It REPORTS and never applies, and the 14-day grace is what makes that
# tolerable: forcing an update on the one machine whose only access path IS
# Tailscale cost an outage and changed no version (2026-08-05).
#
# `version --daemon`, NOT `version`. Bare `tailscale version` prints the CLI
# binary's own version, and `brew upgrade tailscale` advances that binary while
# the running tailscaled keeps serving from its old inode until something
# restarts it. Measured against the CLI, this check therefore turned green the
# moment the bottle was poured and stayed green through every CVE the stale
# daemon was still exposed to — the exact blind spot the header above says this
# function exists to close, reopened one command lower down. `--daemon` prints
# `Client:` and `Daemon:`; only the second one is carrying traffic.
check_tailscale() {
  local installed latest
  [[ -n "$TAILSCALE_BIN" ]] || { skip_add "tailscale (no CLI found)"; return; }

  # The `-t<commit>` suffix (`1.102.3-t53a0d659a`) is build metadata the release
  # feed never carries, so it is stripped rather than matched. The app-bundle
  # variant answers `--daemon` too; the fallback to line 1 is for a CLI old
  # enough not to know the flag, where the CLI version is all there is.
  installed=$(ts_run version --daemon 2>/dev/null \
    | /usr/bin/awk -F': ' '/^Daemon:/{print $2}' | /usr/bin/cut -d- -f1)
  [[ -n "$installed" ]] \
    || installed=$(ts_run version 2>/dev/null | /usr/bin/head -1 | /usr/bin/tr -d ' ')
  [[ -n "$installed" ]] || { skip_add "tailscale (running version unreadable)"; return; }

  if [[ "$TAILSCALE_BIN" != "/opt/homebrew/bin/tailscale" ]]; then
    info_add "tailscale $installed ($TAILSCALE_VARIANT — updates via the App Store)"
    return
  fi

  # The same field as tailscale-upgrade.sh, the script this check's fix names.
  latest=$(/usr/bin/curl -fsS --max-time 8 "https://pkgs.tailscale.com/stable/?mode=json" 2>/dev/null \
    | "$PYTHON_BIN" -c "import json,sys; d=json.load(sys.stdin); print(d.get('TarballsVersion') or d.get('Version') or '')" 2>/dev/null) || latest=""
  [[ -n "$latest" ]] || { skip_add "tailscale (pkgs.tailscale.com unreachable)"; return; }

  if [[ "$installed" == "$latest" ]]; then
    info_add "tailscale current (daemon $installed, $TAILSCALE_VARIANT)"
  else
    # tailscale is HELD in brew-upgrade.sh, so `make brew-upgrade` deliberately
    # skips it. Naming it here would be a fix that does nothing.
    drift_add "tailscale" "tailscale daemon $installed → $latest (fix, from the MacBook: make tailscale-upgrade HOST=mini)"
  fi

  # The servers auto-update, but late or never without a word (2026-11: a release behind four security bulletins).
  local host v
  for host in homelab vps; do
    v=$(/usr/bin/ssh -o ConnectTimeout=8 -o BatchMode=yes "$host" 'tailscale version --daemon' </dev/null 2>/dev/null \
      | /usr/bin/awk -F': ' '/^Daemon:/{print $2}' | /usr/bin/cut -d- -f1 || true)  # ssh 255 under pipefail would end the whole run
    if [[ -z "$v" ]]; then skip_add "tailscale on $host (unreachable)"
    elif [[ "$v" != "$latest" ]]; then drift_add "tailscale-$host" "tailscale on $host $v → $latest (fix, from the MacBook: make tailscale-upgrade HOST=$host)"
    fi
  done
}

# The Herdr core, read-only: the installed `hc` against the release feed's latest. Attended, never applied: the update
# is the owner's, by hand, in a quiet window (docs/herdr-core.md §Updates; hooks/herdr-core-guard.ts denies it to agents),
# and a wrong restart ends every program in the core's terminals. The desktop app is info only: it updates itself.
# Same grace as every other key, so a fresh release is named in the msg and pages only once it has waited.
# Its own parse, not scripts/herdr-core-preflight.sh's jq: drift-check runs under launchd (no jq on its PATH) and must
# report, never fail. A renamed field reads as "no version", so the skip says so.
herdr_feed_version() {
  /usr/bin/curl -fsS --max-time 8 "$1" 2>/dev/null \
    | "$PYTHON_BIN" -c "import json,sys; print(json.load(sys.stdin).get('version') or '')" 2>/dev/null
}
# True when $1 is an older version than $2. sort -V orders them numerically (0.1.9 before 0.1.23).
herdr_older() {
  [[ "$1" != "$2" && "$(printf '%s\n%s\n' "$1" "$2" | /usr/bin/sort -V | /usr/bin/head -1)" == "$1" ]]
}
check_herdr() {
  local installed latest app_v app_latest
  installed=$("$HC_BIN" --version 2>/dev/null | /usr/bin/awk '{print $2}') || installed=""
  if [[ -z "$installed" ]]; then
    skip_add "herdr-core (hc --version unreadable)"
  else
    latest=$(herdr_feed_version https://releases.herdr.dev/core/latest.json) || latest=""
    if [[ -z "$latest" ]]; then skip_add "herdr-core (releases.herdr.dev unreachable or no version)"
    elif [[ "$installed" == "$latest" ]]; then info_add "herdr-core current ($installed)"
    elif herdr_older "$installed" "$latest"; then drift_add "herdr-core" "herdr-core $installed → $latest (attended: make herdr-core-update in a quiet window from a core terminal, the herdr-core guard denies agents)"
    else info_add "herdr-core $installed ahead of the feed $latest"
    fi
  fi

  [[ -f "$APP_PLIST" ]] || { skip_add "herdr app (not installed)"; return; }
  app_v=$("$PLUTIL_BIN" -extract CFBundleShortVersionString raw "$APP_PLIST" 2>/dev/null) || app_v=""
  [[ -n "$app_v" ]] || { skip_add "herdr app (version unreadable)"; return; }
  app_latest=$(herdr_feed_version https://releases.herdr.dev/app/latest.json) || app_latest=""
  if [[ -z "$app_latest" ]]; then skip_add "herdr app (releases.herdr.dev unreachable or no version)"
  elif [[ "$app_v" == "$app_latest" ]]; then info_add "herdr app current ($app_v)"
  elif herdr_older "$app_v" "$app_latest"; then info_add "herdr app $app_v → $app_latest (updates itself, not drift: docs/herdr-core.md §What it costs)"
  else info_add "herdr app $app_v ahead of the feed $app_latest"
  fi
}

# Power/boot posture of the dev host (secrets backend `cache`; the MacBook is not unattended).
# After a power cut the mini only comes back by itself with `autorestart` on, and only
# serves anything after a reboot with automatic login on (`make lock-at-boot-setup`).
# Both are plain host settings that nothing else asserts, so a reset is otherwise silent.
# A command that cannot be read is skipped, never drift.
check_power_posture() {
  local backend ar al
  backend=$(/usr/bin/tr -d '[:space:]' < "$BACKEND_FILE" 2>/dev/null || true)
  [[ "$backend" == "cache" ]] || return 0
  ar=$("$PMSET_BIN" -g custom 2>/dev/null | /usr/bin/awk '/^ *autorestart /{print $2; exit}') || ar=""
  if [[ -z "$ar" ]]; then skip_add "autorestart (pmset unreadable)"
  elif [[ "$ar" != "1" ]]; then drift_add "autorestart" "pmset autorestart is $ar, the mini will not power itself on after a power cut (fix: sudo pmset -a autorestart 1)"
  else info_add "autorestart on"
  fi
  al=$("$SYSADMINCTL_BIN" -autologin status 2>&1) || al=""
  if [[ -z "$al" ]]; then skip_add "autologin (sysadminctl unreadable)"
  elif [[ "$al" == *"Automatic login user"* ]]; then info_add "autologin on"
  else drift_add "autologin" "automatic login is off, a reboot leaves the mini at the login window (fix: make lock-at-boot-setup)"
  fi
}

# --- Run ---------------------------------------------------------------------
check_pinned_commit  collie       AltanS/collie             "$(makefile_var COLLIE_REF)"      "bump COLLIE_REF + COLLIE_VERSION, then make collie-setup"
check_pinned_version xcaddy       caddyserver/xcaddy        "$(makefile_var XCADDY_VERSION)"  "bump XCADDY_VERSION, then make caddy-dns-build"
check_pinned_version caddy-dns    caddy-dns/cloudflare      "$(makefile_var CADDY_DNS_MODULE_VERSION)" "bump CADDY_DNS_MODULE_VERSION, then make caddy-dns-build"
check_brew
check_macos
check_macos_autoinstall
check_tailscale
check_herdr
check_power_posture

# --- Age grace ---------------------------------------------------------------
# first-seen is rewritten each run: entries for keys that are no longer drifted
# are dropped, so resolving a drift resets its clock. Keyed on the COMPONENT,
# never the version — keying on the version would let a fast-releasing upstream
# reset the clock to zero forever and the grace would never expire.
/bin/mkdir -p "$STATE_DIR" 2>/dev/null || true
/bin/rm -f "$STATE_DIR/macos-window-signal" 2>/dev/null || true

# --findings reads the state its ages come from. A first-seen it cannot read or write, or a state dir it cannot
# write, would age every drift 0 and file nothing without a word, so it fails before any line is printed.
probe_state_ok() {
  [[ -w "$STATE_DIR" ]] || return 1
  [[ -e "$FIRST_SEEN_FILE" ]] || return 0
  [[ -f "$FIRST_SEEN_FILE" && -r "$FIRST_SEEN_FILE" && -w "$FIRST_SEEN_FILE" ]]
}
if (( FINDINGS )) && ! probe_state_ok; then
  echo "drift-findings: cannot read or write the drift state under $STATE_DIR, so no ages to report" >&2
  exit 1
fi
NEW_FIRST_SEEN=""
STALE=""
FRESH=""
WAITING=""
STALE_AGED=""

while IFS=$'\t' read -r key desc; do
  [[ -n "$key" ]] || continue
  seen=""
  if [[ -f "$FIRST_SEEN_FILE" ]]; then
    seen=$(/usr/bin/awk -F'\t' -v k="$key" '$1==k {print $2}' "$FIRST_SEEN_FILE" | /usr/bin/head -1)
  fi
  [[ -n "$seen" ]] || seen="$NOW"
  NEW_FIRST_SEEN="${NEW_FIRST_SEEN}${key}	${seen}
"
  age_d=$(( (NOW - seen) / 86400 ))
  if (( age_d >= DRIFT_GRACE_DAYS )) || /usr/bin/grep -qxF -- "$key" < <(printf '%s' "$IMMEDIATE_KEYS"); then
    STALE_KEYS="${STALE_KEYS}${key}
"
    if (( age_d >= DRIFT_GRACE_DAYS )); then
      STALE_AGED="${STALE_AGED}${key}	${age_d}
"
    fi
    if [[ "$key" == macos ]]; then
      # Waiting for the owner's restart window (install is off by policy): reported, never a page or a signal.
      WAITING="${WAITING}${desc} [${age_d}d]
"
    else
      STALE="${STALE}${desc} [${age_d}d]
"
    fi
  else
    FRESH="${FRESH}${desc} [${age_d}d]
"
  fi
done <<EOF
$DRIFTED
EOF

printf '%s' "$NEW_FIRST_SEEN" >"$FIRST_SEEN_FILE" 2>/dev/null || true

# --- Report ------------------------------------------------------------------
join_lines() { printf '%s' "$1" | /usr/bin/grep -v '^$' | /usr/bin/tr '\n' ';' | /usr/bin/sed 's/;$//; s/;/; /g'; }

stale_n=$(printf '%s' "$STALE" | /usr/bin/grep -c . || true)
fresh_n=$(printf '%s' "$FRESH" | /usr/bin/grep -c . || true)
skip_n=$(printf '%s' "$SKIPPED" | /usr/bin/grep -c . || true)
wait_n=$(printf '%s' "$WAITING" | /usr/bin/grep -c . || true)

summary=""
(( stale_n > 0 )) && summary="STALE: $(join_lines "$STALE")"
if (( fresh_n > 0 )); then
  [[ -n "$summary" ]] && summary="$summary | "
  summary="${summary}drifting: $(join_lines "$FRESH")"
fi
if (( wait_n > 0 )); then
  [[ -n "$summary" ]] && summary="$summary | "
  summary="${summary}waiting for a restart window: $(join_lines "$WAITING")"
fi
if (( skip_n > 0 )); then
  [[ -n "$summary" ]] && summary="$summary | "
  summary="${summary}skipped: $(join_lines "$SKIPPED")"
fi
[[ -n "$summary" ]] || summary="everything current"

# The informational line is for a human reading the terminal, not for the push
# msg — Kuma truncates, and the drift itself is what belongs in the alert.
echo "  drift-check ($("$DATE_BIN" '+%Y-%m-%d %H:%M'))"
printf '%s' "$INFO" | /usr/bin/grep -v '^$' | /usr/bin/sed 's/^/    · /' || true
if (( fresh_n > 0 )); then printf '%s' "$FRESH" | /usr/bin/grep -v '^$' | /usr/bin/sed 's/^/    ~ /'; fi
if (( stale_n > 0 )); then printf '%s' "$STALE" | /usr/bin/grep -v '^$' | /usr/bin/sed 's/^/    ✗ /'; fi
if (( wait_n > 0 )); then printf '%s' "$WAITING" | /usr/bin/grep -v '^$' | /usr/bin/sed 's/^/    … /'; fi
if (( skip_n > 0 )); then printf '%s' "$SKIPPED" | /usr/bin/grep -v '^$' | /usr/bin/sed 's/^/    ? /'; fi

# Only two classes are filed: a lead applies each unattended, and the evidence names the command. tailscale (Touch ID),
# macos (restart window), herdr-core (the core guard) and the caddy pins (a reviewed bump) stay report-only.
findings_for_factory() {
  local key age evidence
  while IFS=$'\t' read -r key age; do
    [[ -n "$key" ]] || continue
    case "$key" in
      brew-upgrade) evidence="make brew-upgrade-dry, then make brew-upgrade in a quiet hour (factory read flow)" ;;
      collie) evidence="COLLIE_UPGRADE_YES=1 make collie-upgrade, read the scope it prints" ;;
      *) continue ;;
    esac
    printf 'FACTORY-FINDING {"key":"mini-%s","repo":"dotfiles","figure":{"value":%s,"unit":"days"},"fixed":{"op":"<=","value":0},"evidence":"%s"}\n' \
      "$key" "$age" "$evidence"
  done <<EOF
$STALE_AGED
EOF
}
# --findings: the probe's output. The factory reads only the prefixed lines, so the report above is ignored by it.
if (( FINDINGS )); then
  findings_for_factory
  exit 0
fi

# The push URL file is optional and its absence is silent — same contract as the
# collie and secrets monitors. A machine that never wired this must not fail.
push_rc=0
if (( NO_PUSH )); then
  : # --no-push: report only, requested by an on-demand caller
elif [[ -f "$PUSH_URL_FILE" ]]; then
  url=$(kuma_resolve_push_url "${DRIFT_PUSH_URL:-}" "$PUSH_URL_FILE") || url=""
  if [[ -n "$url" ]]; then
    if (( stale_n > 0 )); then
      kuma_push "$url" down "$summary" || push_rc=$?
    else
      kuma_push "$url" up "$summary" || push_rc=$?
    fi
  fi
fi

(( stale_n == 0 )) && (( push_rc == 0 ))
