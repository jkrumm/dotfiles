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
#                   mv -n onto the final name, then the local file is deleted
#   name taken:     same sha256 on the server -> duplicate, local copy deleted; other content -> " (2)", " (3)", ...
# A same-stem .jpg thumbnail travels with its video.
# HomeLab unreachable -> one "skipped" line, exit 0, files stay local and are retried next run.
# Any other failure -> exit 1, the local file stays, and no half-moved file is left under a visible name.

set -uo pipefail

PRIVATE="${SECRETS_PRIVATE_REPO:-$HOME/SourceRoot/dotfiles-private}"
CONF="${LIBREGET_MOVER_CONF:-$PRIVATE/libreget/mover.conf}"
LOCK="${LIBREGET_MOVER_LOCK:-$HOME/.local/state/libreget-mover.lock}"
SETTLE="${LIBREGET_MOVER_SETTLE_SECONDS:-60}"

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

# What the server holds under a final video name: its sha256, "taken" (only the thumbnail is there), or "free".
remote_state() { # $1 final video name, $2 final thumbnail name (empty: no thumbnail travels)
  local video="$REMOTE_DIR/$1" thumb="" script
  [[ -n "$2" ]] && thumb="$REMOTE_DIR/$2"
  script="if [ -e $(rq "$video") ]; then sha256sum -- $(rq "$video") | cut -d' ' -f1;"
  [[ -n "$thumb" ]] && script+=" elif [ -e $(rq "$thumb") ]; then echo taken;"
  script+=" else echo free; fi"
  ssh_run "$script"
}

# Upload $1 to the temp path $2, then check its size and sha256 against $3 and $4. A mismatch leaves no temp.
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

move_one() { # $1 local video
  local file="$1" name stem ext thumb="" sha size thumb_sha thumb_size n=1 fstem state video_name tmp_v tmp_t
  [[ -f "$file" ]] || return 0
  name="${file##*/}"
  stem="${name%.*}"
  ext="${name##*.}"
  [[ -f "${file%.*}.jpg" ]] && thumb="${file%.*}.jpg"
  sha="$(shasum -a 256 -- "$file" | cut -d' ' -f1)" || return 1
  size="$(stat -f %z -- "$file")" || return 1
  if [[ -n "$thumb" ]]; then
    thumb_sha="$(shasum -a 256 -- "$thumb" | cut -d' ' -f1)" || return 1
    thumb_size="$(stat -f %z -- "$thumb")" || return 1
  fi

  while :; do
    fstem="$stem"
    (( n > 1 )) && fstem="$stem ($n)"
    state="$(remote_state "$fstem.$ext" "${thumb:+$fstem.jpg}")" || { log "$name: HomeLab name check failed, local copy kept"; return 1; }
    [[ "$state" == free ]] && break
    if [[ "$state" == "$sha" ]]; then
      rm -f -- "$file" ${thumb:+"$thumb"}
      log "$name: already on the HomeLab with the same sha256, local copy removed"
      return 0
    fi
    [[ "$state" == taken || "$state" =~ ^[0-9a-f]{64}$ ]] || { log "$name: unexpected answer from the HomeLab: $state"; return 1; }
    n=$((n + 1))
  done

  video_name="$fstem.$ext"
  tmp_v="$REMOTE_DIR/.$video_name.uploading"
  transfer "$file" "$tmp_v" "$size" "$sha" || return 1
  if [[ -n "$thumb" ]]; then
    tmp_t="$REMOTE_DIR/.$fstem.jpg.uploading"
    transfer "$thumb" "$tmp_t" "$thumb_size" "$thumb_sha" || { remote_rm "$tmp_v"; return 1; }
  fi
  publish "$tmp_v" "$REMOTE_DIR/$video_name" || { [[ -n "$thumb" ]] && remote_rm "$tmp_t"; return 1; }
  if [[ -n "$thumb" ]]; then
    publish "$tmp_t" "$REMOTE_DIR/$fstem.jpg" || return 1
  fi
  rm -f -- "$file" ${thumb:+"$thumb"}
  log "$name: moved to the HomeLab folder as $video_name"
}

remote_ok=""
failed=0
for file in "$LOCAL_DIR"/*; do
  name="${file##*/}"
  [[ -f "$file" ]] && is_video "$name" || continue
  is_partial "$name" && continue
  settled "$file" || continue
  if [[ -z "$remote_ok" ]]; then
    probe_remote
    rc=$?
    if [[ "$rc" -eq 255 ]]; then
      log "skipped: HomeLab unreachable (ssh $REMOTE_HOST), downloads stay local, retried next run"
      exit 0
    fi
    [[ "$rc" -eq 0 ]] || die "HomeLab folder missing or unreadable: $REMOTE_DIR (ssh exit $rc)"
    remote_ok=1
  fi
  move_one "$file" || failed=$((failed + 1))
done

[[ "$failed" -eq 0 ]] || die "$failed file(s) not moved, kept locally"
exit 0
