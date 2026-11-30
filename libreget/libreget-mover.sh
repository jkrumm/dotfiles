#!/usr/bin/env bash
# Move finished LibreGet downloads from a local folder to the HomeLab folder, over SSH.
#
# LibreGet (yt-dlp) writing into the HomeLab Samba mount failed on the final rename (Resource busy,
# Input/output error, empty file). So LibreGet downloads to a local folder, and this job carries each
# finished file to the server over ssh; the mount is never written to.
#
# Usage: libreget-mover.sh
#
# Runs under jobrun (com.jkrumm.libreget-mover): on every change of the local folder (WatchPaths) and every
# 300 s as the backstop. One run at a time (a lock dir). Paths are data in dotfiles-private
# (libreget/mover.conf): this script carries none.
#
# Per video in the local folder:
#   not yet moved:  skipped while it is a yt-dlp in-progress name (*.part, *.temp.*, *.ytdl, x.f137.mp4),
#                   open by a process (lsof), or written in the last SETTLE seconds (default 60)
#   upload:         to a hidden temp name in the server folder (.<name>.uploading: never a video extension, so the
#                   media scanner does not see it), size and sha256 compared with the local file, then
#                   mv -n onto the final name; the video first, then its sidecars; then the local files are deleted
#   name taken:     same sha256 on the server -> duplicate, local copy deleted; other content -> " (2)", " (3)", ...
#                   (a sidecar name taken by other content moves the whole group to " (2)" as well)
# Sidecars travel with their video under the video's final stem: a same-stem .jpg thumbnail and yt-dlp's
# .info.json (SIDE_EXTS). A duplicate video still gets a sidecar the server lacks.
# Orphan sidecars: a local sidecar whose video is no longer local (an older mover moved the video alone), settled
# and not a download in progress: moved next to the one HomeLab video of its stem; none or several -> one line, kept.
# HomeLab unreachable -> one "skipped" line, exit 0, files stay local and are retried next run.
# Any other failure -> exit 1, the local file stays, and no half-moved file is left under a visible name.

set -uo pipefail

PRIVATE="${SECRETS_PRIVATE_REPO:-$HOME/SourceRoot/dotfiles-private}"
CONF="${LIBREGET_MOVER_CONF:-$PRIVATE/libreget/mover.conf}"
LOCK="${LIBREGET_MOVER_LOCK:-$HOME/.local/state/libreget-mover.lock}"
SETTLE="${LIBREGET_MOVER_SETTLE_SECONDS:-60}"
SIDE_EXTS="jpg info.json"

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] libreget-mover: $*"; }
die() { log "$*"; exit 1; }

[[ -f "$CONF" ]] || die "no mover settings at $CONF (is dotfiles-private checked out?)"
conf_value() { sed -n "s/^$1=//p" "$CONF" | head -n 1; }
LOCAL_DIR="$(conf_value local_dir)"
REMOTE_HOST="$(conf_value remote_host)"
REMOTE_DIR="$(conf_value remote_dir)"
[[ -n "$LOCAL_DIR" && -n "$REMOTE_HOST" && -n "$REMOTE_DIR" ]] || die "$CONF: local_dir, remote_host and remote_dir are required"
[[ -d "$LOCAL_DIR" ]] || die "local folder $LOCAL_DIR does not exist"

mkdir -p "$(dirname "$LOCK")"
if ! mkdir "$LOCK" 2>/dev/null; then
  holder="$(cat "$LOCK/pid" 2>/dev/null || true)"
  if [[ -n "$holder" ]] && kill -0 "$holder" 2>/dev/null; then
    log "skipped: another run holds the lock (pid $holder)"
    exit 0
  fi
  rm -rf "$LOCK"
  mkdir "$LOCK" || die "cannot take the lock $LOCK"
fi
echo $$ > "$LOCK/pid"
trap 'rm -rf "$LOCK"' EXIT

SSH=(ssh -o BatchMode=yes -o ConnectTimeout=8)

# A word for the remote shell: single quotes, an embedded quote written as '\''.
rq() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }

ssh_run() { "${SSH[@]}" "$REMOTE_HOST" "$1" </dev/null; }

remote_rm() { ssh_run "rm -f -- $(rq "$1")" >/dev/null 2>&1 || true; }

