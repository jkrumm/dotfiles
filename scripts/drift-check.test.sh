#!/usr/bin/env bash
# drift-check.test — hermetic regression suite for scripts/drift-check.sh.
#
# Runs the real script from a SANDBOX COPY (scripts/ + lib/) whose host-absolute
# paths (the brew tailscaled, the app bundle, /usr/bin/ssh and /usr/bin/curl) are
# rewritten to scratch stubs; the script under test is not modified. git, brew,
# defaults, pmset, sysadminctl and date are injected through the script's own
# *_BIN variables; HOME, state dir and Makefile are scratch. Time is a stub
# (NOW is fixed), so the age-grace maths is exact and nothing reads the clock.
#
# Asserted: the drift / skipped / info classification per check, the 14-day
# grace boundary (>= is stale, keyed on the component, resolved entries
# dropped), and the Kuma push the run ends in: status up|down, the exact
# summary msg, and the exit code (a failed push fails the run too).
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$HERE/drift-check.sh"
[ -f "$SRC" ] || { echo "✗ $SRC not found"; exit 1; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/drift-check-test.XXXXXX") || exit 1
trap 'rm -rf "$TMP"' EXIT

fails=0
ok()  { echo "  ✓ $1"; }
bad() { echo "  ✗ $1"; fails=$((fails + 1)); }
assert_eq() {
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — got '$2', want '$3'"; fi
}
assert_contains() {
  if [[ "$2" == *"$3"* ]]; then ok "$1"; else bad "$1 — missing '$3' in: $2"; fi
}
assert_not_contains() {
  if [[ "$2" != *"$3"* ]]; then ok "$1"; else bad "$1 — unexpected '$3' in: $2"; fi
}

ST="$TMP/st"; BIN="$TMP/bin"; SB="$TMP/sandbox"; TS="$TMP/ts"
export ST
mkdir -p "$BIN" "$SB/scripts/lib" "$TS"
NOW=1800000000
DAY=86400

# Sandbox copy of the script and its libs, host paths -> scratch.
rewrite() {
  sed -e "s|-S /var/run/tailscaled.socket|-f $TS/sock|g" \
      -e "s|/var/run/tailscaled.socket|$TS/sock|g" \
      -e "s|/opt/homebrew/bin/tailscale|$TS/tailscale|g" \
      -e "s|/Applications/Tailscale.app/Contents/MacOS/Tailscale|$TS/app|g" \
      -e "s|/usr/bin/ssh|$BIN/ssh|g" \
      -e "s|/usr/bin/curl|$BIN/curl|g" \
      "$1" > "$2"
}
rewrite "$SRC" "$SB/scripts/drift-check.sh"
for l in kuma-push github-tags tailscale-cli; do rewrite "$HERE/lib/$l.sh" "$SB/scripts/lib/$l.sh"; done

cat > "$BIN/date" <<EOF
#!/bin/sh
if [ "\$1" = "-u" ]; then echo $NOW; else echo "2027-01-15 08:00"; fi
EOF
cat > "$BIN/git" <<'EOF'
#!/bin/sh
# git ls-remote --tags https://github.com/<owner>/<repo>
f="$ST/tags/$(echo "${3#https://github.com/}" | tr / _)"
[ -f "$ST/git_fail" ] && exit 128
[ -f "$f" ] || exit 128
cat "$f"
EOF
cat > "$BIN/brew" <<'EOF'
#!/bin/sh
[ -f "$ST/brew_fail" ] && exit 1
if [ "$2" = "--cask" ]; then cat "$ST/brew_casks"; else cat "$ST/brew_outdated"; fi
EOF
# defaults read <domain> [key]: the two auto-install keys come from $ST/<key> (absent file = key unset),
# a bare domain read answers unless $ST/defaults_domain_fail, RecommendedUpdates from defaults_out.
cat > "$BIN/defaults" <<'EOF'
#!/bin/sh
case "$3" in
  AutomaticallyInstallMacOSUpdates|CriticalUpdateInstall)
    [ -f "$ST/defaults_domain_fail" ] && exit 1
    [ -f "$ST/$3" ] || exit 1
    cat "$ST/$3"; exit 0 ;;
  "") [ -f "$ST/defaults_domain_fail" ] && exit 1; echo "{ }"; exit 0 ;;
