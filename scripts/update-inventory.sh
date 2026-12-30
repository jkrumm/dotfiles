#!/bin/bash
# update-inventory.sh — read-only: what is pending on this Mac, and on the mini when run from the MacBook.
#
#   update-inventory.sh           this Mac; from the MacBook, then the mini over ssh
#   update-inventory.sh --local   this Mac only (what the MacBook run asks the mini for)
#
# Changes nothing. One `brew update` refreshes the index, every other brew call runs with HOMEBREW_NO_AUTO_UPDATE=1.
# The runbook that reads this is skills/upgrade-deps/machine.md. Network calls are bounded. bash 3.2.
set -u

LOCAL_ONLY=0
case "${1:-}" in
  "") ;;
  --local) LOCAL_ONLY=1 ;;
  *) echo "usage: $(basename "$0") [--local]" >&2; exit 2 ;;
esac

ROOT=$(cd "$(dirname "$0")/.." && pwd)
BACKEND=$(tr -d '[:space:]' < "${XDG_CONFIG_HOME:-$HOME/.config}/secrets/backend" 2>/dev/null || echo "")
case "$BACKEND" in
  cache) NAME=mini ;;
  op) NAME=MacBook ;;
  *) NAME=$(hostname -s) ;;
esac

# gtimeout/timeout when present (coreutils); unbounded otherwise, the same fallback as doctor.sh.
TIMEOUT_BIN=$(command -v gtimeout || command -v timeout || true)
bounded() {
  local secs=$1
  shift
  if [ -n "$TIMEOUT_BIN" ]; then "$TIMEOUT_BIN" "$secs" "$@"; else "$@"; fi
}

section() { printf -- '-- %s\n' "$1"; }

# Cooldown in seconds from ~/.bunfig.toml (minimumReleaseAge, seconds); 3 days when absent.
cooldown_secs() {
  local v
  v=$(sed -n 's/^minimumReleaseAge[[:space:]]*=[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$HOME/.bunfig.toml" 2>/dev/null | head -n 1)
  echo "${v:-259200}"
}

# Big vendors that publish through GitHub releases: no cooldown, like a vendor CDN (skills/upgrade-deps/machine.md step 2).
VENDOR_OWNERS=" openai zed-industries "

# Casks that stay on their installed version, one line each: the token and why. Never offered for upgrade. The hold
# itself is `brew pin --cask` (Makefile tinycast-apply); this is what the report says about it.
HELD_CASKS="tinycast until its native extensions are released"

held_reason() {
  local tok reason
  while read -r tok reason; do
    [ "$tok" = "$1" ] && { echo "$reason"; return 0; }
  done <<EOF
$HELD_CASKS
EOF
  return 1
}

# go | go (vendor) | wait until <date> | check by hand, for one cask. $1 token, $2 url, $3 current version.
cask_verdict() {
  local url=$2 cur=$3 re pub pub_s ready owner repo tag
  re='^https://github\.com/([^/]+)/([^/]+)/releases/download/([^/]+)/'
  [ "$cur" = latest ] && { echo go; return; }
  if ! [[ $url =~ $re ]]; then
    case "$url" in https://github.com/*) echo "check by hand" ;; *) echo "go (vendor)" ;; esac
    return
  fi
  owner=${BASH_REMATCH[1]}
  repo=${BASH_REMATCH[2]}
  tag=${BASH_REMATCH[3]}
  case "$VENDOR_OWNERS" in *" $owner "*) echo "go (vendor)"; return ;; esac
  pub=$(bounded 20 gh api "repos/$owner/$repo/releases/tags/$tag" --jq .published_at 2>/dev/null </dev/null) || pub=""
  pub_s=$(date -j -u -f '%Y-%m-%dT%H:%M:%SZ' "$pub" +%s 2>/dev/null) || { echo "check by hand"; return; }
  ready=$((pub_s + $(cooldown_secs)))
  if [ "$(date +%s)" -ge "$ready" ]; then
    echo go
  else
    echo "wait until $(date -u -r "$ready" '+%Y-%m-%d %H:%M UTC')"
  fi
}

