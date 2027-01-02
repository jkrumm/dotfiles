#!/bin/bash
# architecture-check — every launchd label loaded on THIS machine must appear
# in docs/architecture.md, or this exits 1. The subtraction pass's enforcement
# half: the map says what runs, this proves nothing runs un-mapped.
#
# Read-only. Runs on both machines via `make doctor`; the map covers both.
#
# What it checks:
#   1. Every label in `launchctl list` (this user's gui domain) that is NOT an
#      Apple label, a running-app label (`application.*`, `application.com.*`),
#      or a known third-party allowlist entry must appear in the map.
#   2. Every plist in ~/Library/LaunchAgents, /Library/LaunchAgents and
#      /Library/LaunchDaemons named com.jkrumm.* / com.iu.* / ai.hermes.* /
#      homebrew.mxcl.* / sh.brew.* must appear in the map — a plist
#      on disk that launchd has not loaded is exactly the silent state the map
#      exists to prevent. /Library/LaunchAgents is where a dead vendor stub
#      crash-loops at exit 78 for every login with nothing reporting it.
#
# An unmapped label whose plist is younger than 24 h (ARCH_RECENT_SECS) is a WARN,
# listed but exit 0 — another session's fresh install must not turn every hold
# red. Older, or undatable, fails; mapped-but-absent rows always fail.
#
# `--soft` (what `make verify` runs) fails only on what a change to THIS repo can break: an
# unmapped label whose plist points into this checkout (ARCH_OWN_ROOT, default the main checkout
# of this repo). Another lead's unmapped agent, any older unmapped label with another owner, and a
# mapped-but-absent row are WARN there; `make doctor` and the bare script stay strict.
#
# Exit 1 lists the unmapped labels. Adding a legit new agent = add a row to the
# map in the same change; that friction IS the point.
#
# HOMEBREW SERVICES ARE MATCHED UNDER BOTH NAMES. Homebrew 6 renamed every
# service label from homebrew.mxcl.<name> to sh.brew.<name>, and writes the new
# one only on the next `brew services start|restart` — so the mini still carries
# old names, the MacBook already carries new ones, and one map has to satisfy
# both. A row naming EITHER form maps the service, and the map itself was NOT
# left half-migrated: labels are reduced to the bare service name and matched
# against `(sh.brew|homebrew.mxcl).<name>`. Without this the MacBook's
# sh.brew.colima simply fell outside the owned prefix regex and the check went
# on returning 0 over an unmapped, disarmed service.

set -u

SOFT=0
for arg in "$@"; do
  case "$arg" in
    --soft) SOFT=1 ;;
    *) echo "usage: $(basename "$0") [--soft]" >&2; exit 1 ;;
  esac
done

DOTFILES="${DOTFILES_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
MAP="$DOTFILES/docs/architecture.md"
LAUNCHCTL="${LAUNCHCTL_BIN:-/bin/launchctl}"
# Overridable so the hermetic test can point at a fake machine.
LAUNCHD_DIRS=("${LAUNCHD_AGENT_DIRS[@]:-$HOME/Library/LaunchAgents /Library/LaunchAgents /Library/LaunchDaemons}")

# The main checkout (a worktree shares its .git): the root every dotfiles agent's plist points into.
OWN_ROOT="${ARCH_OWN_ROOT:-$(dirname "$(git -C "$DOTFILES" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)")}"

[[ -f "$MAP" ]] || { echo "✗ $MAP not found"; exit 1; }

# Labels that are not ours to map. application.* are GUI apps launched by
# LaunchServices (1Password, Obsidian…); the rest are vendor updaters that
# ship their own plists and are not managed by any repo here.
# Hermes's per-run gateway jobs (com.nousresearch.hermes.runtime.<hash>, hermes_cli/gateway_launchd_runtime.py)
# are exempt: each run registers a new hash and Hermes removes the finished ones at its next start, so a row
# could only name a label that is already gone. The map's hermes-agent section says so.
allowlist_regex='^(com\.apple\.|application\.|com\.google\.GoogleUpdater|com\.jetbrains\.toolbox|com\.riot\.riotclient|com\.microsoft\.|org\.pqrs\.|com\.amazonaws\.|com\.logi\.|com\.macromates\.|us\.zoom\.|2BUA8C4S2C\.|com\.openssh\.ssh-agent|com\.google\.keystone|net\.imput\.helium-sparkle|com\.nousresearch\.hermes\.runtime\.)'