esac
[ -f "$ST/defaults_none" ] && exit 1
cat "$ST/defaults_out"
EOF
# The factory CLI on PATH: records its argv one per line, then a marker, so a test can prove no call was made; fails when $ST/factory_fail exists.
cat > "$BIN/factory" <<'EOF'
#!/bin/sh
[ -f "$ST/factory_fail" ] && exit 1
for a in "$@"; do printf '%s\n' "$a"; done >> "$ST/factory.log"
printf -- '--end--\n' >> "$ST/factory.log"
EOF
cat > "$BIN/pmset" <<'EOF'
#!/bin/sh
[ -f "$ST/pmset_fail" ] && exit 1
cat "$ST/pmset_out"
EOF
cat > "$BIN/sysadminctl" <<'EOF'
#!/bin/sh
cat "$ST/autologin_out"
EOF
cat > "$TS/tailscale" <<'EOF'
#!/bin/sh
case "$*" in
  *--daemon*) if [ -f "$ST/ts_daemon" ]; then cat "$ST/ts_daemon"; fi ;;
  *) cat "$ST/ts_plain" ;;
esac
EOF
# curl: the release-feed lookup, or the Kuma push (recorded one arg per line).
cat > "$BIN/curl" <<'EOF'
#!/bin/sh
case "$*" in
  *mode=json*)
    [ -f "$ST/ts_feed_fail" ] && exit 22
    cat "$ST/ts_feed" ;;
  *releases.herdr.dev/core/latest.json*) [ -f "$ST/herdr_feed_fail" ] && exit 22; cat "$ST/herdr_core_feed" ;;
  *releases.herdr.dev/app/latest.json*) [ -f "$ST/herdr_feed_fail" ] && exit 22; cat "$ST/herdr_app_feed" ;;
  *)
    [ -f "$ST/push_fail" ] && exit 22
    for a in "$@"; do printf '%s\n' "$a"; done > "$ST/push.log" ;;