section_formulae() {
  section formulae
  local held outdated name n=0 pending="" held_out="" tap=""
  # The HELD list lives in brew-upgrade.sh; read it, do not copy it.
  held=$(sed -n 's/^HELD=(\(.*\))$/\1/p' "$ROOT/scripts/brew-upgrade.sh")
  outdated=$(brew outdated --formula --quiet 2>/dev/null </dev/null) || { echo "  ! brew outdated --formula failed"; return; }
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    case " $held " in *" $name "*) held_out="$held_out $name"; continue ;; esac
    case "$name" in */*) tap="$tap $name"; continue ;; esac
    pending="$pending $name"
    n=$((n + 1))
  done <<EOF
$outdated
EOF
  if [ "$n" -eq 0 ] && [ -z "$held_out" ] && [ -z "$tap" ]; then
    echo "  none pending"
    return
  fi
  [ "$n" -eq 0 ] || echo "  pending $n:${pending}"
  [ -z "$held_out" ] || echo "  held and outdated (by hand; make brew-upgrade-dry names the steps):${held_out}"
  [ -z "$tap" ] || echo "  third-party tap, cooldown applies (/upgrade-deps):${tap}"
  [ "$n" -eq 0 ] || echo "  run: make brew-upgrade (pins and taps excluded)"
}

section_casks() {
  section casks
  local json rows tok inst cur info url verdict reason go_list=""
  echo "  cooldown: $(( $(cooldown_secs) / 86400 )) days (~/.bunfig.toml minimumReleaseAge)"
  json=$(bounded 120 brew outdated --cask --greedy --json=v2 2>/dev/null </dev/null) || json=""  # empty = failed
  [ -n "$json" ] || { echo "  ! brew outdated --cask failed"; return; }
  rows=$(printf '%s' "$json" | jq -r '.casks[] | [.name, ((.installed_versions // []) | join(",")), .current_version] | @tsv')
  while IFS=$'\t' read -r tok inst cur; do
    [ -n "$tok" ] || continue
    if reason=$(held_reason "$tok"); then
      echo "  $tok $inst -> $cur  held: $reason"
      continue
    fi
    info=$(brew info --cask --json=v2 "$tok" 2>/dev/null </dev/null) || { echo "  $tok $inst -> $cur  ! brew info failed"; continue; }
    url=$(printf '%s' "$info" | jq -r '.casks[0].url // ""')
    verdict=$(cask_verdict "$tok" "$url" "$cur")
    echo "  $tok $inst -> $cur  $verdict"
    case "$verdict" in go*) go_list="$go_list $tok" ;; esac
  done <<EOF
$rows
EOF
  if [ -n "$go_list" ]; then
    echo "  upgrade now: brew upgrade --cask --greedy${go_list}"
  else
    echo "  nothing ready"
  fi
}

section_claude() {
  section "claude code"
  local cur latest
  cur=$("$HOME/.local/bin/claude" --version 2>/dev/null </dev/null | awk '{print $1}')
  [ -n "$cur" ] || { echo "  ! ~/.local/bin/claude did not print a version (check by hand)"; return; }
  latest=$(curl -fsS --max-time 10 https://registry.npmjs.org/@anthropic-ai/claude-code/latest 2>/dev/null </dev/null | jq -r '.version // empty' 2>/dev/null)
  if [ -z "$latest" ]; then
    echo "  installed $cur, npm latest unknown (registry unreachable)"
  elif [ "$cur" = "$latest" ]; then
    echo "  current $cur"
  else
    echo "  installed $cur, npm latest $latest: behind (self-updates; note only)"
  fi
}

section_herdr() {
  section herdr
  local out rc=0 installed latest app cur
  out=$(bash "$ROOT/scripts/herdr-core-preflight.sh" 2>&1 </dev/null) || rc=$?
  installed=$(printf '%s\n' "$out" | sed -n 's/^ *installed \([^,]*\), latest .*$/\1/p' | head -n 1)
  latest=$(printf '%s\n' "$out" | sed -n 's/^ *installed [^,]*, latest \(.*\)$/\1/p' | head -n 1)
  case "$rc" in
    0) echo "  core: update available $installed -> $latest; preflight passed (make herdr-core-update: mini by an agent, MacBook by the owner)" ;;
    3) echo "  core: current $installed" ;;
    4) echo "  core: update available $installed -> $latest; signing requirement changed, Full Disk Access re-grant needed after it" ;;
    5)
      echo "  core: update available $installed -> $latest; agents mid-turn, wait until idle:"
      printf '%s\n' "$out" | awk 'f && /^    /{print} /working agents/{f=1}'
      ;;
    *) echo "  core: ! preflight failed (exit $rc): $(printf '%s\n' "$out" | tail -n 1)" ;;
  esac
  [ "$BACKEND" = op ] || return 0
  app="$HOME/Applications/Herdr.app"
  [ -d "$app" ] || return 0
  cur=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist" 2>/dev/null </dev/null)
  latest=$(curl -fsS --max-time 10 https://releases.herdr.dev/app/latest.json 2>/dev/null </dev/null | jq -r '.version // empty' 2>/dev/null)
  if [ -z "$latest" ]; then
    echo "  app: installed ${cur:-unknown}, latest unknown (releases.herdr.dev unreachable)"
  elif [ "$cur" = "$latest" ]; then
    echo "  app: current $cur"
  else
    echo "  app: installed ${cur:-unknown}, latest $latest: behind (self-updates; note only)"
  fi
}

section_tailscale() {
  section tailscale
  echo "  make tailscale-status (each daemon against the latest stable)"
}

section_factory() {
  [ "$BACKEND" = cache ] || return 0
  section factory
  command -v factory >/dev/null 2>&1 || { echo "  ! factory CLI not on PATH"; return; }
  local q global ends working hc_json terminals
  q=$(factory queue get --format json 2>/dev/null </dev/null) || q=""
  global=$(printf '%s' "$q" | jq -r '.global // empty' 2>/dev/null)
  ends=$(printf '%s' "$q" | jq -r '.switches.queue.until // empty' 2>/dev/null)
  working=$(factory read flow --format json 2>/dev/null </dev/null | jq -r '.states.working.count // "?"' 2>/dev/null)
  if [ "$global" = drain ]; then
    echo "  queue: drain${ends:+ until $ends}"
  else
    echo "  queue: ${global:-unknown}"
  fi
  echo "  working Issues: $working"
  # This Mac's own terminals only: hc ls also lists linked machines' terminals as <machine>/<id> (herdr-core-preflight filters the same way).
  hc_json=$(hc ls --json 2>/dev/null </dev/null) || hc_json=""
  if [ -z "$hc_json" ]; then
    echo "  working terminals: ? (hc ls did not answer)"
  else
    terminals=$(printf '%s' "$hc_json" | jq -r '.terminals[]? | select(.status == "working" and (.address | contains("/") | not)) | (.name // .address)' 2>/dev/null | paste -sd' ' -)
    echo "  working terminals: ${terminals:-none}"
  fi
  echo "  note: formula upgrades replace node/python/llvm under running checks; they wait for \`working terminals: none\`, and the drain lets working Issues finish first"
}

local_block() {
  echo "== $NAME =="
  if ! command -v brew >/dev/null 2>&1; then
    echo "  ! brew not found"
  else
    bounded 180 brew update --quiet >/dev/null 2>&1 </dev/null \
      || echo "  ! brew update did not finish (lock, network or timeout): listing from the last fetched index"
    export HOMEBREW_NO_AUTO_UPDATE=1
    section_formulae
    section_casks
  fi
  section_claude
  section_herdr
  section_tailscale
  section_factory
}

local_block

if [ "$LOCAL_ONLY" -eq 0 ] && [ "$BACKEND" != cache ]; then
  echo ""
  rc=0
  ssh -o BatchMode=yes -o ConnectTimeout=8 mini 'export PATH="$HOME/.local/bin:/opt/homebrew/bin:$PATH"; cd ~/SourceRoot/dotfiles && bash scripts/update-inventory.sh --local' </dev/null || rc=$?
  [ "$rc" -eq 0 ] || echo "  ! mini block failed (ssh exit $rc): check Tailscale, or run make update-inventory on the mini"
fi
exit 0
