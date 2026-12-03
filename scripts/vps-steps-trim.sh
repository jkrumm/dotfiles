#!/usr/bin/env bash
# vps-steps-trim — free the VPS's step caches when its disk is over 75 %. Hourly, via com.jkrumm.vps-steps-trim on the mini.
#
#   vps-steps-trim.sh [--dry-run]    --dry-run says what it would remove and removes nothing
#
# WHY. Issue 4595: the VPS disk read 81 % (137 of 178 GB) on 2026-12-03. The factory's steps there keep their working copies and
# bun's cache under ~/factory-steps (12 GB of basalt-ui slot copies, 5 GB software-factory, 1.5 GB .cache/bun). Nothing bounded them.
#
# WHAT. Only what regrows by itself: ~/factory-steps/.cache/bun, the install cache. The slot copies are the factory's: a step
# expects its checkout where it left it, so a trim of those is the factory's rule (a signal went to software-factory), not this
# script's. It does nothing while a bun process runs on the VPS (a step installing: the steps run bun on the host, a live one was seen there at 81 %) and never touches anything below 75 %.
#
# HOW. One ssh to the VPS (Tailscale SSH, keyless, headless-safe) running the trim as a script on stdin; the decision is made on
# the VPS, from its own df. Overrides (tests): SSH_BIN VPS_HOST VPS_TRIM_PCT.
# bash 3.2 (launchd hands us Apple's /bin/bash).
set -euo pipefail

SSH_BIN="${SSH_BIN:-/usr/bin/ssh}"
VPS_HOST="${VPS_HOST:-vps}"
LIMIT="${VPS_TRIM_PCT:-75}"
DRY=0
[ "${1:-}" = "--dry-run" ] && DRY=1

# shellcheck disable=SC2016  # the remote script is single-quoted on purpose: it expands on the VPS
REMOTE='
limit=$1; dry=$2
pct=$(df -P / | awk "NR == 2 { gsub(\"%\", \"\", \$5); print \$5 }")
cache=$HOME/factory-steps/.cache/bun
if [ "$pct" -lt "$limit" ]; then echo "vps disk $pct % (limit $limit %): nothing to trim"; exit 0; fi
if pgrep -x bun >/dev/null 2>&1; then echo "vps disk $pct % (limit $limit %): a bun process runs, trim skipped"; exit 0; fi
[ -d "$cache" ] || { echo "vps disk $pct % (limit $limit %): no $cache to trim"; exit 0; }
kb=$(du -sk "$cache" | cut -f1)
if [ "$dry" = 1 ]; then echo "vps disk $pct % (limit $limit %): would remove $((kb / 1024)) MiB of $cache"; exit 0; fi
find "$cache" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
after=$(df -P / | awk "NR == 2 { gsub(\"%\", \"\", \$5); print \$5 }")
echo "vps disk $pct % (limit $limit %): removed $((kb / 1024)) MiB of $cache, now $after %"
'

if ! out=$("$SSH_BIN" -o ConnectTimeout=15 -o BatchMode=yes "$VPS_HOST" sh -s -- "$LIMIT" "$DRY" <<<"$REMOTE" 2>&1); then
  echo "$(date '+%Y-%m-%d %H:%M:%S') vps-steps-trim: ssh $VPS_HOST failed: $out" >&2
  exit 1
fi
echo "$(date '+%Y-%m-%d %H:%M:%S') vps-steps-trim: $out"