esac
EOF
# hc --version: the installed core, from $ST/hc_version (absent = no readable version)
cat > "$BIN/hc" <<'EOF'
#!/bin/sh
[ -f "$ST/hc_version" ] && cat "$ST/hc_version"
EOF
# plutil -extract CFBundleShortVersionString raw <plist>: the app's version, from $ST/app_version
cat > "$BIN/plutil" <<'EOF'
#!/bin/sh
[ -f "$ST/app_version" ] && cat "$ST/app_version"
EOF
cat > "$BIN/ssh" <<'EOF'
#!/bin/sh
# ssh -o .. -o .. <host> '<cmd>'
[ -f "$ST/ssh_$5.down" ] && exit 255
cat "$ST/ssh_$5"
EOF
chmod +x "$BIN"/* "$TS/tailscale"

export HOME="$TMP/home"
export PATH="$BIN:/usr/bin:/bin:/usr/sbin:/sbin"
unset TAILSCALE_BIN TAILSCALE_SOCKET DRIFT_PUSH_URL
export DOTFILES_DIR="$TMP/dotfiles"
export DRIFT_MAKEFILE="$TMP/Makefile"
export GIT_BIN="$BIN/git" BREW_BIN="$BIN/brew" DATE_BIN="$BIN/date"
export DEFAULTS_BIN="$BIN/defaults" PMSET_BIN="$BIN/pmset" SYSADMINCTL_BIN="$BIN/sysadminctl"
PYTHON_BIN=$(command -v python3); export PYTHON_BIN
export DRIFT_STATE_DIR="$TMP/state" BREW_UPGRADE_STAMP="$TMP/brew-stamp"
export DRIFT_PUSH_URL_FILE="$TMP/push-url" BACKEND_FILE="$TMP/backend"
export HC_BIN="$BIN/hc" PLUTIL_BIN="$BIN/plutil" APP_PLIST="$TMP/Info.plist"

COLLIE_SHA=aaaaaaa1111111111111111111111111111111aa
touch_age() {  # $1 file, $2 age in days relative to NOW
  python3 -c 'import os,sys; t=int(sys.argv[2]); os.utime(sys.argv[1], (t, t))' "$1" $((NOW - $2 * DAY))
}
tags() {  # $1 owner_repo, then lines
  local f=$1; shift; printf '%s\n' "$@" > "$ST/tags/$f"
}

# reset (ts_current is defined below, called at run time): everything current, push configured, not the dev host.
reset() {
  rm -rf "$ST" "$HOME" "$DRIFT_STATE_DIR" "$BREW_UPGRADE_STAMP" "$TS/sock" "$TS/app" "$BACKEND_FILE"
  mkdir -p "$ST/tags" "$HOME" "$DRIFT_STATE_DIR"
  printf 'COLLIE_REF := %s\nXCADDY_VERSION ?= v0.4.2 # c\nCADDY_DNS_MODULE_VERSION = v0.0.3\n' "$COLLIE_SHA" > "$DRIFT_MAKEFILE"
  tags AltanS_collie "1111111111111111111111111111111111111111	refs/tags/v0.21.0" \
    "2222222222222222222222222222222222222222	refs/tags/v0.22.0" \
    "$COLLIE_SHA	refs/tags/v0.22.0^{}" \
    "3333333333333333333333333333333333333333	refs/tags/v0.23.0-rc1"
  tags caddyserver_xcaddy "4444444444444444444444444444444444444444	refs/tags/v0.4.1" \
    "5555555555555555555555555555555555555555	refs/tags/v0.4.2"
  tags caddy-dns_cloudflare "6666666666666666666666666666666666666666	refs/tags/v0.0.3"
  printf 'a\nb\n' > "$ST/brew_outdated"; printf 'c\n' > "$ST/brew_casks"
  : > "$BREW_UPGRADE_STAMP"; touch_age "$BREW_UPGRADE_STAMP" 1
  touch "$ST/defaults_none"
  printf '0\n' > "$ST/AutomaticallyInstallMacOSUpdates"; printf '0\n' > "$ST/CriticalUpdateInstall"
  : > "$ST/pmset_out"; : > "$ST/autologin_out"; : > "$ST/ts_plain"; : > "$ST/ts_feed"
  echo "https://kuma.example.com/api/push/abc" > "$DRIFT_PUSH_URL_FILE"
  ts_current
  herdr_current
  : > "$APP_PLIST"
}
# Dev-host tailscale in the brew variant, all three nodes current.
ts_current() {
  : > "$TS/sock"
  printf 'Client: 1.102.3\nDaemon: 1.102.3-t53a0d659a\n' > "$ST/ts_daemon"
  printf '{"TarballsVersion":"1.102.3"}\n' > "$ST/ts_feed"
  printf 'Client: 1.102.3\nDaemon: 1.102.3\n' > "$ST/ssh_homelab"
  printf 'Client: 1.102.3\nDaemon: 1.102.3\n' > "$ST/ssh_vps"
}
# Herdr core hc 0.1.23 and app 0.1.21, both current against the feeds.
herdr_current() {
  printf 'hc 0.1.23\n' > "$ST/hc_version"
  printf '{"version":"0.1.23"}\n' > "$ST/herdr_core_feed"
  printf '{"version":"0.1.21"}\n' > "$ST/herdr_app_feed"
  printf '0.1.21\n' > "$ST/app_version"
}
first_seen() {  # lines "key<TAB>days-ago"
  local line
  : > "$DRIFT_STATE_DIR/first-seen"
  for line in "$@"; do
    printf '%s\t%s\n' "${line%%:*}" $((NOW - ${line##*:} * DAY)) >> "$DRIFT_STATE_DIR/first-seen"
  done
}

OUT=""; RC=0
run() { RC=0; OUT=$(/bin/bash "$SB/scripts/drift-check.sh" "$@" 2>&1) || RC=$?; }
push_status() { sed -n 's/^status=//p' "$ST/push.log" 2>/dev/null; }
push_msg()    { sed -n 's/^msg=//p' "$ST/push.log" 2>/dev/null; }
pushed()      { [ -f "$ST/push.log" ] && echo yes || echo no; }

echo "usage"
reset; run --bogus
assert_eq "unknown flag exits 1" "$RC" 1
assert_contains "usage printed" "$OUT" "usage: drift-check.sh [--no-push]"

echo "everything current"
reset; run
assert_eq "exit 0" "$RC" 0
assert_eq "push status up" "$(push_status)" up
assert_eq "summary" "$(push_msg)" "everything current"
assert_contains "pinned commit peeled from the annotated tag" "$OUT" "· collie current (v0.22.0)"
assert_contains "version pins compared by tag" "$OUT" "· xcaddy current (v0.4.2)"
assert_contains "prerelease tags are ignored" "$OUT" "· caddy-dns current (v0.0.3)"
assert_contains "brew counts ride along" "$OUT" "· brew: 2 outdated (1 cask)"
assert_contains "brew-upgrade age is info" "$OUT" "· brew-upgrade 1d ago"
assert_contains "no pending macOS update" "$OUT" "· macOS: no pending updates"

echo "pinned commit / version drift and the grace clock"
reset; printf 'COLLIE_REF := bbbbbbb2222222222222222222222222222222bb\nXCADDY_VERSION = v0.4.1\nCADDY_DNS_MODULE_VERSION = v0.0.3\n' > "$DRIFT_MAKEFILE"
run
assert_eq "fresh drift does not page: exit 0" "$RC" 0
assert_eq "fresh drift pushes up" "$(push_status)" up
assert_contains "commit drift names latest tag, short pin and fix" "$(push_msg)" "drifting: collie → v0.22.0 (pin bbbbbbb, fix: bump COLLIE_REF + COLLIE_VERSION, then make collie-setup) [0d]"
assert_contains "version drift names pin -> latest" "$(push_msg)" "xcaddy v0.4.1 → v0.4.2 (fix: bump XCADDY_VERSION, then make caddy-dns-build) [0d]"
assert_not_contains "no STALE section yet" "$(push_msg)" "STALE"
assert_contains "first-seen records the component at NOW" "$(cat "$DRIFT_STATE_DIR/first-seen")" "collie	$NOW"

first_seen collie:13 xcaddy:14 gone:99
run
assert_eq "13d is still inside the grace" "$(printf '%s' "$(push_msg)" | grep -c 'drifting: collie')" 1
assert_contains "14d is stale (>=)" "$(push_msg)" "STALE: xcaddy v0.4.1 → v0.4.2 (fix: bump XCADDY_VERSION, then make caddy-dns-build) [14d]"
assert_eq "one stale entry pages: status down" "$(push_status)" down
assert_eq "one stale entry: exit 1" "$RC" 1
assert_contains "stale and fresh are joined with ' | '" "$(push_msg)" "[14d] | drifting: collie"
assert_contains "terminal report marks stale with ✗" "$OUT" "✗ xcaddy v0.4.1"
assert_contains "clock survives across runs, keyed on component" "$(cat "$DRIFT_STATE_DIR/first-seen")" "collie	$((NOW - 13 * DAY))"
assert_not_contains "resolved/unknown keys are dropped from first-seen" "$(cat "$DRIFT_STATE_DIR/first-seen")" "gone"

first_seen collie:20 xcaddy:15
run
assert_contains "several stale entries are joined with '; '" "$(push_msg)" "[20d]; xcaddy"

echo "skips never page"
reset; touch "$ST/git_fail"; run
assert_eq "github down: exit 0" "$RC" 0
assert_eq "github down: push up" "$(push_status)" up
assert_eq "github down: every pin skipped" "$(push_msg)" "skipped: collie (github unreachable); xcaddy (github unreachable); caddy-dns (github unreachable)"
reset; printf 'XCADDY_VERSION = v0.4.2\n' > "$DRIFT_MAKEFILE"; run
assert_contains "unreadable pin is skipped, not drifted" "$(push_msg)" "collie (pin unreadable in Makefile)"
reset; tags caddy-dns_cloudflare "6666666666666666666666666666666666666666	refs/tags/v0.1.0-rc1"; run
assert_contains "only-prerelease tags: skipped, never drift" "$(push_msg)" "skipped: caddy-dns ("

echo "brew"
reset; BREW_BIN="$TMP/nope" run; BREW_BIN="$BIN/brew"
assert_contains "brew missing is skipped" "$(push_msg)" "brew (not installed)"
reset; touch "$ST/brew_fail"; run
assert_contains "brew outdated failure is skipped" "$(push_msg)" "brew (outdated query failed)"
reset; rm -f "$BREW_UPGRADE_STAMP"; run
assert_contains "never-run upgrader is drift" "$(push_msg)" "drifting: brew-upgrade has never run (fix: make brew-upgrade)"
assert_eq "never-run is fresh at first sight: up" "$(push_status)" up
reset; touch_age "$BREW_UPGRADE_STAMP" 30; run
assert_contains "age == max is still fine" "$OUT" "· brew-upgrade 30d ago"
assert_eq "age == max is current" "$(push_msg)" "everything current"
reset; touch_age "$BREW_UPGRADE_STAMP" 31; run
assert_contains "age > max is drift" "$(push_msg)" "brew-upgrade 31d ago (max 30d, fix: make brew-upgrade)"
reset; touch_age "$BREW_UPGRADE_STAMP" 31; BREW_UPGRADE_MAX_AGE_DAYS=60 run
assert_eq "max age is overridable" "$(push_msg)" "everything current"
reset; touch_age "$BREW_UPGRADE_STAMP" 31; first_seen brew-upgrade:16; run
assert_eq "stale brew-upgrade pages" "$(push_status)" down

echo "macOS"
reset; rm "$ST/defaults_none"
cat > "$ST/defaults_out" <<'EOF'
(
        {
        "Display Name" = "macOS Tahoe 26.6.1";
        Identifier = "MSU_UPDATE_26.6.1_patch";
    },
        {
        "Display Name" = "macOS Tahoe 27";
        Identifier = "MSU_UPDATE_27_major";
    }
)
EOF
run
assert_eq "pending patch is drift, up while fresh" "$(push_status)" up
assert_eq "major is held by policy, patch is flagged" "$(push_msg)" "drifting: macOS update pending: macOS Tahoe 26.6.1 (needs a restart window) [0d]"
assert_contains "major is reported as info only" "$OUT" "macOS major available, held by policy: macOS Tahoe 27"
reset; rm "$ST/defaults_none"
printf '(\n  {\n  "Display Name" = "macOS Tahoe 27";\n  Identifier = "MSU_UPDATE_27_major";\n },\n)\n' > "$ST/defaults_out"; run
assert_eq "a major alone never drifts" "$(push_msg)" "everything current"

echo "automatic macOS install (dev host only)"
dev() {
  reset; printf 'cache\n' > "$BACKEND_FILE"
  printf 'autorestart 1\n' > "$ST/pmset_out"; printf 'Automatic login user: dev\n' > "$ST/autologin_out"
}
dev; run
assert_eq "both keys 0: clean" "$(push_msg)" "everything current"
assert_contains "auto install off is info" "$OUT" "· macOS AutomaticallyInstallMacOSUpdates off"
assert_contains "critical update install off is info" "$OUT" "· macOS CriticalUpdateInstall off"
dev; printf '1\n' > "$ST/AutomaticallyInstallMacOSUpdates"; run
assert_eq "auto install on pages at first sight (no grace): down" "$(push_status)" down
assert_eq "auto install on: exit 1" "$RC" 1
assert_contains "auto install on is STALE with the fix" "$(push_msg)" "STALE: macOS AutomaticallyInstallMacOSUpdates is 1, a macOS install can restart the mini mid-work (fix: sudo defaults write /Library/Preferences/com.apple.SoftwareUpdate AutomaticallyInstallMacOSUpdates -bool false) [0d]"
assert_not_contains "the other key stays clean" "$(push_msg)" "CriticalUpdateInstall is"
dev; printf '1\n' > "$ST/CriticalUpdateInstall"; run
assert_contains "critical update install on is drift too" "$(push_msg)" "macOS CriticalUpdateInstall is 1"
assert_eq "critical update install on: down" "$(push_status)" down
dev; rm "$ST/AutomaticallyInstallMacOSUpdates"; run
assert_contains "an unset key is drift (the OS default decides)" "$(push_msg)" "AutomaticallyInstallMacOSUpdates is unset"
dev; touch "$ST/defaults_domain_fail"; run
assert_eq "an unreadable domain is skipped, never drift: up" "$(push_status)" up
assert_contains "unreadable domain named" "$(push_msg)" "macOS AutomaticallyInstallMacOSUpdates (software update preferences unreadable)"
reset; printf 'op\n' > "$BACKEND_FILE"; printf '1\n' > "$ST/AutomaticallyInstallMacOSUpdates"; run
assert_eq "not the dev host: the setting is not asserted" "$(push_msg)" "everything current"
dev; printf '1\n' > "$ST/AutomaticallyInstallMacOSUpdates"; run --no-push
assert_eq "--no-push still exits 1 on auto install" "$RC" 1

echo "a pending macOS update is a report line: never a factory call, never a page"
SAFARI_261='(\n  {\n  "Display Name" = "Safari 26.1";\n  Identifier = "MSU_UPDATE_26.1_patch";\n },\n)\n'
pend() { dev; rm "$ST/defaults_none"; printf "$SAFARI_261" > "$ST/defaults_out"; }
nsignals() { if [ -f "$ST/factory.log" ]; then grep -c -- '--end--' "$ST/factory.log" || true; else echo 0; fi; }
pend; first_seen macos:14; run
assert_eq "14d pending: up" "$(push_status)" up
assert_eq "14d pending: exit 0" "$RC" 0
assert_eq "14d: no factory call" "$(nsignals)" 0
assert_contains "14d: the msg names the wait" "$(push_msg)" "waiting for a restart window: macOS update pending: Safari 26.1 (needs a restart window) [14d]"
pend; rm -f "$ST/factory.log"; first_seen macos:30; run
assert_eq "pending update at 30 days files nothing" "$(nsignals)" 0
assert_eq "30d pending: up" "$(push_status)" up
assert_eq "30d pending: exit 0" "$RC" 0
assert_contains "30d: the msg names the wait" "$(push_msg)" "waiting for a restart window: macOS update pending: Safari 26.1 (needs a restart window) [30d]"
assert_not_contains "30d: it is not STALE" "$(push_msg)" "STALE"
assert_contains "30d: the terminal report names the wait" "$OUT" "… macOS update pending: Safari 26.1 (needs a restart window) [30d]"
assert_not_contains "30d: the terminal reports no filing" "$OUT" "filed"
pend; printf 'Safari 26.1\n' > "$DRIFT_STATE_DIR/macos-window-signal"; first_seen macos:20; run
assert_eq "a leftover stamp is deleted on the next run" "$([ -e "$DRIFT_STATE_DIR/macos-window-signal" ] && echo yes || echo no)" no

echo "a pending macOS update never pages, whatever its age"
pend; first_seen macos:19 xcaddy:15
printf 'COLLIE_REF := bbbbbbb2222222222222222222222222222222bb\nXCADDY_VERSION = v0.4.1\nCADDY_DNS_MODULE_VERSION = v0.0.3\n' > "$DRIFT_MAKEFILE"; run
assert_eq "a pin stale 14d+ still pushes down beside a pending macOS update" "$(push_status)" down
assert_contains "the stale pin is STALE, the pending update is not" "$(push_msg)" "STALE: xcaddy v0.4.1 → v0.4.2 (fix: bump XCADDY_VERSION, then make caddy-dns-build) [15d] | "
assert_contains "the pending update is still named" "$(push_msg)" "waiting for a restart window: macOS update pending"
pend; printf '1\n' > "$ST/AutomaticallyInstallMacOSUpdates"; first_seen macos:19; run
assert_eq "an IMMEDIATE key still pushes down beside a pending macOS update" "$(push_status)" down
assert_contains "auto install on is STALE" "$(push_msg)" "STALE: macOS AutomaticallyInstallMacOSUpdates is 1"

echo "tailscale"
reset; rm "$TS/sock"; run
assert_contains "no CLI is skipped" "$(push_msg)" "tailscale (no CLI found)"
reset; run
assert_eq "all nodes current" "$(push_msg)" "everything current"
assert_contains "build suffix stripped, brew variant named" "$OUT" "tailscale current (daemon 1.102.3, tailscaled (brew, open source))"
reset; ts_current; printf 'Client: 1.102.3\nDaemon: 1.100.0-tdead\n' > "$ST/ts_daemon"; run
assert_contains "stale daemon is drift, measured on the DAEMON not the CLI" "$(push_msg)" "tailscale daemon 1.100.0 → 1.102.3 (fix, from the MacBook: make tailscale-upgrade HOST=mini)"
reset; ts_current; rm "$ST/ts_daemon"; printf '1.102.3 \n  other\n' > "$ST/ts_plain"; run
assert_contains "old CLI without --daemon falls back to line 1" "$OUT" "tailscale current (daemon 1.102.3"
reset; ts_current; rm "$ST/ts_daemon"; : > "$ST/ts_plain"; run
assert_contains "unreadable version is skipped" "$(push_msg)" "tailscale (running version unreadable)"
reset; ts_current; touch "$ST/ts_feed_fail"; run
assert_contains "feed unreachable is skipped" "$(push_msg)" "tailscale (pkgs.tailscale.com unreachable)"
reset; ts_current; printf 'Daemon: 1.099.0\n' > "$ST/ssh_homelab"; printf "no daemon line\n" > "$ST/ssh_vps"; run
assert_contains "server behind is its own drift key" "$(push_msg)" "tailscale on homelab 1.099.0 → 1.102.3 (fix, from the MacBook: make tailscale-upgrade HOST=homelab)"
assert_contains "server answering without a Daemon line is skipped, not drift" "$(push_msg)" "tailscale on vps (unreachable)"
reset; ts_current; touch "$ST/ssh_homelab.down"; run
assert_contains "a server that does not answer ssh (255) is skipped and the run goes on" "$(push_msg)" "tailscale on homelab (unreachable)"
reset; rm "$TS/sock"; printf 'Client: 1.50.0\nDaemon: 1.50.0\n' > "$ST/ts_daemon"; cp "$TS/tailscale" "$TS/app"; run
assert_contains "app bundle is reported and left alone" "$OUT" "tailscale 1.50.0 (app bundle (App Store or standalone) — updates via the App Store)"
assert_eq "app bundle never drifts or consults the feed" "$(push_msg)" "everything current"

echo "power posture (dev host only)"
reset; printf 'cache\n' > "$BACKEND_FILE"
printf 'AC Power:\n autorestart 1\n sleep 0\n' > "$ST/pmset_out"
printf 'Automatic login user: dev\n' > "$ST/autologin_out"; run
assert_eq "both on" "$(push_msg)" "everything current"
assert_contains "autorestart on is info" "$OUT" "· autorestart on"
assert_contains "autologin on is info" "$OUT" "· autologin on"
reset; printf 'cache\n' > "$BACKEND_FILE"
printf 'AC Power:\n autorestart 0\n' > "$ST/pmset_out"
printf 'Automatic login is off\n' > "$ST/autologin_out"; run
assert_contains "autorestart off is drift" "$(push_msg)" "pmset autorestart is 0, the mini will not power itself on after a power cut (fix: sudo pmset -a autorestart 1)"
assert_contains "autologin off is drift" "$(push_msg)" "automatic login is off, a reboot leaves the mini at the login window (fix: make lock-at-boot-setup)"
reset; printf 'cache\n' > "$BACKEND_FILE"; touch "$ST/pmset_fail"; run
assert_contains "pmset unreadable is skipped" "$(push_msg)" "autorestart (pmset unreadable)"
assert_contains "sysadminctl unreadable is skipped" "$(push_msg)" "autologin (sysadminctl unreadable)"
reset; printf 'op\n' > "$BACKEND_FILE"; printf 'autorestart 0\n' > "$ST/pmset_out"; run
assert_eq "non-dev backend ignores power posture entirely" "$(push_msg)" "everything current"
reset; printf 'autorestart 0\n' > "$ST/pmset_out"; run
assert_eq "no backend file ignores power posture" "$(push_msg)" "everything current"

echo "herdr core and app"
reset; run
assert_eq "herdr current: everything current" "$(push_msg)" "everything current"
assert_contains "current core is info" "$OUT" "· herdr-core current (0.1.23)"
assert_contains "current app is info" "$OUT" "· herdr app current (0.1.21)"
reset; printf 'hc 0.1.21\n' > "$ST/hc_version"; printf '0.1.15\n' > "$ST/app_version"; run
assert_eq "core behind is fresh drift: exit 0" "$RC" 0
assert_eq "core behind pushes up while fresh" "$(push_status)" up
assert_contains "core behind names the attended update" "$(push_msg)" "drifting: herdr-core 0.1.21 → 0.1.23 (attended: make herdr-core-update in a quiet window from a core terminal, the herdr-core guard denies agents) [0d]"
assert_contains "core behind is a ~ line" "$OUT" "    ~ herdr-core 0.1.21 → 0.1.23"
assert_contains "app behind is info" "$OUT" "· herdr app 0.1.15 → 0.1.21"
assert_not_contains "app behind is never drift" "$(push_msg)" "herdr app"
reset; printf 'hc 0.1.21\n' > "$ST/hc_version"; first_seen herdr-core:14; run
assert_eq "core behind 14d pages" "$(push_status)" down
reset; rm "$ST/hc_version"; run
assert_contains "unreadable hc is skipped, never drift" "$(push_msg)" "skipped: herdr-core (hc --version unreadable)"
reset; touch "$ST/herdr_feed_fail"; run
assert_eq "feed unreachable: exit 0" "$RC" 0
assert_contains "feed unreachable is skipped, never drift" "$(push_msg)" "skipped: herdr-core (releases.herdr.dev unreachable or no version); herdr app (releases.herdr.dev unreachable or no version)"

reset; printf 'hc 0.1.24\n' > "$ST/hc_version"; run
assert_eq "core ahead of the feed is never drift" "$(push_msg)" "everything current"
assert_contains "core ahead of the feed is info" "$OUT" "· herdr-core 0.1.24 ahead of the feed 0.1.23"
reset; printf 'hc 0.1.9\n' > "$ST/hc_version"; run
assert_contains "versions compare numerically, not as text" "$(push_msg)" "drifting: herdr-core 0.1.9 → 0.1.23"

echo "push contract"
reset; run --no-push
assert_eq "--no-push does not push" "$(pushed)" no
assert_eq "--no-push still exits 0 when clean" "$RC" 0
assert_contains "--no-push still reports" "$OUT" "drift-check (2027-01-15 08:00)"
reset; touch "$ST/git_fail"; first_seen collie:30; run --no-push
assert_eq "--no-push with only skips exits 0" "$RC" 0
reset; printf 'COLLIE_REF = bbbbbbb\nXCADDY_VERSION = v0.4.2\nCADDY_DNS_MODULE_VERSION = v0.0.3\n' > "$DRIFT_MAKEFILE"; first_seen collie:30; run --no-push
assert_eq "--no-push with stale drift exits 1" "$RC" 1
reset; rm "$DRIFT_PUSH_URL_FILE"; run
assert_eq "no push URL file: no push" "$(pushed)" no
assert_eq "no push URL file: exit 0 (unwired machine)" "$RC" 0
reset; rm "$DRIFT_PUSH_URL_FILE"; DRIFT_PUSH_URL="https://kuma.example.com/api/push/env" run
assert_eq "URL from env without a file: no push (file gates it)" "$(pushed)" no
reset; DRIFT_PUSH_URL="https://kuma.example.com/api/push/env" run
assert_contains "env URL wins over the file" "$(cat "$ST/push.log")" "https://kuma.example.com/api/push/env"
reset; touch "$ST/push_fail"; run
assert_eq "failed push fails the run even when clean" "$RC" 1

echo "findings (the factory's hygiene probe)"
collie_drifted() { printf 'COLLIE_REF = bbbbbbb\nXCADDY_VERSION = v0.4.2\nCADDY_DNS_MODULE_VERSION = v0.0.3\n' > "$DRIFT_MAKEFILE"; }
findings_n() { printf '%s\n' "$OUT" | grep -c '^FACTORY-FINDING ' || true; }
reset; run --findings
assert_eq "clean state: exit 0" "$RC" 0
assert_eq "clean state: no finding" "$(findings_n)" 0
reset; collie_drifted; printf 'Client: 1.101.0\nDaemon: 1.101.0\n' > "$ST/ts_daemon"; printf 'hc 0.1.21\n' > "$ST/hc_version"
first_seen collie:20 tailscale:20 herdr-core:20; run --findings
assert_eq "aged drift of three classes: exit 0" "$RC" 0
assert_eq "only the collie class is filed" "$(findings_n)" 1
assert_contains "collie finding: key, repo, figure in days, fixed at 0" "$OUT" 'FACTORY-FINDING {"key":"mini-collie","repo":"dotfiles","figure":{"value":20,"unit":"days"},"fixed":{"op":"<=","value":0},'
assert_contains "collie evidence names the guarded command" "$OUT" "COLLIE_UPGRADE_YES=1 make collie-upgrade"
assert_eq "findings never push" "$(pushed)" no
reset; collie_drifted; first_seen collie:13; run --findings
assert_eq "collie drift inside the grace: no finding" "$(findings_n)" 0
reset; touch_age "$BREW_UPGRADE_STAMP" 31; first_seen brew-upgrade:20; run --findings
assert_contains "aged brew-upgrade: mini-brew-upgrade" "$OUT" '"key":"mini-brew-upgrade"'
assert_contains "brew evidence: dry run first, then the guarded upgrade" "$OUT" "make brew-upgrade-dry, then make brew-upgrade"
reset; rm -f "$DRIFT_STATE_DIR/first-seen"; mkdir "$DRIFT_STATE_DIR/first-seen"; run --findings
assert_eq "unreadable state: exit 1" "$RC" 1
assert_eq "unreadable state: no finding line" "$(findings_n)" 0

echo
if [ "$fails" -eq 0 ]; then echo "drift-check: all passed"; else echo "drift-check: $fails failed"; exit 1; fi
