#!/bin/bash
# Hermetic suite for libreget-mover.sh. The fake ssh runs the remote command locally against a temp server folder,
# lsof is a stub, and stat and sha256sum are shims for the GNU forms the server uses (the test runs on macOS).
# No network, no real file leaves this Mac.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
FAKE="$TMP/fake"; FIX="$TMP/fix"; LOCAL="$TMP/local"; REMOTE="$TMP/remote/dest"
mkdir -p "$FAKE" "$FIX" "$LOCAL" "$REMOTE" "$TMP/home"
export FIX

fail=0
check() { # $1 = name, rest = a condition; passes when it exits 0
  local name=$1; shift
  if "$@"; then echo "  ok  $name"; else echo "  FAIL $name"; fail=1; fi
}
fake() { printf '#!/bin/bash\n%s\n' "$2" > "$FAKE/$1"; chmod +x "$FAKE/$1"; }

# ssh: options, then the host, then the remote command as one argument. The remote is this machine:
# the command runs under sh, stdin is the file being uploaded. $FIX/down = unreachable (255).
# $FIX/corrupt = the server stores one extra byte, so the verify must catch it.
fake ssh 'echo "$*" >> "$FIX/ssh.log"
[ -e "$FIX/down" ] && exit 255
while [ "$1" = -o ]; do shift 2; done
shift
cmd="$*"
case "$cmd" in
  "cat > "*) [ -e "$FIX/corrupt" ] && { sh -c "{ cat; printf X; } ${cmd#cat }"; exit $?; } ;;
esac
exec sh -c "$cmd"'
# GNU stat for the remote side (stat -c %s); the local side keeps BSD stat.
fake stat 'if [ "$1" = -c ]; then shift 2; [ "$1" = -- ] && shift; wc -c < "$1" | tr -d " "; exit 0; fi
exec /usr/bin/stat "$@"'
fake sha256sum 'exec /usr/bin/shasum -a 256 "$@"'
# lsof: a file named in $FIX/open-<basename> is open; lsof exits 1 when nothing has it open.
fake lsof '[ -e "$FIX/open-$(basename "${@: -1}")" ] && exit 0; exit 1'

cat > "$TMP/mover.conf" <<CONF
# fixture
local_dir=$LOCAL
remote_host=fixture-homelab
remote_dir=$REMOTE
CONF

run() { # runs the mover; prints its output, sets $rc and $out
  out=$(PATH="$FAKE:$PATH" LIBREGET_MOVER_CONF="$TMP/mover.conf" LIBREGET_MOVER_LOCK="$TMP/lock" HOME="$TMP/home" \
    bash "$HERE/libreget-mover.sh" 2>&1); rc=$?
  printf '%s\n' "$out" | sed 's/^/    | /'
}
has() { printf '%s' "$out" | grep -q -- "$1"; }
mkold() { # a 1 MB file, mtime well past the settle window
  head -c 1048576 /dev/urandom > "$LOCAL/$1"; touch -t 202001010000 "$LOCAL/$1"
}
sha() { shasum -a 256 "$1" | cut -d' ' -f1; }
reset() {
  rm -rf "$LOCAL" "$REMOTE" "$FIX/ssh.log" "$TMP/lock" "$TMP/home/.local"
  rm -f "$FIX"/open-* "$FIX/down" "$FIX/corrupt"
  mkdir -p "$LOCAL" "$REMOTE"
}

echo "# nothing finished: no network at all"
reset
mkold "nothing-yet.mp4"; touch "$LOCAL/nothing-yet.mp4"
touch "$FIX/down"
run
check "exits 0" test "$rc" -eq 0
check "no ssh call" test ! -e "$FIX/ssh.log"

echo "# yt-dlp in-progress names are skipped; a real title that only looks like a split name moves"
reset
mkold "a.f137.mp4"; mkold "b.temp.mp4"; mkold "c.mp4.part"; mkold "d.mp4.part-Frag0"; mkold "Formula.f1x.mp4"
run
check "exits 0" test "$rc" -eq 0
check "format-split intermediate stays local" test -f "$LOCAL/a.f137.mp4"
check "temp rename stays local" test -f "$LOCAL/b.temp.mp4"
check "partial stays local" test -f "$LOCAL/c.mp4.part"
check "fragment stays local" test -f "$LOCAL/d.mp4.part-Frag0"
check "Formula.f1x.mp4 moved" test -f "$REMOTE/Formula.f1x.mp4"
check "only the finished file reached the server folder" test "$(ls -A "$REMOTE" | wc -l | tr -d ' ')" -eq 1

echo "# a file open by a process, or written in the last 60 s, is skipped"
reset
mkold "g.mp4"; touch "$FIX/open-g.mp4"
touch "$LOCAL/h.mp4"
run
check "exits 0" test "$rc" -eq 0
check "open file stays local" test -f "$LOCAL/g.mp4"
check "young file stays local" test -f "$LOCAL/h.mp4"
check "nothing reached the server folder" test ! -e "$REMOTE/g.mp4" -a ! -e "$REMOTE/h.mp4"