is_video() {
  case "$(printf '%s' "${1##*.}" | tr '[:upper:]' '[:lower:]')" in
    mp4|mkv|webm|mov|m4v|avi|wmv|flv) return 0 ;;
  esac
  return 1
}

# yt-dlp in-progress names: a partial, a temp rename, or a format-split intermediate (x.f137.mp4).
is_partial() {
  local name="$1" stem="${1%.*}"
  case "$name" in
    *.part|*.part-Frag*|*.ytdl|*.temp.*) return 0 ;;
  esac
  [[ "${stem##*.}" =~ ^f[0-9]+$ ]]
}

# Untouched for SETTLE seconds and open by no process (lsof: 0 = open, 1 = not open; anything else is unsure).
settled() {
  local mtime rc
  mtime="$(stat -f %m -- "$1")" || return 1
  (( $(date +%s) - mtime >= SETTLE )) || return 1
  lsof -t -- "$1" >/dev/null 2>&1
  rc=$?
  [[ "$rc" -eq 1 ]]
}

# Reachable and the server folder exists. ssh exits 255 on a connection failure; anything else is a real answer.
probe_remote() { ssh_run "test -d $(rq "$REMOTE_DIR")"; }

# Probed once per run, before the first file that needs the server. Unreachable: one line, exit 0.
ensure_remote() {
  local rc
  [[ -n "$remote_ok" ]] && return 0
  probe_remote
  rc=$?
  if [[ "$rc" -eq 255 ]]; then
    log "skipped: HomeLab unreachable (ssh $REMOTE_HOST), downloads stay local, retried next run"
    exit 0
  fi
  [[ "$rc" -eq 0 ]] || die "HomeLab folder missing or unreadable: $REMOTE_DIR (ssh exit $rc)"
  remote_ok=1
}

# "<sha256> <bytes>" of local file $1.
sum_of() {
  local sha size
  sha="$(shasum -a 256 -- "$1" | cut -d' ' -f1)" || return 1
  size="$(stat -f %z -- "$1")" || return 1
  printf '%s %s\n' "$sha" "$size"
}