# The MacBook is MDM-managed: Jamf, Okta, Adobe and the cancom hardening daemons
# ship dozens of plists nobody here owns, so on the `op` backend only the prefixes
# this repo manages are asserted. The mini is entirely ours — full scan there.
BACKEND=$(tr -d '[:space:]' < "${BACKEND_FILE:-${XDG_CONFIG_HOME:-$HOME/.config}/secrets/backend}" 2>/dev/null || echo "")
if [[ "$BACKEND" == "op" ]]; then
  owned_regex='^(com\.jkrumm\.|homebrew\.mxcl\.|sh\.brew\.|cc\.chlc\.)'
else
  owned_regex='.'
fi

# One snapshot for both directions; an empty list means launchctl failed (no GUI
# session), and asserting against it would be all noise in one direction and a
# false pass in the other.
loaded=$($LAUNCHCTL list 2>/dev/null | /usr/bin/awk 'NR>1 {print $3}')
[[ -n "$loaded" ]] || { echo "✗ launchctl list returned nothing — no GUI session to assert against"; exit 1; }

unmapped=""
warned=""
# A label whose plist is younger than this is another session's fresh install:
# listed as a WARN, not a FAIL. Older, or with no plist to date it, fails.
RECENT_SECS="${ARCH_RECENT_SECS:-86400}"
recent() { # $1 = plist path
  local m
  [[ -n "$1" && -e "$1" ]] || return 1
  m=$(/usr/bin/stat -f %m "$1" 2>/dev/null) || return 1
  (( $(date +%s) - m < RECENT_SECS ))
}
owned_here() { # $1 = plist path: does it point into this repo's checkout?
  [[ -n "$1" && -e "$1" && -n "$OWN_ROOT" ]] && grep -qF "$OWN_ROOT/" "$1" 2>/dev/null
}
note_unmapped() { # $1 = kind, $2 = label, $3 = plist path (may be empty)
  if recent "$3"; then
    warned="${warned}  $1: $2 (new, <24h)
"
  elif [[ "$SOFT" -eq 1 ]] && ! owned_here "$3"; then
    warned="${warned}  $1: $2 (another owner's agent — doctor fails it)
"
  else
    unmapped="${unmapped}  $1: $2${3:+ ($3)}
"
  fi
}

# Is this label in the map? For a Homebrew service, strip whichever generation
# prefix it carries and accept a row written with EITHER — one service, one row,
# regardless of which machine is asking and when it last restarted.
mapped() {
  local label="$1" name=""
  case "$label" in
    sh.brew.*)        name=${label#sh.brew.} ;;
    homebrew.mxcl.*)  name=${label#homebrew.mxcl.} ;;
  esac
  if [[ -n "$name" ]]; then
    grep -qE "(sh\.brew|homebrew\.mxcl)\.${name//./\\.}([^A-Za-z0-9@._-]|$)" "$MAP"
  else
    # The backticked whole token, the shape the reverse check extracts: a bare substring would
    # match prose, and a deleted row `X` would still match a surviving `X-liveness`.
    grep -qF "\`$label\`" "$MAP"
  fi
}