echo "# happy path: temp name, verify, no-clobber publish, local delete; thumbnail travels with its video"
reset
mkold "i.mp4"; mkold "i.jpg"
want_v=$(sha "$LOCAL/i.mp4"); want_t=$(sha "$LOCAL/i.jpg")
run
check "exits 0" test "$rc" -eq 0
check "video on the server under its final name, same sha256" test "$(sha "$REMOTE/i.mp4")" = "$want_v"
check "thumbnail on the server, same sha256" test "$(sha "$REMOTE/i.jpg")" = "$want_t"
check "video uploaded to a hidden .uploading temp first" grep -q "cat > '$REMOTE/.i.mp4.uploading'" "$FIX/ssh.log"
check "no temp left in the server folder" test -z "$(find "$REMOTE" -name '*uploading*' -print)"
check "local video and thumbnail deleted" test ! -e "$LOCAL/i.mp4" -a ! -e "$LOCAL/i.jpg"

echo "# name taken by different content: the local file gets ' (2)' and the server's copy is untouched"
reset
printf 'other' > "$REMOTE/j.mp4"
mkold "j.mp4"; want_j=$(sha "$LOCAL/j.mp4")
run
check "exits 0" test "$rc" -eq 0
check "existing server file unchanged" test "$(cat "$REMOTE/j.mp4")" = "other"
check "local copy under ' (2)'" test "$(sha "$REMOTE/j (2).mp4")" = "$want_j"
check "local file deleted" test ! -e "$LOCAL/j.mp4"

echo "# name taken by the same content: duplicate, local copy deleted, nothing uploaded"
reset
mkold "k.mp4"; cp "$LOCAL/k.mp4" "$REMOTE/k.mp4"
run
check "exits 0" test "$rc" -eq 0
check "local duplicate deleted" test ! -e "$LOCAL/k.mp4"
check "server holds one copy only" test "$(ls -A "$REMOTE" | wc -l | tr -d ' ')" -eq 1
check "no upload attempted" sh -c '! grep -q "cat >" "$1"' _ "$FIX/ssh.log"

echo "# HomeLab unreachable: one skipped line, exit 0, file stays local"
reset
mkold "l.mp4"; touch "$FIX/down"
run
check "exits 0" test "$rc" -eq 0
check "reports skipped" has "skipped: HomeLab unreachable"
check "file stays local" test -f "$LOCAL/l.mp4"
rm -f "$FIX/down"

echo "# verify mismatch: local kept, no video under a visible name, temp removed"
reset
mkold "m.mp4"; touch "$FIX/corrupt"
run
check "exits 1" test "$rc" -eq 1
check "local file kept" test -f "$LOCAL/m.mp4"
check "no video on the server" test ! -e "$REMOTE/m.mp4"
check "no temp left behind" test -z "$(ls -A "$REMOTE")"
rm -f "$FIX/corrupt"

echo "# a live run holds the lock: this run skips, the file waits"
reset
mkold "n.mp4"
sleep 60 & holder=$!
mkdir -p "$TMP/lock"; echo "$holder" > "$TMP/lock/pid"
run
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
rm -rf "$TMP/lock"
check "exits 0" test "$rc" -eq 0
check "reports the held lock" has "holds the lock"
check "file stays local" test -f "$LOCAL/n.mp4"

echo "# a stale lock (its holder is gone) is taken over"
reset
mkold "o.mp4"
sleep 0 & dead=$!; wait "$dead"
mkdir -p "$TMP/lock"; echo "$dead" > "$TMP/lock/pid"
run
check "exits 0" test "$rc" -eq 0
check "moved under the stale lock" test -f "$REMOTE/o.mp4"
check "lock released afterwards" test ! -e "$TMP/lock"

echo "# server folder missing on the server: exit 1, file stays local"
reset
mkold "p.mp4"; rm -rf "$REMOTE"
run
check "exits 1" test "$rc" -eq 1
check "file stays local" test -f "$LOCAL/p.mp4"

echo "# info.json travels with its video: video published first, temp name, verified, local copies deleted"
reset
mkold "t.mp4"; mkold "t.jpg"; mkold "t.info.json"
want_i=$(sha "$LOCAL/t.info.json")
run
check "exits 0" test "$rc" -eq 0
check "info.json on the server under the video's stem, same sha256" test "$(sha "$REMOTE/t.info.json")" = "$want_i"
check "info.json uploaded to a hidden temp first" grep -q "cat > '$REMOTE/.t.info.json.uploading'" "$FIX/ssh.log"
first_publish_is_video() { grep -m 1 'mv -n' "$FIX/ssh.log" | grep -q "/t\.mp4'"; }
check "video published before its info.json" first_publish_is_video
check "no temp left in the server folder" test -z "$(find "$REMOTE" -name '*uploading*' -print)"
check "local video and sidecars deleted" test ! -e "$LOCAL/t.mp4" -a ! -e "$LOCAL/t.jpg" -a ! -e "$LOCAL/t.info.json"