# The sha256 of the server file under final name $1, or "free" when none exists; any other answer is an error.
remote_sha() {
  local name="$REMOTE_DIR/$1" out
  out="$(ssh_run "if [ -e $(rq "$name") ]; then sha256sum -- $(rq "$name") | cut -d' ' -f1; else echo free; fi")" || return 1
  [[ "$out" == free || "$out" =~ ^[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "$out"
}

# Upload local $1 to the temp path $2, then check its size and sha256 against $3 and $4. A mismatch leaves no temp.
transfer() {
  local out rsize rsha
  "${SSH[@]}" "$REMOTE_HOST" "cat > $(rq "$2")" < "$1" \
    || { remote_rm "$2"; log "${1##*/}: upload failed, local copy kept"; return 1; }
  out="$(ssh_run "stat -c %s -- $(rq "$2"); sha256sum -- $(rq "$2")")" \
    || { remote_rm "$2"; log "${1##*/}: verify failed, local copy kept"; return 1; }
  rsize="$(printf '%s\n' "$out" | sed -n 1p)"
  rsha="$(printf '%s\n' "$out" | sed -n 2p | cut -d' ' -f1)"
  [[ "$rsize" == "$3" && "$rsha" == "$4" ]] && return 0
  remote_rm "$2"
  log "${1##*/}: the HomeLab copy does not match (size $rsize, sha256 $rsha); local copy kept"
  return 1
}

# Rename the temp $1 onto the final $2 without overwriting; the temp must be gone afterwards.
publish() {
  ssh_run "mv -n -- $(rq "$1") $(rq "$2") && test ! -e $(rq "$1")" && return 0
  remote_rm "$1"
  log "$(basename "$2"): could not be published on the HomeLab (a file of that name appeared?); local copy kept"
  return 1
}

# Copy local $1 to the final server name $2 (sha256 $3, bytes $4): a hidden temp, verified, then published.
carry() {
  transfer "$1" "$REMOTE_DIR/.$2.uploading" "$4" "$3" || return 1
  publish "$REMOTE_DIR/.$2.uploading" "$REMOTE_DIR/$2"
}

# A local video of stem $1, or a yt-dlp partial of it: that download is not finished, so its sidecars wait.
download_open() {
  local f n
  for f in "$LOCAL_DIR/$1".*; do
    [[ -e "$f" ]] || continue
    n="${f##*/}"
    if is_video "$n" || is_partial "$n"; then return 0; fi
  done
  return 1
}

move_one() { # $1 local video
  local file="$1" name stem ext base sha size state n=1 fstem taken ext2 s_state ssha ssize
  [[ -f "$file" ]] || return 0
  name="${file##*/}"
  stem="${name%.*}"
  ext="${name##*.}"
  base="${file%.*}"
  read -r sha size <<< "$(sum_of "$file")" || return 1

  while :; do
    fstem="$stem"
    (( n > 1 )) && fstem="$stem ($n)"
    state="$(remote_sha "$fstem.$ext")" || { log "$name: HomeLab name check failed, local copy kept"; return 1; }
    [[ "$state" == "$sha" ]] && break
    if [[ "$state" == free ]]; then
      taken=""
      for ext2 in $SIDE_EXTS; do
        [[ -f "$base.$ext2" ]] || continue
        s_state="$(remote_sha "$fstem.$ext2")" || { log "$name: HomeLab name check failed, local copy kept"; return 1; }
        [[ "$s_state" == free ]] || taken=1
      done
      [[ -z "$taken" ]] && break
    fi
    n=$((n + 1))
  done

  if [[ "$state" != "$sha" ]]; then
    carry "$file" "$fstem.$ext" "$sha" "$size" || return 1
  fi
  for ext2 in $SIDE_EXTS; do
    [[ -f "$base.$ext2" ]] || continue
    if [[ "$state" == "$sha" ]]; then
      s_state="$(remote_sha "$fstem.$ext2")" || { log "$name: HomeLab name check failed, local copy kept"; return 1; }
      [[ "$s_state" == free ]] || continue
    fi
    read -r ssha ssize <<< "$(sum_of "$base.$ext2")" || return 1
    carry "$base.$ext2" "$fstem.$ext2" "$ssha" "$ssize" || return 1
  done
  for ext2 in $SIDE_EXTS; do rm -f -- "$base.$ext2"; done
  rm -f -- "$file"
  if [[ "$state" == "$sha" ]]; then
    log "$name: already on the HomeLab with the same sha256, local copy removed"
  else
    log "$name: moved to the HomeLab folder as $fstem.$ext"
  fi
}

move_orphan() { # $1 local sidecar, $2 its stem, $3 its extension
  local file="$1" stem="$2" ext="$3" name="${1##*/}" listing line videos=0 sha size state
  listing="$(ssh_run "ls -1 -- $(rq "$REMOTE_DIR")")" || { log "$name: HomeLab listing failed, local copy kept"; return 1; }
  while IFS= read -r line; do
    is_video "$line" && [[ "${line%.*}" == "$stem" ]] && videos=$((videos + 1))
  done <<< "$listing"
  if [[ "$videos" -ne 1 ]]; then
    log "$name: no single HomeLab video of stem '$stem' ($videos found), left local"
    return 0
  fi
  read -r sha size <<< "$(sum_of "$file")" || return 1
  state="$(remote_sha "$stem.$ext")" || { log "$name: HomeLab name check failed, local copy kept"; return 1; }
  case "$state" in
    free)
      carry "$file" "$stem.$ext" "$sha" "$size" || return 1
      log "$name: moved next to its HomeLab video as $stem.$ext"
      ;;
    "$sha")
      log "$name: already on the HomeLab with the same sha256, local copy removed"
      ;;
    *)
      log "$name: HomeLab has other content as $stem.$ext, left local"
      return 0
      ;;
  esac
  rm -f -- "$file"
}

remote_ok=""
failed=0
for file in "$LOCAL_DIR"/*; do
  name="${file##*/}"
  [[ -f "$file" ]] && is_video "$name" || continue
  is_partial "$name" && continue
  settled "$file" || continue
  ensure_remote
  move_one "$file" || failed=$((failed + 1))
done

for file in "$LOCAL_DIR"/*; do
  name="${file##*/}"
  [[ -f "$file" ]] || continue
  case "$name" in
    *.info.json) ext=info.json ;;
    *.jpg) ext=jpg ;;
    *) continue ;;
  esac
  stem="${name%."$ext"}"
  settled "$file" || continue
  download_open "$stem" && continue
  ensure_remote
  move_orphan "$file" "$stem" "$ext" || failed=$((failed + 1))
done

[[ "$failed" -eq 0 ]] || die "$failed file(s) not moved, kept locally"
exit 0