# 2. plists on disk, un-loaded or not. Also collect their Label keys: launchd
# does not require the filename to match, and the reverse check wants the same
# definition of "exists on disk".
disk_labels=""
disk_paths=""
# shellcheck disable=SC2068
for dir in ${LAUNCHD_DIRS[@]}; do
  [[ -d "$dir" ]] || continue
  for plist in "$dir"/*.plist; do
    [[ -e "$plist" ]] || continue
    label=$(/usr/libexec/PlistBuddy -c 'Print :Label' "$plist" 2>/dev/null) || label=""
    [[ -n "$label" ]] || label=$(basename "$plist" .plist)
    disk_labels="${disk_labels}${label}
"
    disk_paths="${disk_paths}${label}	${plist}
"
    [[ "$label" =~ $allowlist_regex ]] && continue
    [[ "$label" =~ $owned_regex ]] || continue
    if ! mapped "$label"; then
      note_unmapped on-disk-but-unmapped "$label" "$plist"
    fi
  done
done

# 1. loaded labels (gui domain)
while IFS= read -r label; do
  [[ -n "$label" && "$label" != "Label" ]] || continue
  [[ "$label" =~ $allowlist_regex ]] && continue
  [[ "$label" =~ $owned_regex ]] || continue
  if ! mapped "$label"; then
    path=$(/usr/bin/awk -F'\t' -v l="$label" '$1==l {print $2; exit}' <<<"$disk_paths")
    note_unmapped loaded-but-unmapped "$label" "$path"
  fi
done <<<"$loaded"

# 3. The reverse: every label the map lists for THIS machine must still exist
# here — loaded, or a plist on disk (root daemons never show in the user's
# `launchctl list`). The section is picked by backend: `op` is the MacBook, the
# `cache` backend the mini. A row for a job that was deleted or became something
# else (the weatherorb timers that turned into DBOS schedules) fails here instead
# of lingering as a map that lies. Only labels with an owned prefix are asserted;
# prose mentions of vendor labels are not rows.
case "$BACKEND" in
  op)    section_re='^## LaunchAgents — MacBook'; machine=MacBook ;;
  cache) section_re='^## LaunchAgents — mini';    machine=mini ;;
  *)     section_re=""; machine="" ;;
esac
label_live() {
  local label="$1" name="" cand
  local -a cands=("$label")
  case "$label" in
    sh.brew.*)       name=${label#sh.brew.} ;;
    homebrew.mxcl.*) name=${label#homebrew.mxcl.} ;;
  esac
  [[ -n "$name" ]] && cands=("sh.brew.$name" "homebrew.mxcl.$name")
  for cand in "${cands[@]}"; do
    grep -qxF "$cand" <<<"$loaded" && return 0
    grep -qxF "$cand" <<<"$disk_labels" && return 0
  done
  return 1
}
stale=""
checked=0
if [[ -z "$machine" ]]; then
  echo "· secrets backend '${BACKEND:-unset}' is neither op nor cache — skipping the map-to-machine assertion"
else
while IFS= read -r label; do
  [[ -n "$label" ]] || continue
  checked=$((checked + 1))
  label_live "$label" || stale="${stale}  mapped-but-absent ($machine): $label
"
done < <(/usr/bin/awk -v re="$section_re" '
    $0 ~ re {on=1; next}
    /^## / {on=0}
    on' "$MAP" \
  | grep -oE '`(com\.jkrumm\.|com\.iu\.|com\.colima\.|ai\.hermes\.|sh\.brew\.|homebrew\.mxcl\.|cc\.chlc\.)[A-Za-z0-9._@-]*[A-Za-z0-9@_-]`' \
  | tr -d '`' | sort -u)
# A renamed heading would extract nothing and pass green; fail closed instead.
if [[ $checked -eq 0 ]]; then
  stale="  no $machine labels found under '$section_re' in the map — heading renamed?
"
fi
fi

if [[ -n "$warned" ]]; then
  echo "⚠ launchd labels not yet in docs/architecture.md (a new one fails after 24 h) — add a row:"
  printf '%s' "$warned"
fi
if [[ "$SOFT" -eq 1 && -n "$stale" && $checked -gt 0 ]]; then
  echo "⚠ docs/architecture.md lists labels that do not exist on this machine (doctor fails this) — delete the row or restore the agent:"
  printf '%s' "$stale"
  stale=""
fi
if [[ -n "$unmapped" || -n "$stale" ]]; then
  if [[ -n "$unmapped" ]]; then
    echo "✗ launchd labels not in docs/architecture.md — add a row or delete the agent:"
    printf '%s' "$unmapped"
  fi
  if [[ -n "$stale" ]]; then
    echo "✗ docs/architecture.md lists labels that do not exist on this machine — delete the row or restore the agent:"
    printf '%s' "$stale"
  fi
  exit 1
fi
echo "✓ every loaded and on-disk launchd label is mapped${machine:+, and all $checked mapped $machine labels exist} (architecture.md)"
