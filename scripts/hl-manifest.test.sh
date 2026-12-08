#!/bin/bash
# Hermetic suite for `hl manifest` and `hl find`: stub rclone and secrets-run on PATH, a temp state dir. No network.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HL="$HERE/hl"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home" XDG_STATE_HOME="$TMP/state" XDG_CONFIG_HOME="$TMP/config"
FAKE="$TMP/fake"; FIX="$TMP/fix"
mkdir -p "$HOME" "$FAKE" "$FIX" "$XDG_CONFIG_HOME/secrets"
echo cache > "$XDG_CONFIG_HOME/secrets/backend"
export FIX
MANIFEST="$XDG_STATE_HOME/hl/manifest.tsv"

fail=0
check() { # $1 = name, rest = a condition; passes when it exits 0
  local name=$1; shift
  if "$@"; then echo "  ok  $name"; else echo "  FAIL $name"; fail=1; fi
}
fake() { printf '#!/bin/bash\n%s\n' "$2" > "$FAKE/$1"; chmod +x "$FAKE/$1"; }

fake secrets-run 'echo fixture'
# lsjson in rclone's shape (one object per line) from $FIX/<bucket>; a $FIX/<bucket>.down marker fails the listing.
fake rclone 'bucket="${!#}"; bucket="${bucket#homelab:}"
  printf "%s\n" "$*" >> "$FIX/$bucket.args"
  echo "["
  sep=""
  while IFS= read -r path; do
    printf "%s{\"Path\":\"%s\",\"Name\":\"x\",\"Size\":7,\"ModTime\":\"2026-01-02T03:04:05Z\",\"IsDir\":false}" "$sep" "$path"
    sep=",
"
  done < "$FIX/$bucket"
  [ ! -e "$FIX/$bucket.down" ] || exit 1
  printf "\n]\n"'

# files <bucket> <count>
files() { local i; : > "$FIX/$1"; for ((i = 1; i <= $2; i++)); do echo "dir/$1-file-$i.txt" >> "$FIX/$1"; done; }
run() { out=$(PATH="$FAKE:$PATH" "$HL" "$@" 2>"$TMP/stderr"); rc=$?; err=$(cat "$TMP/stderr"); }
lines() { wc -l < "$1" | tr -d ' '; }
has() { printf '%s' "$1" | grep -qF -- "$2"; }

echo "# usage"
run --help
check "help lists manifest" has "$out" "hl manifest"
check "help lists find" has "$out" "hl find"

echo "# no manifest"
run find anything
check "exits 1" test "$rc" -eq 1
check "names hl manifest" has "$err" "hl manifest"

echo "# built from two buckets"
files ssd 50; files hdd 49
printf '%s\n' 'Fotos/2024/Ärger am See.JPG' >> "$FIX/hdd"
run manifest
check "exits 0" test "$rc" -eq 0
check "100 lines" test "$(lines "$MANIFEST")" = 100
check "both buckets" test "$(cut -f1 "$MANIFEST" | sort -u | tr '\n' ' ')" = "hdd ssd "
check "bucket, path, size, time" grep -qxF "$(printf 'ssd\tdir/ssd-file-1.txt\t7\t2026-01-02T03:04:05Z')" "$MANIFEST"

check "hdd skips the unreadable and machine trees" grep -qF -- '--exclude /lost+found/** --exclude /restic/** --exclude /weatherorb-capture/**' "$FIX/hdd.args"
check "ssd skips nothing" sh -c '! grep -q -- --exclude "$1"' _ "$FIX/ssd.args"

echo "# find"
run find ärger SEE
check "two words, any case, umlaut" test "$(printf '%s\n' "$out" | cut -f2)" = 'Fotos/2024/Ärger am See.JPG'
check "count and age on stderr" has "$err" "manifest of 100 files, 0 h old"
run find ärger absent
check "every word must match" test -z "$out"
run find hdd
check "bucket column alone does not match a path without it" sh -c '! printf "%s" "$1" | grep -q "Fotos"' _ "$out"
run find file
check "capped at 50" test "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" = 50
check "says it capped" has "$err" "more than 50 matches"
run find -n 3 file
check "-n changes the cap" test "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" = 3
run find -n x file
check "bad -n exits 1" test "$rc" -eq 1
touch -t "$(date -v-3H +%Y%m%d%H%M.%S)" "$MANIFEST"
run find see
check "age in hours" has "$err" "3 h old"

echo "# a decomposed name is found by a typed umlaut"
cp "$MANIFEST" "$TMP/keep"
printf 'hdd\tHo\xcc\x88rbu\xcc\x88cher/a.mp3\t1\tx\n' >> "$MANIFEST"
run find hörbücher
check "NFD path matches" has "$out" "a.mp3"
cp "$TMP/keep" "$MANIFEST"

echo "# 9 % shrink replaces"
files ssd 41; files hdd 50
run manifest
check "exits 0" test "$rc" -eq 0
check "91 lines" test "$(lines "$MANIFEST")" = 91

echo "# 11 % shrink keeps the old file"
files ssd 50; files hdd 50
run manifest
cp "$MANIFEST" "$TMP/before"
touch -t "$(date -v-5H +%Y%m%d%H%M.%S)" "$MANIFEST"
files ssd 39
run manifest
check "exits 1" test "$rc" -eq 1
check "byte-identical" cmp -s "$TMP/before" "$MANIFEST"
check "old and new counts" has "$err" "100 files before, 89 now"
check "age of the kept file" has "$err" "5 h old"
check "no temp file left" test "$(ls "$XDG_STATE_HOME/hl")" = manifest.tsv

echo "# a failed listing keeps the old file"
files ssd 50; touch "$FIX/hdd.down"
run manifest
check "exits 1" test "$rc" -eq 1
check "byte-identical" cmp -s "$TMP/before" "$MANIFEST"
check "names the bucket" has "$err" "homelab:hdd"
check "no temp file left" test "$(ls "$XDG_STATE_HOME/hl")" = manifest.tsv

[ "$fail" -eq 0 ] && echo "hl-manifest: all green" || echo "hl-manifest: FAILURES"
exit "$fail"