echo "# collision suffix applies to every sidecar; a sidecar name taken by other content moves the whole group"
reset
printf 'other' > "$REMOTE/u.mp4"
mkold "u.mp4"; mkold "u.jpg"; mkold "u.info.json"
want_u=$(sha "$LOCAL/u.info.json")
run
check "exits 0" test "$rc" -eq 0
check "existing server video unchanged" test "$(cat "$REMOTE/u.mp4")" = "other"
check "video under ' (2)'" test -f "$REMOTE/u (2).mp4"
check "thumbnail under ' (2)'" test -f "$REMOTE/u (2).jpg"
check "info.json under ' (2)', same sha256" test "$(sha "$REMOTE/u (2).info.json")" = "$want_u"
check "no sidecar under the plain stem" test ! -e "$REMOTE/u.jpg" -a ! -e "$REMOTE/u.info.json"
check "local files deleted" test ! -e "$LOCAL/u.mp4" -a ! -e "$LOCAL/u.jpg" -a ! -e "$LOCAL/u.info.json"

reset
printf 'other' > "$REMOTE/v.info.json"
mkold "v.mp4"; mkold "v.info.json"
run
check "exits 0" test "$rc" -eq 0
check "existing server info.json unchanged" test "$(cat "$REMOTE/v.info.json")" = "other"
check "video and info.json under ' (2)'" test -f "$REMOTE/v (2).mp4" -a -f "$REMOTE/v (2).info.json"
check "no video under the plain stem" test ! -e "$REMOTE/v.mp4"

echo "# same video already on the HomeLab: its info.json is carried when missing, then the local copies go"
reset
mkold "w.mp4"; cp "$LOCAL/w.mp4" "$REMOTE/w.mp4"; mkold "w.info.json"
want_w=$(sha "$LOCAL/w.info.json")
run
check "exits 0" test "$rc" -eq 0
check "info.json carried to the server, same sha256" test "$(sha "$REMOTE/w.info.json")" = "$want_w"
check "no second video" test ! -e "$REMOTE/w (2).mp4"
check "local video and info.json deleted" test ! -e "$LOCAL/w.mp4" -a ! -e "$LOCAL/w.info.json"

echo "# orphan sidecars (video moved alone by an older mover): next to the one HomeLab video of their stem"
reset
printf 'vid' > "$REMOTE/x.mp4"
mkold "x.info.json"; mkold "x.jpg"
want_xi=$(sha "$LOCAL/x.info.json")
run
check "exits 0" test "$rc" -eq 0
check "info.json next to its video, same sha256" test "$(sha "$REMOTE/x.info.json")" = "$want_xi"
check "orphan thumbnail next to its video" test -f "$REMOTE/x.jpg"
check "video untouched" test "$(cat "$REMOTE/x.mp4")" = "vid"
check "local orphans deleted" test ! -e "$LOCAL/x.info.json" -a ! -e "$LOCAL/x.jpg"

echo "# orphan with no HomeLab video, or with two (ambiguous): left local, one line, exit 0"
reset
mkold "y.info.json"
run
check "exits 0" test "$rc" -eq 0
check "reports the missing video" has "no single HomeLab video of stem 'y' (0 found)"
check "left local" test -f "$LOCAL/y.info.json"
check "nothing on the server" test -z "$(ls -A "$REMOTE")"

reset
printf 'a' > "$REMOTE/z.mp4"; printf 'b' > "$REMOTE/z.webm"
mkold "z.info.json"
run
check "exits 0" test "$rc" -eq 0
check "reports two videos" has "no single HomeLab video of stem 'z' (2 found)"
check "left local" test -f "$LOCAL/z.info.json"
check "no info.json on the server" test ! -e "$REMOTE/z.info.json"

echo "# sidecar of a download in progress stays, though it is old: its video or partial is still local"
reset
mkold "r.info.json"; mkold "r.f137.mp4"
run
check "exits 0" test "$rc" -eq 0
check "info.json stays local (format intermediate)" test -f "$LOCAL/r.info.json"
check "nothing for it on the server" test ! -e "$REMOTE/r.info.json"

reset
mkold "s.info.json"; mkold "s.mp4.part"
run
check "exits 0" test "$rc" -eq 0
check "info.json stays local (partial)" test -f "$LOCAL/s.info.json"
check "nothing for it on the server" test ! -e "$REMOTE/s.info.json"

echo
if [ "$fail" -eq 0 ]; then echo "libreget-mover-test: ok"; else echo "libreget-mover-test: FAIL"; fi
exit "$fail"
