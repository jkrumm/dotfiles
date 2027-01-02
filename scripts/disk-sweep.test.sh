#!/bin/bash
# Hermetic suite for disk-sweep.sh: only the steps that touch nothing outside the fixtures.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP=$(mktemp -d)
trap 'chflags -R nouchg,nouappnd "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT
export HOME="$TMP/home"
mkdir -p "$HOME"
export DISK_SWEEP_TMPDIR="$TMP/tmproot"
T="$DISK_SWEEP_TMPDIR"
mkdir -p "$T"
# The second tmp root (/private/tmp on the mini) is a fixture too: no run may touch the real one.
SH="$TMP/shared-tmproot"; mkdir -p "$SH"; export DISK_SWEEP_SHARED_TMP="$SH"
FAKE="$TMP/fake"
mkdir -p "$FAKE"

fail=0
check() { # $1 = name, rest = a condition; passes when it exits 0
  local name=$1; shift
  if "$@"; then echo "  ok  $name"; else echo "  FAIL $name"; fail=1; fi
}
old() { touch -t "$(date -v-"$1"d +%Y%m%d%H%M)" "${@:2}"; }

# tmpdir: old entries go, fresh stay, an old one with an open file stays, Apple-owned stay.
mkdir "$T/old-dir" "$T/fresh-dir" "$T/held" "$T/com.apple.keep"
echo x > "$T/old-dir/f"; echo x > "$T/old-file"; echo x > "$T/fresh-file"
echo x > "$T/held/f"
mkdir "$T/old-dir-fresh-child"
echo x > "$T/old-dir-fresh-child/new"
old 5 "$T/old-dir-fresh-child"
old 5 "$T/old-dir/f" "$T/old-dir" "$T/old-file" "$T/held" "$T/com.apple.keep"
mkdir "$SH/old-shared" "$SH/fresh-shared" "$SH/held-shared"
echo x > "$SH/old-shared/f"; echo x > "$SH/fresh-shared/f"; echo x > "$SH/held-shared/f"
old 5 "$SH/old-shared/f" "$SH/old-shared" "$SH/held-shared/f" "$SH/held-shared"
sleep 60 > "$T/held/f" &
holder=$!
sleep 60 > "$SH/held-shared/f" &
holder2=$!

# The real lsof, asked only about the fixture file: a machine-wide scan costs ~10 s and adds nothing here.
printf '#!/bin/sh\nexec /usr/sbin/lsof -Fn -- "%s" "%s"\n' "$T/held/f" "$SH/held-shared/f" > "$FAKE/lsof-scoped"; chmod +x "$FAKE/lsof-scoped"
out=$(DISK_SWEEP_LSOF="$FAKE/lsof-scoped" bash "$HERE/disk-sweep.sh" tmpdir 2>&1); rc=$?
kill "$holder" "$holder2" 2>/dev/null; wait "$holder" "$holder2" 2>/dev/null
printf '%s\n' "$out" | sed 's/^/    | /'

check "exits 0" test "$rc" -eq 0
check "old tmp dir removed" test ! -e "$T/old-dir"
check "old tmp file removed" test ! -e "$T/old-file"
check "fresh tmp dir kept" test -d "$T/fresh-dir"
check "fresh tmp file kept" test -f "$T/fresh-file"
check "old tmp dir with an open file kept" test -f "$T/held/f"
check "Apple-owned tmp entry kept" test -d "$T/com.apple.keep"
check "old tmp dir holding a fresh file kept" test -f "$T/old-dir-fresh-child/new"
check "shared tmp: old entry removed" test ! -e "$SH/old-shared"
check "shared tmp: fresh entry kept" test -f "$SH/fresh-shared/f"
check "shared tmp: old entry held open kept" test -f "$SH/held-shared/f"
check "tmpdir: one summary line naming both roots" sh -c 'printf "%s" "$1" | grep -q "^tmpdir: .* removed from .* and "' _ "$out"
check "every step prints a size line" sh -c 'printf "%s\n" "$1" | grep -c "free space +" | grep -qx 2' _ "$out"

bash "$HERE/disk-sweep.sh" nonsense >/dev/null 2>&1; rc3=$?
check "unknown step exits 2" test "$rc3" -eq 2

# (a) lsof gives no answer: the open set cannot be trusted, so nothing is removed and the step fails.
printf '#!/bin/sh\nexit 2\n' > "$FAKE/lsof-dead"; chmod +x "$FAKE/lsof-dead"
printf '#!/bin/sh\necho p1; echo "n/not/under/root"; exit 1\n' > "$FAKE/lsof-partial"; chmod +x "$FAKE/lsof-partial"
T2="$TMP/tmproot2"; mkdir -p "$T2/stale" "$T2/stale2"
old 5 "$T2/stale" "$T2/stale2"
out4=$(DISK_SWEEP_TMPDIR="$T2" DISK_SWEEP_LSOF="$FAKE/lsof-dead" bash "$HERE/disk-sweep.sh" tmpdir 2>&1); rc4=$?
check "dead lsof: step fails" sh -c '[ "$1" -ne 0 ] && printf "%s" "$2" | grep -q "lsof gave no open-file set"' _ "$rc4" "$out4"
check "dead lsof: nothing removed" test -d "$T2/stale" -a -d "$T2/stale2"
DISK_SWEEP_TMPDIR="$T2" DISK_SWEEP_LSOF="$FAKE/lsof-partial" bash "$HERE/disk-sweep.sh" tmpdir >/dev/null 2>&1; rc5=$?
check "lsof exit 1 (partial open set): nothing removed, step fails" sh -c '[ "$1" -ne 0 ] && [ -d "$2/stale" ]' _ "$rc5" "$T2"

# (b) an old entry rm cannot remove: counted as left behind, step exits non-zero.
T3="$TMP/tmproot3"; mkdir -p "$T3/locked" "$T3/gone"
echo x > "$T3/locked/f"
old 5 "$T3/locked/f" "$T3/locked" "$T3/gone"
chflags uappnd "$T3/locked/f" # append-only: rm fails on it, and it is not the locked flag the sweep leaves out
printf '#!/bin/sh\necho p1; echo "n/not/under/root"; exit 0\n' > "$FAKE/lsof-none"; chmod +x "$FAKE/lsof-none"
out6=$(DISK_SWEEP_TMPDIR="$T3" DISK_SWEEP_LSOF="$FAKE/lsof-none" bash "$HERE/disk-sweep.sh" tmpdir 2>&1); rc6=$?
check "unremovable entry: step fails and says so" sh -c '[ "$1" -ne 0 ] && printf "%s" "$2" | grep -q "1 could not be"' _ "$rc6" "$out6"
check "unremovable entry: the removable one still went" test ! -e "$T3/gone"
chflags nouappnd "$T3/locked/f"

# (b2) a locked (uchg) entry is left out of the count and named, and the step stays green.
T5="$TMP/tmproot5"; mkdir -p "$T5/installer" "$T5/gone"
echo x > "$T5/installer/a.pkg"; echo x > "$T5/installer/other"; echo x > "$T5/locked-file"
old 5 "$T5/installer/a.pkg" "$T5/installer/other" "$T5/installer" "$T5/locked-file" "$T5/gone"
chflags uchg "$T5/installer/a.pkg" "$T5/locked-file"
out_l=$(DISK_SWEEP_TMPDIR="$T5" DISK_SWEEP_SHARED_TMP="" DISK_SWEEP_LSOF="$FAKE/lsof-none" bash "$HERE/disk-sweep.sh" tmpdir 2>&1); rc_l=$?
check "locked entry: step is green, one entry counted" sh -c '[ "$1" -eq 0 ] && printf "%s" "$2" | grep -q "^tmpdir: 1 entries"' _ "$rc_l" "$out_l"
check "locked entry: a directory and a file are skipped by name with a size" sh -c 'printf "%s\n" "$1" | grep -q "^tmpdir: skipped: .*/installer (.*[BKMG]):" && printf "%s\n" "$1" | grep -q "^tmpdir: skipped: .*/locked-file (.*[BKMG]):"' _ "$out_l"
check "locked entry: left whole, the other entry went" test -f "$T5/installer/a.pkg" -a -f "$T5/installer/other" -a -f "$T5/locked-file" -a ! -e "$T5/gone"
chflags nouchg "$T5/installer/a.pkg" "$T5/locked-file"

# (b3) a filled directory of another user is skipped, an empty one is not. A test cannot own a file as someone else, so a
# fake id makes every fixture another user's.
mkdir -p "$TMP/otheruser"; printf '#!/bin/sh\necho 54321\n' > "$TMP/otheruser/id"; chmod +x "$TMP/otheruser/id"
T6="$TMP/tmproot6"; mkdir -p "$T6/filled" "$T6/empty"; echo x > "$T6/filled/f"
old 5 "$T6/filled/f" "$T6/filled" "$T6/empty"
out_u=$(PATH="$TMP/otheruser:$PATH" DISK_SWEEP_TMPDIR="$T6" DISK_SWEEP_SHARED_TMP="" DISK_SWEEP_LSOF="$FAKE/lsof-none" bash "$HERE/disk-sweep.sh" tmpdir 2>&1); rc_u=$?
check "another user's filled directory: skipped by name, green; the empty one goes" sh -c '[ "$1" -eq 0 ] && [ -f "$2/filled/f" ] && [ ! -e "$2/empty" ] && printf "%s" "$3" | grep -q "^tmpdir: skipped: .*/filled "' _ "$rc_u" "$T6" "$out_u"

# bun-tmp: only a directory named like bun's extraction, over an hour old and held by nothing, goes.
BT="$TMP/buntmp-root"; mkdir -p "$BT"
for d in .86d2d7f2052277a7-1.package .f36cce92bc4b469-1A.leakprobe .fbf7e9fb1eb56516-1.fresh .aaaabbbbccccdddd-2.held .hidden-dir.old 86d2d7f2052277a7-1.plain; do mkdir "$BT/$d"; echo x > "$BT/$d/f"; done
echo x > "$BT/.0123456789abcdef-1.file"
touch -t "$(date -v-2H +%Y%m%d%H%M)" "$BT"/.86d* "$BT"/.f36* "$BT"/.aaaa* "$BT"/.hidden-dir.old "$BT"/86d* "$BT"/.0123*
BTR=$(cd "$BT" && pwd -P)
printf '#!/bin/sh\necho p1; echo "n%s/.aaaabbbbccccdddd-2.held/f"\n' "$BTR" > "$FAKE/lsof-bun"; chmod +x "$FAKE/lsof-bun"
out_bt=$(DISK_SWEEP_TMPDIR="$BT" DISK_SWEEP_LSOF="$FAKE/lsof-bun" bash "$HERE/disk-sweep.sh" bun-tmp 2>&1); rc_bt=$?
check "bun-tmp: exit 0, two removed" sh -c '[ "$1" -eq 0 ] && printf "%s" "$2" | grep -q "^bun-tmp: 2 abandoned"' _ "$rc_bt" "$out_bt"
check "bun-tmp: abandoned extractions gone" test ! -e "$BT/.86d2d7f2052277a7-1.package" -a ! -e "$BT/.f36cce92bc4b469-1A.leakprobe"
check "bun-tmp: a fresh one stays" test -d "$BT/.fbf7e9fb1eb56516-1.fresh"
check "bun-tmp: an open one stays" test -d "$BT/.aaaabbbbccccdddd-2.held"
check "bun-tmp: other names and plain files stay" test -d "$BT/.hidden-dir.old" -a -d "$BT/86d2d7f2052277a7-1.plain" -a -f "$BT/.0123456789abcdef-1.file"
mkdir "$BT/.1111222233334444-1.kept"; touch -t "$(date -v-2H +%Y%m%d%H%M)" "$BT/.1111222233334444-1.kept"
printf '#!/bin/sh\nexit 1\n' > "$FAKE/lsof-bun-dead"; chmod +x "$FAKE/lsof-bun-dead"
DISK_SWEEP_TMPDIR="$BT" DISK_SWEEP_LSOF="$FAKE/lsof-bun-dead" bash "$HERE/disk-sweep.sh" bun-tmp >/dev/null 2>&1; rc_bt2=$?
check "bun-tmp: no open set: step fails, nothing removed" sh -c '[ "$1" -ne 0 ] && [ -d "$2/.1111222233334444-1.kept" ]' _ "$rc_bt2" "$BT"

# tmpdir: an entry written again while rm works through the list is in use, not a failure; a stuck one still is.
T7="$TMP/tmproot7"; RW="$TMP/tmp-rewrite-bin"; mkdir -p "$T7" "$RW"
for f in rewritten stuck gone; do echo x > "$T7/$f"; done
# An old directory a live process writes into while rm works through it is in use too.
mkdir "$T7/written-into"; echo x > "$T7/written-into/goes"
old 5 "$T7/rewritten" "$T7/gone" "$T7/written-into/goes" "$T7/written-into"
cat > "$RW/rm" <<'RM'
#!/bin/sh
for a in "$@"; do
  case $a in
    -rf|--) ;;
    *half-stuck) /bin/rm -f -- "$a/goes" ;;
    *written-into) /bin/rm -f -- "$a/goes"; echo x > "$a/new" ;;
    *stuck) echo "rm: $a: Operation not permitted" >&2 ;;
    *) /bin/rm -rf -- "$a"; case $a in *rewritten) echo x > "$a" ;; esac ;;
  esac
done
exit 0
RM
chmod +x "$RW/rm"
printf '#!/bin/sh\necho p1; echo "n/not/under/root"; exit 0\n' > "$FAKE/lsof-none"; chmod +x "$FAKE/lsof-none"
out_w=$(PATH="$RW:$PATH" DISK_SWEEP_TMPDIR="$T7" DISK_SWEEP_SHARED_TMP="" DISK_SWEEP_LSOF="$FAKE/lsof-none" bash "$HERE/disk-sweep.sh" tmpdir 2>&1); rc_w=$?
check "tmpdir: a rewritten entry is named as skipped, the step stays green" sh -c '[ "$1" -eq 0 ] && printf "%s" "$2" | grep -q "^tmpdir: skipped: 2 entr(ies) of .* written again"' _ "$rc_w" "$out_w"
old 5 "$T7/rewritten" "$T7/stuck"
# A directory rm empties in part before it fails has a new mtime and nothing written in it: it is left, not rewritten.
mkdir "$T7/half-stuck"; echo x > "$T7/half-stuck/goes"; echo x > "$T7/half-stuck/stays"
old 5 "$T7/half-stuck/goes" "$T7/half-stuck/stays" "$T7/half-stuck"
out_w2=$(PATH="$RW:$PATH" DISK_SWEEP_TMPDIR="$T7" DISK_SWEEP_SHARED_TMP="" DISK_SWEEP_LSOF="$FAKE/lsof-none" bash "$HERE/disk-sweep.sh" tmpdir 2>&1); rc_w2=$?
check "tmpdir: a stale survivor and a half-removed directory fail the step, the rewritten one not counted, with what rm said" sh -c '[ "$1" -ne 0 ] && printf "%s" "$2" | grep -q "(2 could not be)" && printf "%s" "$2" | grep -q "^tmpdir: rm: .*stuck: Operation not permitted"' _ "$rc_w2" "$out_w2"

# node-cache: no age pass: a file not written for days stays while the directory is under its cap; directories stay.
NC="$TMP/nodecache-root"; mkdir -p "$NC/node-compile-cache/sub"
echo x > "$NC/node-compile-cache/old-entry"; echo x > "$NC/node-compile-cache/sub/old2"; echo x > "$NC/node-compile-cache/fresh-entry"
old 5 "$NC/node-compile-cache/old-entry" "$NC/node-compile-cache/sub/old2"
out_nc=$(DISK_SWEEP_TMPDIR="$NC" bash "$HERE/disk-sweep.sh" node-cache 2>&1); rc_nc=$?
check "node-cache: exit 0" test "$rc_nc" -eq 0
check "node-cache: under the cap, old files kept, nested too" sh -c '[ -f "$1/old-entry" ] && [ -f "$1/sub/old2" ]' _ "$NC/node-compile-cache"
check "node-cache: fresh file and directories kept" sh -c '[ -f "$1/fresh-entry" ] && [ -d "$1/sub" ]' _ "$NC/node-compile-cache"
check "node-cache: summary counts none over the cap" sh -c 'printf "%s" "$1" | grep -q "^node-cache: 0 file(s) over the cap removed"' _ "$out_nc"
NCC="$TMP/nodecache-cap"; mkdir -p "$NCC/node-compile-cache/sub"
head -c 65536 /dev/urandom > "$NCC/node-compile-cache/sub/older"; head -c 65536 /dev/urandom > "$NCC/node-compile-cache/newer"
old 1 "$NCC/node-compile-cache/sub/older"
out_ncc=$(DISK_SWEEP_TMPDIR="$NCC" DISK_SWEEP_NODE_CACHE_MAX_KB=100 bash "$HERE/disk-sweep.sh" node-cache 2>&1); rc_ncc=$?
check "node-cache cap: the oldest written goes, the newest stays" sh -c '[ "$1" -eq 0 ] && [ ! -e "$2/sub/older" ] && [ -f "$2/newer" ]' _ "$rc_ncc" "$NCC/node-compile-cache"
check "node-cache cap: summary counts it" sh -c 'printf "%s" "$1" | grep -q "1 file(s) over the cap removed"' _ "$out_ncc"
out_nc2=$(DISK_SWEEP_TMPDIR="$TMP/no-such-tmp" bash "$HERE/disk-sweep.sh" node-cache 2>&1); rc_nc2=$?
check "node-cache: no cache dir: skipped, exit 0" sh -c '[ "$1" -eq 0 ] && printf "%s" "$2" | grep -q "node-cache: skipped"' _ "$rc_nc2" "$out_nc2"
# bun-transpiler-cache: an entry bun rewrote after the listing is regenerated, not a failure; one that stays stale is.
# Two go, so counting the gone (count_gone) in place of the stale cannot give the same number.
BC="$TMP/bun-rewrite"; RB="$TMP/rewrite-bin"; mkdir -p "$BC" "$RB"
for f in rewritten stuck gone gone2; do echo x > "$BC/$f.pile"; done
old 2 "$BC/rewritten.pile" "$BC/stuck.pile" "$BC/gone.pile" "$BC/gone2.pile"
# Stands in for rm: "stuck" is never removed; "rewritten" is removed and comes back as a fresh write.
cat > "$RB/rm" <<'RM'
#!/bin/sh
for a in "$@"; do
  case $a in
    -f|--) ;;
    *stuck*) ;;
    *) /bin/rm -f -- "$a"; case $a in *rewritten*) echo x > "$a" ;; esac ;;
  esac
done
exit 0
RM
chmod +x "$RB/rm"
out_rw=$(PATH="$RB:$PATH" DISK_SWEEP_BUN_CACHE="$BC" bash "$HERE/disk-sweep.sh" bun-transpiler-cache 2>&1); rc_rw=$?
check "bun-transpiler-cache: a stale entry that stays fails the step" sh -c '[ "$1" -ne 0 ] && printf "%s" "$2" | grep -q "bun-transpiler-cache: FAILED"' _ "$rc_rw" "$out_rw"
check "bun-transpiler-cache: only the stale survivor is counted, not the rewritten entry" sh -c 'printf "%s" "$1" | grep -q "(1 could not be)"' _ "$out_rw"
check "bun-transpiler-cache: the rewritten entry is left in place" test -f "$BC/rewritten.pile"

# drop_unterminated: a list cut short mid-entry (a full disk) loses only the cut fragment; rm never sees a cut path.
DL="$TMP/cut-list"; printf '%s\0%s\0%s' "$T/alpha" "$T/beta" "$T/gam" > "$DL"
printf '%s\0%s\0' "$T/alpha" "$T/beta" > "$DL.want"
sed -n '/^drop_unterminated() {/,/^}/p' "$HERE/disk-sweep.sh" > "$TMP/drop-helper.sh"
bash -c '. "$1"; drop_unterminated "$2"' _ "$TMP/drop-helper.sh" "$DL"; rc_dl=$?
check "drop_unterminated: exit 0 and only the cut entry goes" sh -c '[ "$1" -eq 0 ] && cmp -s "$2" "$2.want"' _ "$rc_dl" "$DL"

# ktrace: a top-level instruments trace over an hour old goes (1 GiB, sparse); one held open, a fresh one, a bundle with a fresh
# write inside and a non-trace file stay.
KT="$TMP/ktrace-root"; mkdir -p "$KT/Run.trace"
for f in instruments-old.ktrace instruments-held.ktrace instruments-fresh.ktrace; do dd if=/dev/zero of="$KT/$f" bs=1 count=0 seek=1073741824 2>/dev/null; done
echo x > "$KT/Run.trace/f"; echo x > "$KT/notes.txt"
touch -t "$(date -v-2H +%Y%m%d%H%M)" "$KT/instruments-old.ktrace" "$KT/instruments-held.ktrace" "$KT/Run.trace" "$KT/notes.txt"
KTR=$(cd "$KT" && pwd -P)
printf '#!/bin/sh\necho p1; echo "n%s/instruments-held.ktrace"\n' "$KTR" > "$FAKE/lsof-ktrace"; chmod +x "$FAKE/lsof-ktrace"
out_kt=$(DISK_SWEEP_TMPDIR="$KT" DISK_SWEEP_LSOF="$FAKE/lsof-ktrace" bash "$HERE/disk-sweep.sh" ktrace 2>&1); rc_kt=$?
check "ktrace: exit 0, one trace removed" sh -c '[ "$1" -eq 0 ] && printf "%s" "$2" | grep -q "^ktrace: 1 trace(s) over an hour old removed"' _ "$rc_kt" "$out_kt"
check "ktrace: 1 GiB trace over an hour old removed" test ! -e "$KT/instruments-old.ktrace"
check "ktrace: trace held open kept" test -f "$KT/instruments-held.ktrace"
check "ktrace: fresh trace kept" test -f "$KT/instruments-fresh.ktrace"
check "ktrace: bundle with a fresh write inside kept" test -f "$KT/Run.trace/f"
check "ktrace: other files kept" test -f "$KT/notes.txt"
dd if=/dev/zero of="$KT/instruments-dead.ktrace" bs=1 count=0 seek=1073741824 2>/dev/null
touch -t "$(date -v-2H +%Y%m%d%H%M)" "$KT/instruments-dead.ktrace"
out_kt2=$(DISK_SWEEP_TMPDIR="$KT" DISK_SWEEP_LSOF="$FAKE/lsof-dead" bash "$HERE/disk-sweep.sh" ktrace 2>&1); rc_kt2=$?
check "ktrace: no open-file set names the cause" sh -c 'printf "%s" "$1" | grep -q "lsof gave no open-file set"' _ "$out_kt2"
check "ktrace: no open-file set: step fails, nothing removed" sh -c '[ "$1" -ne 0 ] && [ -f "$2/instruments-dead.ktrace" ]' _ "$rc_kt2" "$KT"

# bun-transpiler-cache: a .pile over a day goes, nested too; a fresh .pile and a non-.pile file stay; no cache: skipped.
BC="$TMP/bun-cache-root"; mkdir -p "$BC/@t@/sub"
echo x > "$BC/@t@/old.pile"; echo x > "$BC/@t@/sub/old2.pile"; echo x > "$BC/@t@/fresh.pile"; echo x > "$BC/@t@/keep.txt"
old 5 "$BC/@t@/old.pile" "$BC/@t@/keep.txt"
old 2 "$BC/@t@/sub/old2.pile"
out_bc=$(DISK_SWEEP_BUN_CACHE="$BC" bash "$HERE/disk-sweep.sh" bun-transpiler-cache 2>&1); rc_bc=$?
check "bun-transpiler-cache: exit 0, two files removed" sh -c '[ "$1" -eq 0 ] && printf "%s" "$2" | grep -q "^bun-transpiler-cache: 2 .pile file(s) not written for a day removed"' _ "$rc_bc" "$out_bc"
check "bun-transpiler-cache: old .pile files gone, nested too" sh -c '[ ! -e "$1/@t@/old.pile" ] && [ ! -e "$1/@t@/sub/old2.pile" ]' _ "$BC"
check "bun-transpiler-cache: fresh .pile and other files kept" sh -c '[ -f "$1/@t@/fresh.pile" ] && [ -f "$1/@t@/keep.txt" ]' _ "$BC"
out_bc2=$(DISK_SWEEP_BUN_CACHE="$TMP/no-bun-cache" bash "$HERE/disk-sweep.sh" bun-transpiler-cache 2>&1); rc_bc2=$?
check "bun-transpiler-cache: no cache dir: skipped, exit 0" sh -c '[ "$1" -eq 0 ] && printf "%s" "$2" | grep -q "bun-transpiler-cache: skipped"' _ "$rc_bc2" "$out_bc2"

if [ "$(id -u)" -ne 0 ]; then
# A read-only tree is emptied: its entries are made writable first (the Go module cache is written 0555).
mkdir -p "$T/ro/sub"; echo x > "$T/ro/sub/f"; old 5 "$T/ro/sub/f" "$T/ro/sub" "$T/ro"; chmod 555 "$T/ro/sub"
out_ro=$(DISK_SWEEP_LSOF="$FAKE/lsof-none" bash "$HERE/disk-sweep.sh" tmpdir 2>&1); rc_ro=$?
check "tmpdir: a read-only tree is removed, exit 0" sh -c '[ "$1" -eq 0 ] && [ ! -e "$2/ro" ] && printf "%s" "$3" | grep -q "^tmpdir: [0-9]* entries"' _ "$rc_ro" "$T" "$out_ro"
else echo "  skip  tmpdir: read-only tree (root ignores mode bits)"; fi

# Kept, whatever their age: a directory holding a live socket (a daemon's), a lock file in the shared root, and a
# directory find cannot read in full (judged recent, so a partial listing never removes its readable siblings).
mkdir -p "$T/sock-dir" "$T/unread/locked"
(cd "$T/sock-dir" && perl -MSocket -e 'socket(S, PF_UNIX, SOCK_STREAM, 0) or die; bind(S, pack_sockaddr_un($ARGV[0])) or die "bind: $!"' s.sock)
echo x > "$SH/iris.lock"; echo x > "$T/unread/locked/f"
old 5 "$T/sock-dir/s.sock" "$T/sock-dir" "$SH/iris.lock" "$T/unread/locked/f" "$T/unread/locked" "$T/unread"
if [ "$(id -u)" -ne 0 ]; then chmod 000 "$T/unread/locked"; fi
out_k=$(DISK_SWEEP_LSOF="$FAKE/lsof-none" bash "$HERE/disk-sweep.sh" tmpdir 2>&1)
chmod 755 "$T/unread/locked" 2>/dev/null
check "fixture: a socket exists" test -S "$T/sock-dir/s.sock"
check "tmpdir: the run prints its summary line" sh -c 'printf "%s" "$1" | grep -q "^tmpdir: "' _ "$out_k"
check "tmpdir: a directory holding a live socket is kept" test -S "$T/sock-dir/s.sock"
check "tmpdir: a lock file in the shared root is kept" test -f "$SH/iris.lock"
if [ "$(id -u)" -ne 0 ]; then check "tmpdir: a directory find cannot read in full is kept" test -d "$T/unread"; else echo "  skip  tmpdir: unreadable directory (root reads mode 000)"; fi

# -user only on the shared root; $TMPDIR keeps its reach. Sockets are excluded from both. A recording find shows the argv.
mkdir -p "$TMP/argvlog"
cat > "$TMP/argvlog/find" <<'FIND2'
#!/bin/sh
case " $* " in *" -mmin +4320 "*) printf '%s\n' "$*" >> "$FAKE_FIND_ARGV" ;; esac
exec /usr/bin/find "$@"
FIND2
chmod +x "$TMP/argvlog/find"
export FAKE_FIND_ARGV="$TMP/find-argv.log"; : > "$FAKE_FIND_ARGV"
PATH="$TMP/argvlog:$PATH" DISK_SWEEP_LSOF="$FAKE/lsof-none" bash "$HERE/disk-sweep.sh" tmpdir >/dev/null 2>&1
SHR=$(cd "$SH" && pwd -P); TR=$(cd "$T" && pwd -P)   # the script searches the resolved roots (/private/var/...)
check "tmpdir: the shared root's find is limited to this user" sh -c 'grep -F "$1 -mindepth" "$2" | grep -q -- "-user"' _ "$SHR" "$FAKE_FIND_ARGV"
check "tmpdir: the TMPDIR find keeps its reach (no -user)" sh -c 'grep -F "$1 -mindepth" "$2" | grep -vq -- "-user"' _ "$TR" "$FAKE_FIND_ARGV"
check "tmpdir: sockets are never candidates" grep -q -- '! -type s' "$FAKE_FIND_ARGV"

# node-cache: a subdirectory it cannot list fails the step, and nothing is removed though the files are over the cap (cap 1 KiB).
NC2="$TMP/nodecache-locked"; mkdir -p "$NC2/node-compile-cache/locked" "$NC2/node-compile-cache/other"
echo x > "$NC2/node-compile-cache/locked/f"; echo x > "$NC2/node-compile-cache/other/stale"
old 5 "$NC2/node-compile-cache/locked/f" "$NC2/node-compile-cache/other/stale"
if [ "$(id -u)" -ne 0 ]; then chmod 000 "$NC2/node-compile-cache/locked"
out_nc3=$(DISK_SWEEP_NODE_CACHE_MAX_KB=1 DISK_SWEEP_TMPDIR="$NC2" bash "$HERE/disk-sweep.sh" node-cache 2>&1); rc_nc3=$?
chmod 755 "$NC2/node-compile-cache/locked"
check "node-cache: unlistable subdirectory fails the step" sh -c '[ "$1" -ne 0 ] && printf "%s" "$2" | grep -q "node-cache: FAILED: find over"' _ "$rc_nc3" "$out_nc3"
check "node-cache: nothing removed when the listing is partial" test -f "$NC2/node-compile-cache/other/stale"
fi

# (c) find loses an entry mid-listing (exit 1, "No such file or directory"): not a failure, the rest still goes.
# Any other find error still fails the step with nothing removed.
cat > "$FAKE/find" <<'FIND'
#!/bin/sh
case " $* " in
  *" -flags "*)
    /usr/bin/find "$@"
    case "$FAKE_FIND_MODE" in
      vanish) echo "find: $4/.vanished.package: No such file or directory" >&2; exit 1 ;;
      denied) echo "find: $4/private: Permission denied" >&2; exit 1 ;;
    esac ;;
  *) exec /usr/bin/find "$@" ;;
esac
FIND
chmod +x "$FAKE/find"
findsweep() { # $1 = FAKE_FIND_MODE, $2 = tmp root
  PATH="$FAKE:$PATH" FAKE_FIND_MODE="$1" DISK_SWEEP_TMPDIR="$2" DISK_SWEEP_LSOF="$FAKE/lsof-none" bash "$HERE/disk-sweep.sh" tmpdir 2>&1
}
T4="$TMP/tmproot4"; mkdir -p "$T4/stale"; old 5 "$T4/stale"
out13=$(findsweep vanish "$T4"); rc13=$?
check "find loses an entry mid-listing: exit 0, stale entry removed" sh -c '[ "$1" -eq 0 ] && [ ! -e "$2/stale" ] && ! printf "%s" "$3" | grep -q FAILED' _ "$rc13" "$T4" "$out13"
T5="$TMP/tmproot5"; mkdir -p "$T5/stale"; old 5 "$T5/stale"
out14=$(findsweep denied "$T5"); rc14=$?
check "find permission error: step fails, nothing removed" sh -c '[ "$1" -ne 0 ] && [ -d "$2/stale" ] && printf "%s" "$3" | grep -q "find over"' _ "$rc14" "$T5" "$out14"

# (d) pkg-caches with no package manager on PATH: an over-cap npm cache is removed, the rest is silent.
mkdir -p "$HOME/.npm/_cacache"; echo x > "$HOME/.npm/_cacache/blob"
out7=$(PATH=/usr/bin:/bin DISK_SWEEP_NPM_MAX_GB=0 /bin/bash "$HERE/disk-sweep.sh" pkg-caches 2>&1); rc7=$?
check "pkg-caches: npm cache removed, exit 0" sh -c '[ "$1" -eq 0 ] && [ ! -e "$2/.npm/_cacache" ] && printf "%s" "$3" | grep -q "npm cache removed"' _ "$rc7" "$HOME" "$out7"
check "pkg-caches: absent tools stay silent" sh -c '! printf "%s" "$1" | grep -qE "uv|brew|bun"' _ "$out7"
# (d2) Go module cache: read-only files and dirs, removed over the cap, kept under it.
GM="$TMP/gomod"; mkdir -p "$GM/github.com/x/y@v1"; echo x > "$GM/github.com/x/y@v1/f"; chmod -R a-w "$GM"
out7b=$(PATH=/usr/bin:/bin DISK_SWEEP_GOMODCACHE="$GM" /bin/bash "$HERE/disk-sweep.sh" pkg-caches 2>&1); rc7b=$?
check "pkg-caches: go modcache under cap kept, exit 0" sh -c '[ "$1" -eq 0 ] && [ -e "$2/github.com/x/y@v1/f" ] && printf "%s" "$3" | grep -q "go modcache .* MB under cap"' _ "$rc7b" "$GM" "$out7b"
out7c=$(PATH=/usr/bin:/bin DISK_SWEEP_GO_MAX_MB=0 DISK_SWEEP_GOMODCACHE="$GM" /bin/bash "$HERE/disk-sweep.sh" pkg-caches 2>&1); rc7c=$?
check "pkg-caches: read-only go modcache over cap removed, exit 0" sh -c '[ "$1" -eq 0 ] && [ ! -e "$2" ] && printf "%s" "$3" | grep -q "go modcache removed"' _ "$rc7c" "$GM" "$out7c"
# (e) bun cache: only entries no tree clones are removed. A fresh one (its install may not have cloned it yet) stays.
BB="$TMP/bunbin"; mkdir -p "$BB"; ln -s "$(command -v bun)" "$BB/bun"
BC="$HOME/.bun/install/cache"
mkdir -p "$BC/used@1.0.0@@@1/lib" "$BC/unused@1.0.0@@@1" "$BC/@x/used@1.0.0@@@1" "$BC/@x/unused@1.0.0@@@1" "$BC/@x/unused" "$TMP/node_modules"
for f in "$BC/used@1.0.0@@@1/lib/f" "$BC/unused@1.0.0@@@1/f" "$BC/@x/used@1.0.0@@@1/f" "$BC/@x/unused@1.0.0@@@1/f"; do head -c 8192 /dev/urandom > "$f"; done
cp -c "$BC/used@1.0.0@@@1/lib/f" "$TMP/node_modules/a"; cp -c "$BC/@x/used@1.0.0@@@1/f" "$TMP/node_modules/b"
ln -s "$BC/@x/unused@1.0.0@@@1" "$BC/@x/unused/1.0.0@@@1"
mkdir -p "$BC.sweep-aside/old"
out_fresh=$(PATH="$BB:/usr/bin:/bin" /bin/bash "$HERE/disk-sweep.sh" pkg-caches 2>&1); rc_fresh=$?
check "pkg-caches bun: an entry under an hour old is kept" sh -c '[ "$1" -eq 0 ] && [ -f "$2/unused@1.0.0@@@1/f" ] && printf "%s" "$3" | grep -q "pruned 0 of 4"' _ "$rc_fresh" "$BC" "$out_fresh"
out_bun=$(PATH="$BB:/usr/bin:/bin" DISK_SWEEP_BUN_GRACE_MIN=0 /bin/bash "$HERE/disk-sweep.sh" pkg-caches 2>&1); rc_bun=$?
check "pkg-caches bun: entries no tree clones are removed, exit 0" sh -c '[ "$1" -eq 0 ] && [ ! -e "$2/unused@1.0.0@@@1" ] && [ ! -e "$2/@x/unused@1.0.0@@@1" ] && printf "%s" "$3" | grep -q "pruned 2 of 4"' _ "$rc_bun" "$BC" "$out_bun"
check "pkg-caches bun: cloned entries are kept" sh -c '[ -f "$1/used@1.0.0@@@1/lib/f" ] && [ -f "$1/@x/used@1.0.0@@@1/f" ]' _ "$BC"
check "pkg-caches bun: the removed entry's index link and the aside dir are gone" sh -c '[ ! -L "$1/@x/unused/1.0.0@@@1" ] && [ ! -e "$1.sweep-aside" ]' _ "$BC"
rm -rf "$HOME/.bun"
# (f) one entry cannot be removed (a read-only directory inside it): the others still go, and the step fails.
mkdir -p "$BC/a-locked@1.0.0@@@1/ro" "$BC/b@1.0.0@@@1" "$BC/c@1.0.0@@@1"
for f in "$BC/a-locked@1.0.0@@@1/ro/f" "$BC/b@1.0.0@@@1/f" "$BC/c@1.0.0@@@1/f"; do head -c 8192 /dev/urandom > "$f"; done
chmod 555 "$BC/a-locked@1.0.0@@@1/ro"
out_lock=$(PATH="$BB:/usr/bin:/bin" DISK_SWEEP_BUN_GRACE_MIN=0 /bin/bash "$HERE/disk-sweep.sh" pkg-caches 2>&1); rc_lock=$?
check "pkg-caches bun: a failed removal fails the step and blocks no other entry" sh -c '[ "$1" -ne 0 ] && [ ! -e "$2/b@1.0.0@@@1" ] && [ ! -e "$2/c@1.0.0@@@1" ] && printf "%s" "$3" | grep -q "bun cache prune FAILED"' _ "$rc_lock" "$BC" "$out_lock"
chmod -R u+w "$HOME/.bun"; rm -rf "$HOME/.bun"

# (e) uv prune: a busy cache lock is a skip naming the holder (step ok, rc 0); any other uv error fails the step.
cat > "$FAKE/uv" <<'UV'
#!/bin/sh
case "$1 $2" in
  "cache dir") echo "$FAKE_UV_DIR" ;;
  "cache prune")
    echo "seen UV_LOCK_TIMEOUT=$UV_LOCK_TIMEOUT" >> "$FAKE_UV_LOG"
    if [ "$3" = "--force" ]; then
      echo "seen --force" >> "$FAKE_UV_LOG"
      [ "$FAKE_UV_MODE" = busy-stuck ] && { echo "error: forced prune broke" >&2; exit 2; }
      echo "Pruning cache at: $FAKE_UV_DIR"; exit 0
    fi
    case "$FAKE_UV_MODE" in
      busy|busy-stuck) echo "error: Timeout ($UV_LOCK_TIMEOUT s) when waiting for lock on \`$FAKE_UV_DIR\` at \`$FAKE_UV_DIR/.lock\`, is another uv process running?" >&2; exit 2 ;;
      error) echo "error: failed to read cache entry" >&2; exit 2 ;;
      *) echo "Pruning cache at: $FAKE_UV_DIR"; exit 0 ;;
    esac ;;
esac
UV
printf '#!/bin/sh\necho 4242\necho 4343\n' > "$FAKE/lsof-holder"
chmod +x "$FAKE/uv" "$FAKE/lsof-holder"
export FAKE_UV_DIR="$TMP/uvcache" FAKE_UV_LOG="$TMP/uv.log"
uvsweep() { # $1 = FAKE_UV_MODE
  PATH="$FAKE:/usr/bin:/bin" FAKE_UV_MODE="$1" DISK_SWEEP_LSOF="$FAKE/lsof-holder" /bin/bash "$HERE/disk-sweep.sh" pkg-caches 2>&1
}
out8=$(uvsweep busy); rc8=$?
check "uv lock busy: pruned past the lock, names the holder, exit 0" sh -c '[ "$1" -eq 0 ] && printf "%s" "$2" | grep -q "uv pruned past the lock held by pid 4242" && ! printf "%s" "$2" | grep -q FAILED' _ "$rc8" "$out8"
check "uv lock busy: probes with the short lock timeout, then forces" sh -c 'grep -qx "seen UV_LOCK_TIMEOUT=20" "$1" && grep -qx "seen --force" "$1"' _ "$FAKE_UV_LOG"
out8b=$(uvsweep busy-stuck); rc8b=$?
check "uv lock busy and the forced prune fails: step fails, exit 1" sh -c '[ "$1" -eq 1 ] && printf "%s" "$2" | grep -q "uv prune FAILED: error: forced prune broke"' _ "$rc8b" "$out8b"
out9=$(uvsweep error); rc9=$?
check "uv real error: step fails, exit 1" sh -c '[ "$1" -eq 1 ] && printf "%s" "$2" | grep -q "uv prune FAILED: error: failed to read cache entry"' _ "$rc9" "$out9"
out10=$(uvsweep ok); rc10=$?
check "uv prune ok: pruned, exit 0" sh -c '[ "$1" -eq 0 ] && printf "%s" "$2" | grep -q "uv pruned"' _ "$rc10" "$out10"

# (e2) node-versions: a version goes only when no alias, pin, global package, open file, plist, newest-of-major or 14-day rule holds it.
NV="$HOME/.local/share/fnm"
for v in v20.1.0 v20.2.0 v20.3.0 v20.4.0 v20.5.0 v20.6.0 v20.6.1 v20.7.0 v20.8.0 v20.9.0 v20.10.0; do mkdir -p "$NV/node-versions/$v/installation/lib/node_modules/npm"; done
mkdir -p "$NV/node-versions/v20.4.0/installation/lib/node_modules/some-cli" "$NV/aliases" "$HOME/SourceRoot/nvpin/.claude/worktrees/w" "$HOME/Library/LaunchAgents"
ln -s "$NV/node-versions/v20.1.0/installation" "$NV/aliases/default"
echo "v20.2.0" > "$HOME/SourceRoot/nvpin/.nvmrc"
echo "20.3" > "$HOME/SourceRoot/nvpin/.claude/worktrees/w/.node-version"
echo "<string>$NV/node-versions/v20.6.0/installation/bin/node</string>" > "$HOME/Library/LaunchAgents/nv.plist"
echo "<string>$NV/node-versions/v20.6.1</string>" >> "$HOME/Library/LaunchAgents/nv.plist"
for v in v20.1.0 v20.2.0 v20.3.0 v20.4.0 v20.5.0 v20.6.0 v20.6.1 v20.8.0 v20.9.0 v20.10.0; do old 30 "$NV/node-versions/$v"; done
printf '#!/bin/sh\necho "n%s"\n' "$(cd "$NV/node-versions" && pwd -P)/v20.5.0/installation/bin/node" > "$FAKE/lsof-node"; chmod +x "$FAKE/lsof-node"
DISK_SWEEP_LSOF="$FAKE/lsof-dead" bash "$HERE/disk-sweep.sh" node-versions >/dev/null 2>&1; rc_nv0=$?
check "node-versions: no open set: step fails, nothing removed" sh -c '[ "$1" -ne 0 ] && [ -d "$2/v20.8.0" ]' _ "$rc_nv0" "$NV/node-versions"
for lock in "000 $HOME/Library/LaunchAgents/nv.plist" "000 $HOME/Library/LaunchAgents" "444 $HOME/Library/LaunchAgents" "000 $NV/aliases" "444 $NV/aliases"; do
  locked=${lock#* }
  mode=$(stat -f %Lp "$locked"); chmod "${lock%% *}" "$locked"
  DISK_SWEEP_LSOF="$FAKE/lsof-node" bash "$HERE/disk-sweep.sh" node-versions >/dev/null 2>&1; rc_nvl=$?
  chmod "$mode" "$locked"
  check "node-versions: ${locked##*/} at mode ${lock%% *}: step fails, nothing removed" sh -c '[ "$1" -ne 0 ] && [ -d "$2/v20.8.0" ]' _ "$rc_nvl" "$NV/node-versions"
done
out_nv=$(DISK_SWEEP_LSOF="$FAKE/lsof-node" bash "$HERE/disk-sweep.sh" node-versions 2>&1); rc_nv=$?
check "node-versions: exit 0, names what went" sh -c '[ "$1" -eq 0 ] && printf "%s" "$2" | grep -qF "2 unused Node version(s) removed (v20.9.0 v20.8.0)"' _ "$rc_nv" "$out_nv"
for v in v20.8.0 v20.9.0; do check "node-versions: $v (no reason to stay) removed" test ! -e "$NV/node-versions/$v"; done
for v in v20.1.0:alias v20.2.0:nvmrc v20.3.0:worktree-pin v20.4.0:global v20.5.0:held v20.6.0:plist v20.6.1:plist-bare-dir v20.7.0:fresh v20.10.0:newest; do
  check "node-versions: ${v#*:} keeps ${v%:*}" test -d "$NV/node-versions/${v%:*}"
done
rm -rf "$NV" "$HOME/SourceRoot/nvpin" "$HOME/Library/LaunchAgents/nv.plist"

# (e3) rust-toolchains: a numbered release goes only when no settings entry, pin, open file, plist or 14-day rule holds it.
RH="$HOME/.rustup"
for v in 1.80.0 1.81.0 1.82.0 1.83 1.84.0 1.85.0 1.86.0 1.87.0; do mkdir -p "$RH/toolchains/$v-aarch64-apple-darwin"; done
mkdir -p "$RH/toolchains/stable-aarch64-apple-darwin" "$HOME/SourceRoot/rspin/.claude/worktrees/w" "$HOME/SourceRoot/rspin-legacy"
printf 'default_toolchain = "stable-aarch64-apple-darwin"\n[overrides]\n"/x" = "1.81.0-aarch64-apple-darwin"\n' >"$RH/settings.toml"
printf '[toolchain]\nchannel = "1.82.0"\n' >"$HOME/SourceRoot/rspin/.claude/worktrees/w/rust-toolchain.toml"
echo "1.83" >"$HOME/SourceRoot/rspin-legacy/rust-toolchain"
echo "<string>$RH/toolchains/1.84.0-aarch64-apple-darwin/bin/cargo</string>" >"$HOME/Library/LaunchAgents/rs.plist"
for v in "$RH"/toolchains/*; do case $v in *1.86.0*) ;; *) old 30 "$v" ;; esac; done
printf '#!/bin/sh\necho "n%s"\n' "$(cd "$RH/toolchains" && pwd -P)/1.85.0-aarch64-apple-darwin/bin/rustc" >"$FAKE/lsof-rust"
printf '#!/bin/sh\nrm -rf "${RUSTUP_HOME:?}/toolchains/$3"\n' >"$FAKE/rustup"
chmod +x "$FAKE/lsof-rust" "$FAKE/rustup"
DISK_SWEEP_RUSTUP="$FAKE/rustup" DISK_SWEEP_LSOF="$FAKE/lsof-dead" bash "$HERE/disk-sweep.sh" rust-toolchains >/dev/null 2>&1; rc_rs0=$?
check "rust-toolchains: no open set: step fails, nothing removed" sh -c '[ "$1" -ne 0 ] && [ -d "$2/1.80.0-aarch64-apple-darwin" ]' _ "$rc_rs0" "$RH/toolchains"
out_rs=$(DISK_SWEEP_RUSTUP="$FAKE/rustup" DISK_SWEEP_LSOF="$FAKE/lsof-rust" bash "$HERE/disk-sweep.sh" rust-toolchains 2>&1); rc_rs=$?
check "rust-toolchains: exit 0, names what went" sh -c '[ "$1" -eq 0 ] && printf "%s" "$2" | grep -qF "2 unused Rust toolchain(s) removed (1.80.0-aarch64-apple-darwin 1.87.0-aarch64-apple-darwin)"' _ "$rc_rs" "$out_rs"
for v in 1.81.0 1.82.0 1.83 1.84.0 1.85.0 1.86.0; do check "rust-toolchains: $v is held" test -d "$RH/toolchains/$v-aarch64-apple-darwin"; done
check "rust-toolchains: stable stays" test -d "$RH/toolchains/stable-aarch64-apple-darwin"

# (f) lima-cache: an image untouched for 2 days goes, a fresh one stays.
L="$HOME/Library/Caches/lima/download/by-url-sha256"; mkdir -p "$L/stale" "$L/fresh"
echo x > "$L/stale/data"; echo x > "$L/fresh/data"
old 2 "$L/stale/data" "$L/stale"
printf "#!/bin/sh\nexit 1\n" > "$FAKE/pgrep-none"; chmod +x "$FAKE/pgrep-none"
out11=$(DISK_SWEEP_PGREP="$FAKE/pgrep-none" bash "$HERE/disk-sweep.sh" lima-cache 2>&1); rc11=$?
check "lima-cache: exit 0, stale image removed, fresh kept" sh -c '[ "$1" -eq 0 ] && [ ! -e "$2/stale" ] && [ -d "$2/fresh" ] && printf "%s" "$3" | grep -q "1 image(s)"' _ "$rc11" "$L" "$out11"
# An old image rm cannot remove: counted, step fails.
mkdir -p "$L/locked"; echo x > "$L/locked/data"; old 2 "$L/locked/data" "$L/locked"; chflags uchg "$L/locked/data"
out12=$(DISK_SWEEP_PGREP="$FAKE/pgrep-none" bash "$HERE/disk-sweep.sh" lima-cache 2>&1); rc12=$?
check "lima-cache: unremovable image fails the step" sh -c '[ "$1" -ne 0 ] && printf "%s" "$2" | grep -q "1 could not be"' _ "$rc12" "$out12"
chflags nouchg "$L/locked/data"

# (g) worktrees: only a closed Issue's build dirs go, and only an hour after the close. The factory is faked: 7001 closed
# long ago, 7002 working, 7003 unknown, 7004 closed just now.
cat > "$FAKE/factory" <<'FACT'
#!/bin/sh
case "$3" in
  issue_7001) echo '{"id":7001,"state":"closed","closedAt":"2026-01-02T03:04:05.678Z"}' ;;
  issue_7002) echo '{"id":7002,"state":"working","closedAt":null}' ;;
  issue_7004) echo "{\"id\":7004,\"state\":\"closed\",\"closedAt\":\"$(date -u +%Y-%m-%dT%H:%M:%S.000Z)\"}" ;;
  *) echo "no such issue" >&2; exit 1 ;;
esac
FACT
chmod +x "$FAKE/factory"
W="$HOME/SourceRoot/app/.claude/worktrees"
mkdir -p "$W/factory-7001-1/src" "$W/factory-7001-1/node_modules/pkg" "$W/factory-7001-1/web/node_modules/x" "$W/factory-7001-1/py/.venv/lib" \
  "$W/factory-7001-1/core/target/debug" "$W/factory-7001-1/docs/target" \
  "$W/factory-7001-1/Packages/Kit/.build/debug" "$W/factory-7001-1/docs/.build" "$W/factory-7002-1/.build" \
  "$W/factory-7002-1/node_modules" "$W/factory-7003-1/target" "$W/factory-7004-1/node_modules" "$W/scratch-1/node_modules"
echo x > "$W/factory-7004-1/node_modules/keep"
echo x > "$W/factory-7001-1/src/main.ts"
echo x > "$W/factory-7001-1/core/Cargo.toml"
echo x > "$W/factory-7001-1/core/target/debug/bin"
echo x > "$W/factory-7001-1/node_modules/pkg/index.js"
echo x > "$W/factory-7001-1/docs/target/keep.md"
echo x > "$W/factory-7002-1/node_modules/keep"
echo x > "$W/factory-7001-1/Packages/Kit/Package.swift"
echo x > "$W/factory-7001-1/Packages/Kit/.build/debug/bin"
echo x > "$W/factory-7001-1/docs/.build/keep.md"
echo x > "$W/factory-7002-1/Package.swift"
echo x > "$W/factory-7002-1/.build/keep"
echo x > "$W/factory-7003-1/target/keep"
echo x > "$W/scratch-1/node_modules/keep"
out13=$(DISK_SWEEP_FACTORY="$FAKE/factory" bash "$HERE/disk-sweep.sh" worktrees 2>&1); rc13=$?
check "worktrees: exit 0" test "$rc13" -eq 0
check "closed Issue: node_modules gone, nested too" sh -c '[ ! -e "$1/factory-7001-1/node_modules" ] && [ ! -e "$1/factory-7001-1/web/node_modules" ]' _ "$W"
check "closed Issue: Rust target/ beside Cargo.toml gone" test ! -e "$W/factory-7001-1/core/target"
check "closed Issue: Python .venv gone" test ! -e "$W/factory-7001-1/py/.venv"
check "closed Issue: Swift .build/ beside Package.swift gone" test ! -e "$W/factory-7001-1/Packages/Kit/.build"
check "closed Issue: .build/ without Package.swift kept" test -f "$W/factory-7001-1/docs/.build/keep.md"
check "working Issue: .build/ kept" test -f "$W/factory-7002-1/.build/keep"
check "closed Issue: source kept" test -f "$W/factory-7001-1/src/main.ts"
check "closed Issue: target/ without Cargo.toml kept" test -f "$W/factory-7001-1/docs/target/keep.md"
check "working Issue kept" test -f "$W/factory-7002-1/node_modules/keep"
check "unknown Issue kept" test -f "$W/factory-7003-1/target/keep"
check "Issue closed under an hour ago kept" test -f "$W/factory-7004-1/node_modules/keep"
check "non-factory worktree kept" test -f "$W/scratch-1/node_modules/keep"
check "worktrees: counts 5 dirs of 1 closed Issue" sh -c 'printf "%s" "$1" | grep -qF "worktrees: 5 target/node_modules/.venv/.build dir(s) of 1 closed Issue(s) removed"' _ "$out13"
mkdir -p "$W/factory-7001-1/node_modules/pkg"; chflags uchg "$W/factory-7001-1/node_modules/pkg"
out13b=$(DISK_SWEEP_FACTORY="$FAKE/factory" bash "$HERE/disk-sweep.sh" worktrees 2>&1); rc13b=$?
chflags nouchg "$W/factory-7001-1/node_modules/pkg"
check "worktrees: a dir that cannot be removed fails the step and is named" sh -c '[ "$1" -ne 0 ] && printf "%s" "$2" | grep -qF "1 could not be: SourceRoot/app/.claude/worktrees/factory-7001-1/node_modules)"' _ "$rc13b" "$out13b"
out14=$(DISK_SWEEP_FACTORY="$TMP/no-factory" bash "$HERE/disk-sweep.sh" worktrees 2>&1); rc14=$?
check "no factory CLI: skipped, exit 0, nothing removed" sh -c '[ "$1" -eq 0 ] && printf "%s" "$2" | grep -q "skipped" && [ -f "$3/factory-7002-1/node_modules/keep" ]' _ "$rc14" "$out14" "$W"

# (g1) idle-worktrees: dep dirs of an IuRoot worktree go only when nothing changed in 14 days, nothing holds it and no
# LaunchAgent names it.
IW="$HOME/IuRoot/worktrees"; mkdir -p "$HOME/Library/LaunchAgents"
for n in idle fresh reinstalled cached held runtime 'api(v2)'; do
  mkdir -p "$IW/$n/src" "$IW/$n/node_modules/pkg" "$IW/$n/py/.venv/lib"
  echo x > "$IW/$n/src/main.ts"; echo x > "$IW/$n/node_modules/pkg/index.js"; echo x > "$IW/$n/py/.venv/lib/f"
done
mkdir "$IW/cached/node_modules/.cache"
printf '<string>%s</string>\n' "$IW/runtime/src" "$IW/api(v2)" > "$HOME/Library/LaunchAgents/com.iu.runtime.plist"
find "$IW" -depth -exec touch -h -t "$(date -v-20d +%Y%m%d%H%M)" {} +
mkdir "$IW/idle/.git"; echo x > "$IW/idle/.git/index"; old 20 "$IW/idle"
touch "$IW/fresh/src/main.ts" "$IW/reinstalled/node_modules" "$IW/cached/node_modules/.cache"
sleep 60 > "$IW/held/src/main.ts" &
holder=$!
old 20 "$IW/held/src/main.ts"
printf '#!/bin/sh\nexec /usr/sbin/lsof -Fn -- "%s"\n' "$IW/held/src/main.ts" > "$FAKE/lsof-wt"; chmod +x "$FAKE/lsof-wt"
out_iw=$(DISK_SWEEP_LSOF="$FAKE/lsof-wt" bash "$HERE/disk-sweep.sh" idle-worktrees 2>&1); rc_iw=$?
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
printf '%s\n' "$out_iw" | sed 's/^/    | /'
check "idle-worktrees: exit 0" test "$rc_iw" -eq 0
check "idle worktree: node_modules and .venv gone, source kept" sh -c '[ ! -e "$1/node_modules" ] && [ ! -e "$1/py/.venv" ] && [ -f "$1/src/main.ts" ]' _ "$IW/idle"
check "worktree with a fresh cache inside node_modules kept" test -d "$IW/cached/node_modules/pkg"
check "a plist name with regex metacharacters is matched literally" test -d "$IW/api(v2)/node_modules"
check "worktree with a fresh source file kept" test -d "$IW/fresh/node_modules"
check "worktree with a fresh install kept" test -d "$IW/reinstalled/node_modules"
check "worktree held open kept" test -d "$IW/held/node_modules"
check "worktree a LaunchAgent names kept" test -d "$IW/runtime/node_modules"
check "idle-worktrees: counts 2 dirs of 1 worktree" sh -c 'printf "%s" "$1" | grep -qF "idle-worktrees: 2 node_modules/.venv dir(s) of 1 IuRoot worktree(s)"' _ "$out_iw"
find "$IW" -depth -exec touch -h -t "$(date -v-20d +%Y%m%d%H%M)" {} +
DISK_SWEEP_LSOF="$FAKE/lsof-dead" bash "$HERE/disk-sweep.sh" idle-worktrees >/dev/null 2>&1; rc_iw2=$?
check "idle-worktrees: no open set: step fails, nothing removed" sh -c '[ "$1" -ne 0 ] && [ -d "$2/held/node_modules" ]' _ "$rc_iw2" "$IW"
# A plist or LaunchAgents directory it cannot read may name a worktree: the step fails and removes nothing.
if [ "$(id -u)" -ne 0 ]; then
  printf '#!/bin/sh\necho n/dev/null\n' > "$FAKE/lsof-none"; chmod +x "$FAKE/lsof-none"
  for lock in "000 $HOME/Library/LaunchAgents/com.iu.runtime.plist" "000 $HOME/Library/LaunchAgents" "444 $HOME/Library/LaunchAgents"; do
    locked=${lock#* }
    mkdir -p "$IW/unread/node_modules/pkg"; echo x > "$IW/unread/node_modules/pkg/index.js"
    find "$IW/unread" -depth -exec touch -h -t "$(date -v-20d +%Y%m%d%H%M)" {} +
    mode=$(stat -f %Lp "$locked"); chmod "${lock%% *}" "$locked"
    DISK_SWEEP_LSOF="$FAKE/lsof-none" bash "$HERE/disk-sweep.sh" idle-worktrees >/dev/null 2>&1; rc_iwl=$?
    chmod "$mode" "$locked"
    check "idle-worktrees: ${locked##*/} at mode ${lock%% *}: step fails, nothing removed" sh -c '[ "$1" -ne 0 ] && [ -d "$2/unread/node_modules" ]' _ "$rc_iwl" "$IW"
    rm -rf "$IW/unread"
  done
else
  echo "  skip  idle-worktrees: unreadable plist (root reads mode 000)"
fi

# (g2) incremental: a main checkout's or a worktree's idle cargo incremental cache goes, one changed within 2 hours stays, deps/ stays,
# and a target/ beside no Cargo.toml is not a checkout and stays.
IR="$HOME/SourceRoot/mainapp"; NC="$HOME/SourceRoot/nocargo"
mkdir -p "$IR/target/debug/incremental/old" "$IR/target/debug/deps" "$IR/target/aarch/debug/incremental/busy" \
  "$IR/target/x86/debug/incremental/idle" "$NC/target/debug/incremental/old"
echo x > "$IR/Cargo.toml"; echo x > "$IR/target/debug/incremental/old/f"; echo x > "$IR/target/debug/deps/keep"
echo x > "$IR/target/aarch/debug/incremental/busy/f"; echo x > "$IR/target/x86/debug/incremental/idle/f"
echo x > "$NC/target/debug/incremental/old/f"
old 5 "$IR/target/debug/incremental/old/f" "$IR/target/debug/incremental/old" "$IR/target/debug/incremental"
old 5 "$IR/target/x86/debug/incremental/idle/f" "$IR/target/x86/debug/incremental/idle" "$IR/target/x86/debug/incremental"
old 5 "$NC/target/debug/incremental/old/f" "$NC/target/debug/incremental/old" "$NC/target/debug/incremental"
WT="$IR/.claude/worktrees/factory-1-1"; WB="$IR/.claude/worktrees/factory-2-1"
mkdir -p "$WT/target/debug/incremental/old" "$WT/target/debug/deps" "$WB/target/debug/incremental/busy"
echo x > "$WT/Cargo.toml"; echo x > "$WB/Cargo.toml"; echo x > "$WT/target/debug/incremental/old/f"
echo x > "$WT/target/debug/deps/keep"; echo x > "$WB/target/debug/incremental/busy/f"
old 5 "$WT/target/debug/incremental/old/f" "$WT/target/debug/incremental/old" "$WT/target/debug/incremental"
out23=$(bash "$HERE/disk-sweep.sh" incremental 2>&1); rc23=$?
check "incremental: exit 0" test "$rc23" -eq 0
check "incremental: idle debug/ cache removed" test ! -e "$IR/target/debug/incremental"
check "incremental: idle cache under a triple removed" test ! -e "$IR/target/x86/debug/incremental"
check "incremental: cache changed in the last 2 hours kept" test -f "$IR/target/aarch/debug/incremental/busy/f"
check "incremental: deps/ kept" test -f "$IR/target/debug/deps/keep"
check "incremental: target/ beside no Cargo.toml kept" test -f "$NC/target/debug/incremental/old/f"
check "incremental: idle cache of a worktree removed" test ! -e "$WT/target/debug/incremental"
check "incremental: worktree deps/ kept" test -f "$WT/target/debug/deps/keep"
check "incremental: worktree cache in use kept" test -f "$WB/target/debug/incremental/busy/f"
check "incremental: the line counts what went and what stayed" sh -c 'printf "%s" "$1" | grep -q "3 cargo incremental cache dir(s) of 3 checkout(s) removed (2 in use kept)"' _ "$out23"

# (h) scratch: a closed Issue's ~/cache/<repo>/<id> goes; open, unknown, non-numeric and seed dirs stay. A cloud-wave
# clone untouched 14 days goes; a fresh clone, a loose file and a ~/.cache dir outside cloud-wave stay. An sccache dir
# over its cap goes (the server is stopped first); one under its cap stays.
S="$HOME/cache"
mkdir -p "$S/weatherorb/7001/target" "$S/weatherorb/7002" "$S/weatherorb/7003" "$S/weatherorb/e162-2176" "$S/shutterflow/seed/k"
echo x > "$S/weatherorb/7001/target/f"; echo x > "$S/weatherorb/7002/f"; echo x > "$S/weatherorb/7003/f"
echo x > "$S/weatherorb/e162-2176/f"; echo x > "$S/shutterflow/seed/k/f"
W2="$HOME/.cache/cloud-wave"
mkdir -p "$W2/clean-old/src" "$W2/clean-new/src" "$HOME/.cache/uv/wheel"
echo x > "$W2/clean-old/src/f"; echo x > "$W2/clean-new/src/f"; echo x > "$W2/loose.log"; echo x > "$HOME/.cache/uv/wheel/f"
old 20 "$W2/clean-old/src/f" "$W2/clean-old/src" "$W2/clean-old" "$W2/loose.log" "$HOME/.cache/uv/wheel/f" "$HOME/.cache/uv/wheel" "$HOME/.cache/uv"
SC="$TMP/sccache-over"; SC2="$TMP/sccache-under"
mkdir -p "$SC/blob" "$SC2/blob"; echo x > "$SC/blob/f"; echo x > "$SC2/blob/f"
printf '#!/bin/sh\necho "$*" >> "%s"\n' "$TMP/sccache.log" > "$FAKE/sccache"; chmod +x "$FAKE/sccache"
out15=$(PATH="$FAKE:$PATH" DISK_SWEEP_FACTORY="$FAKE/factory" DISK_SWEEP_SCCACHE_DIR="$SC" DISK_SWEEP_SCCACHE_MAX_GB=0 bash "$HERE/disk-sweep.sh" scratch 2>&1); rc15=$?
PATH="$FAKE:$PATH" DISK_SWEEP_FACTORY="$FAKE/factory" DISK_SWEEP_SCCACHE_DIR="$SC2" bash "$HERE/disk-sweep.sh" scratch >/dev/null 2>&1; rc16=$?
printf '%s\n' "$out15" | sed 's/^/    | /'
check "scratch: exit 0" test "$rc15" -eq 0
check "scratch: closed Issue's cache dir gone" test ! -e "$S/weatherorb/7001"
check "scratch: working and unknown Issue dirs kept" sh -c '[ -f "$1/weatherorb/7002/f" ] && [ -f "$1/weatherorb/7003/f" ]' _ "$S"
check "scratch: non-numeric and seed dirs kept" sh -c '[ -f "$1/weatherorb/e162-2176/f" ] && [ -f "$1/shutterflow/seed/k/f" ]' _ "$S"
check "scratch: 14-day wave clone gone" test ! -e "$W2/clean-old"
check "scratch: fresh clone, loose file and ~/.cache/uv kept" sh -c '[ -f "$1/clean-new/src/f" ] && [ -f "$1/loose.log" ] && [ -f "$2/.cache/uv/wheel/f" ]' _ "$W2" "$HOME"
check "scratch: over-cap sccache removed" test ! -e "$SC"
check "scratch: sccache server stopped before removal" grep -qx -- '--stop-server' "$TMP/sccache.log"
# sccache at 5,319,792 KiB (measured 2026-12-25, just over the server's cap of that day, 5G) is under the default cap: kept.
SC5="$TMP/sccache-5gib"; mkdir -p "$SC5/blob" "$FAKE/du-bin"; echo x > "$SC5/blob/f"
cat > "$FAKE/du-bin/du" <<'DU'
#!/bin/sh
case "$1" in -sk) printf '5319792\t%s\n' "$2" ;; *) exec /usr/bin/du "$@" ;; esac
DU
chmod +x "$FAKE/du-bin/du"
out17=$(env -u DISK_SWEEP_SCCACHE_MAX_GB PATH="$FAKE/du-bin:$FAKE:$PATH" DISK_SWEEP_FACTORY="$FAKE/factory" DISK_SWEEP_SCCACHE_DIR="$SC5" bash "$HERE/disk-sweep.sh" scratch 2>&1); rc17=$?
check "scratch: a 5 GiB sccache under the default cap is kept, exit 0" sh -c '[ "$1" -eq 0 ] && [ -f "$2/blob/f" ] && printf "%s" "$3" | grep -q "sccache 5195 MB under cap"' _ "$rc17" "$SC5" "$out17"
check "scratch: under-cap sccache kept" test -f "$SC2/blob/f"
check "scratch: under-cap run exit 0" test "$rc16" -eq 0
# (i) scratch without the factory CLI: the closed-Issue part is skipped, but the sccache cap and the wave-clone reap still run.
SC3="$TMP/sccache-nofactory"; mkdir -p "$SC3/blob"; echo x > "$SC3/blob/f"
mkdir -p "$W2/clean-old2/src"; echo x > "$W2/clean-old2/src/f"; old 20 "$W2/clean-old2/src/f" "$W2/clean-old2/src" "$W2/clean-old2"
PATH="$FAKE:$PATH" DISK_SWEEP_FACTORY="$TMP/no-factory" DISK_SWEEP_SCCACHE_DIR="$SC3" DISK_SWEEP_SCCACHE_MAX_GB=0 bash "$HERE/disk-sweep.sh" scratch >"$TMP/nofactory.out" 2>&1; rc17=$?
check "scratch without factory: exit 0" test "$rc17" -eq 0
check "scratch without factory: over-cap sccache still removed" test ! -e "$SC3"
check "scratch without factory: 14-day wave clone still removed" test ! -e "$W2/clean-old2"
check "scratch without factory: working Issue dir kept" test -f "$S/weatherorb/7002/f"
check "scratch without factory: says the closed-Issue part was skipped" grep -q "closed-Issue dirs skipped" "$TMP/nofactory.out"
check "scratch: summary counts, no FAILED" sh -c 'printf "%s" "$1" | grep -q "^scratch: 1 cache dir(s) of closed Issues, 0 ~/cache entr(ies) and 1 wave clone(s) untouched 14 days removed" && ! printf "%s" "$1" | grep -q FAILED' _ "$out15"

# (j) scratch, the name rule and the idle rule. The factory knows 7001, 7004 and 28 as closed, 7002 as working, nothing else.
cat > "$FAKE/factory" <<'FACT'
#!/bin/sh
case "$3" in
  issue_7001|issue_7004|issue_28) echo '{"state":"closed"}' ;;
  issue_7002) echo '{"state":"working"}' ;;
  *) echo "no such issue" >&2; exit 1 ;;
esac
FACT
mkdir -p "$HOME/SourceRoot/fuzz" "$HOME/cache/fuzz" "$HOME/cache/home-server/report"
Z="$HOME/cache/fuzz"
mkdir -p "$Z/scratch7001" "$Z/scratch7001b" "$Z/e7001-7004" "$Z/e7001-7002" "$Z/e7001-9999" "$Z/fresh7001" "$Z/e028-rerun" \
  "$Z/date-20261113" "$Z/audit-2026-11-21" "$Z/tool-0.9.7001" "$Z/sha256-7001x" "$Z/idle-old" "$Z/idle-fresh" "$Z/idle-fresh-child" "$Z/seed/k" "$Z/readonly-old/sub" "$HOME/cache/fuzz-7001" "$HOME/cache/fuzz-7002" "$HOME/cache/plain-dir"
for d in scratch7001 scratch7001b e7001-7004 e7001-7002 e7001-9999 e028-rerun date-20261113 audit-2026-11-21 tool-0.9.7001 sha256-7001x idle-old idle-fresh seed/k readonly-old/sub; do echo x > "$Z/$d/f"; done
echo x > "$Z/idle-old-file"; echo x > "$HOME/cache/check-7001.log"; echo x > "$HOME/cache/fuzz-7001/f"; echo x > "$HOME/cache/fuzz-7002/f"; echo x > "$HOME/cache/plain-dir/f"
echo x > "$Z/fresh7001/f"; echo x > "$Z/idle-fresh-child/new"; echo x > "$Z/idle-fresh-child/f"
old 5 "$Z/scratch7001/f" "$Z/scratch7001" "$Z/scratch7001b/f" "$Z/scratch7001b" "$Z/e7001-7004/f" "$Z/e7001-7004" "$Z/e7001-7002/f" "$Z/e7001-7002" \
  "$Z/e7001-9999/f" "$Z/e7001-9999" "$Z/e028-rerun/f" "$Z/e028-rerun" "$HOME/cache/fuzz-7001/f" "$HOME/cache/fuzz-7001" "$HOME/cache/fuzz-7002/f" "$HOME/cache/fuzz-7002" "$HOME/cache/check-7001.log"
old 10 "$Z/date-20261113/f" "$Z/date-20261113" "$Z/audit-2026-11-21/f" "$Z/audit-2026-11-21" "$Z/tool-0.9.7001/f" "$Z/tool-0.9.7001" "$Z/sha256-7001x/f" "$Z/sha256-7001x"
old 20 "$Z/idle-old/f" "$Z/idle-old" "$Z/idle-old-file" "$Z/seed/k/f" "$Z/seed/k" "$Z/seed" "$Z/idle-fresh-child/f" "$Z/idle-fresh-child" "$HOME/cache/plain-dir/f" "$HOME/cache/plain-dir" "$HOME/cache/home-server/report"
old 20 "$Z/readonly-old/sub/f" "$Z/readonly-old/sub" "$Z/readonly-old"
chmod 555 "$Z/readonly-old/sub"
out18=$(PATH="$FAKE:$PATH" DISK_SWEEP_FACTORY="$FAKE/factory" DISK_SWEEP_SCCACHE_DIR="$TMP/no-sccache" bash "$HERE/disk-sweep.sh" scratch 2>&1); rc18=$?
printf '%s\n' "$out18" | sed 's/^/    | /'
check "scratch names: exit 0, no FAILED" sh -c '[ "$1" -eq 0 ] && ! printf "%s" "$2" | grep -q FAILED' _ "$rc18" "$out18"
check "scratch names: a dir whose name carries a closed Issue goes (scratch7001, scratch7001b)" sh -c '[ ! -e "$1/scratch7001" ] && [ ! -e "$1/scratch7001b" ]' _ "$Z"
check "scratch names: two ids, both closed, goes (e7001-7004)" test ! -e "$Z/e7001-7004"
check "scratch names: a leading-zero id is read as the Issue (e028-rerun = 28)" test ! -e "$Z/e028-rerun"
check "scratch names: two ids, one still working, stays" test -f "$Z/e7001-7002/f"
check "scratch names: an id the factory cannot show keeps the dir" test -f "$Z/e7001-9999/f"
check "scratch names: a closed-Issue name touched within 2 days stays" test -f "$Z/fresh7001/f"
check "scratch names: a date is no Issue id (stays inside 14 days)" test -f "$Z/date-20261113/f"
check "scratch names: an ISO date, a dotted version and a hash width carry no Issue id" sh -c '[ -f "$1/audit-2026-11-21/f" ] && [ -f "$1/tool-0.9.7001/f" ]' _ "$Z"
check "scratch names: the id after a hash width is still read (sha256-7001x goes)" test ! -e "$Z/sha256-7001x"
check "scratch names: top-level <repo>-<id> dir of a closed Issue goes, a working one stays" sh -c '[ ! -e "$1/fuzz-7001" ] && [ -f "$1/fuzz-7002/f" ]' _ "$HOME/cache"
check "scratch names: top-level files, id-less dirs and a repo's own dir are never touched" sh -c '[ -f "$1/check-7001.log" ] && [ -f "$1/plain-dir/f" ] && [ -d "$1/fuzz" ] && [ -d "$1/home-server/report" ]' _ "$HOME/cache"
check "scratch idle: an entry in ~/cache/<repo> untouched 14 days goes (dir and file, read-only tree too)" sh -c '[ ! -e "$1/idle-old" ] && [ ! -e "$1/idle-old-file" ] && [ ! -e "$1/readonly-old" ]' _ "$Z"
check "scratch idle: a fresh entry stays" test -f "$Z/idle-fresh/f"
check "scratch idle: an old dir holding a fresh file stays" test -f "$Z/idle-fresh-child/new"
check "scratch idle: seed is never touched, whatever its age" test -f "$Z/seed/k/f"
check "scratch idle: the summary counts the closed names and the idle entries" sh -c 'printf "%s" "$1" | grep -qE "^scratch: 6 cache dir\(s\) of closed Issues, 3 ~/cache entr\(ies\) and 0 wave clone"' _ "$out18"
chmod -R u+w "$Z" 2>/dev/null

# (k) seeds, with the real cargo-target-seed: the key's seed and the newest stay, every other seed a day old goes.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
mkrepo() { # $1 = name, $2 = Cargo.lock text
  local d="$HOME/SourceRoot/$1"
  mkdir -p "$d/ws"; echo "$2" > "$d/ws/Cargo.lock"; echo '[workspace]' > "$d/ws/Cargo.toml"
  (cd "$d" && git init -q && git add -A && git -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -qm init)
}
mkrepo sdrepo lock-a; mkrepo nomatch lock-b; mkrepo nokey lock-c
export CARGO_SEED_TOOLCHAIN=1.99.0
SEEDTOOL="$HERE/cargo-target-seed.sh"
KA=$(cd "$HOME/SourceRoot/sdrepo" && "$SEEDTOOL" --workspace ws key)
hours() { touch -t "$(date -v-"$1"H +%Y%m%d%H%M)" "$2"; }
mkseeds() { # $1 = repo, then "name:hours-old" pairs
  local r=$1 p n
  shift
  mkdir -p "$HOME/cache/$r/seed"
  for p in "$@"; do n=${p%%:*}; mkdir -p "$HOME/cache/$r/seed/$n"; echo x > "$HOME/cache/$r/seed/$n/f"; hours ${p##*:} "$HOME/cache/$r/seed/$n"; done
  printf '%s\n' --workspace ws > "$HOME/cache/$r/seed/.args"
}
# sdrepo: the live key's seed is old, a newer one exists, two stale ones, and one not a day old yet.
mkseeds sdrepo "$KA:240" "newest:1" "stale-a:240" "stale-b:72" "young:12"
mkseeds nomatch "stale:240" "newest:5"
# nokey: no recorded options; ghost: no checkout. Nothing of either is removed.
mkseeds nokey "one:240" "two:100"; rm -f "$HOME/cache/nokey/seed/.args"
mkseeds ghost "one:240" "two:100"
# sdrepo-core: a root not named after its repo, found through the recorded checkout path.
mkseeds sdrepo-core "$KA:240" "newest:1" "stale:240"
echo "$HOME/SourceRoot/sdrepo" > "$HOME/cache/sdrepo-core/seed/.repo"
out19=$(DISK_SWEEP_SEED_BIN="$SEEDTOOL" bash "$HERE/disk-sweep.sh" seeds 2>&1); rc19=$?
printf '%s\n' "$out19" | sed 's/^/    | /'
SD="$HOME/cache/sdrepo/seed"
check "seeds: .repo keys a root not named after its repo" sh -c '[ -f "$1/$2/f" ] && [ -f "$1/newest/f" ] && [ ! -e "$1/stale" ]' _ "$HOME/cache/sdrepo-core/seed" "$KA"
check "seeds: exit 0, no FAILED" sh -c '[ "$1" -eq 0 ] && ! printf "%s" "$2" | grep -q FAILED' _ "$rc19" "$out19"
check "seeds: the seed of the current key stays although it is old" test -f "$SD/$KA/f"
check "seeds: the newest seed stays" test -f "$SD/newest/f"
check "seeds: other old seeds go" sh -c '[ ! -e "$1/stale-a" ] && [ ! -e "$1/stale-b" ]' _ "$SD"
check "seeds: a seed under a day old stays" test -f "$SD/young/f"
check "seeds: .args survives" test -f "$SD/.args"
check "seeds: a repo whose key matches no seed keeps its newest and drops the rest" sh -c '[ -f "$1/newest/f" ] && [ ! -e "$1/stale" ]' _ "$HOME/cache/nomatch/seed"
check "seeds: no recorded options, nothing removed" sh -c '[ -f "$1/one/f" ] && [ -f "$1/two/f" ]' _ "$HOME/cache/nokey/seed"
check "seeds: no checkout, nothing removed" sh -c '[ -f "$1/one/f" ] && [ -f "$1/two/f" ]' _ "$HOME/cache/ghost/seed"
check "seeds: the line names the repos it left alone" sh -c 'printf "%s" "$1" | grep -q "key unknown, left alone: fuzz, ghost, nokey, shutterflow"' _ "$out19"
check "seeds: the line counts 3 removed seeds" sh -c 'printf "%s" "$1" | grep -q "^seeds: 4 stale seed(s) removed from 7 repo(s)"' _ "$out19"
mkseeds sdrepo "again-old:240"
DISK_SWEEP_SEED_BIN="$TMP/no-tool" bash "$HERE/disk-sweep.sh" seeds >/dev/null 2>&1; rc19b=$?
check "seeds: the tool missing means nothing is removed" sh -c '[ "$1" -eq 0 ] && [ -f "$2/newest/f" ] && [ -f "$2/again-old/f" ]' _ "$rc19b" "$SD"
unset CARGO_SEED_TOOLCHAIN

# (l) docker: the build cache cap, dangling and old unused images, anonymous volumes only. A named volume is listed, never removed.
HEX1=$(printf '0%.0s' $(seq 64)); HEX2=$(printf 'ab%.0s' $(seq 32)); SHORT=$(printf 'a%.0s' $(seq 63))
cat > "$FAKE/docker" <<'DOCKER'
#!/bin/sh
echo "$*" >> "$FAKE_DOCKER_LOG"
case "$1 $2" in
  "info "*) exit 0 ;;
  "builder prune") echo "Total reclaimed space: 1GB" ;;
  "image prune") echo "Total reclaimed space: 2GB" ;;
  "volume ls") printf '%s\n' "$FAKE_VOLUMES" ;;
  "ps -a") printf '%s\n' "c1 gifted_lewin" "c2 funny_dirac" "c3 shutterflow-dev-seaweedfs-1" "c4 suspicious_curran" "c5 stuck_one" "c6 clickstack" "c7 brave_data" "c8 calm_always" ;;
  "inspect -f") case "$4" in
    c2) echo "$FAKE_NOW $FAKE_NOW no" ;;
    c4) echo "0001-01-01T00:00:00Z 2020-01-01T00:00:00.5Z no" ;;
    c7) echo "2020-01-01T00:00:00.5Z 2019-12-31T00:00:00.5Z no keepme_data $HEX1" ;;
    c8) echo "2020-01-01T00:00:00.5Z 2019-12-31T00:00:00.5Z always" ;;
    *) echo "2020-01-01T00:00:00.5Z 2019-12-31T00:00:00.5Z no" ;;
  esac ;;
  "rm "*) [ "$2" = "$FAKE_CTR_FAIL" ] && { echo "error: busy" >&2; exit 1; }; exit 0 ;;
  "volume rm") [ "$3" = "$FAKE_VOLUME_FAIL" ] && { echo "error: in use" >&2; exit 1; }; exit 0 ;;
  "system df") printf '{"Volumes":[{"Name":"keepme_data","Size":"1.5GB"},{"Name":"%s","Size":"4kB"}]}' "$HEX1" ;;
  *) echo "unexpected docker $*" >> "$FAKE_DOCKER_LOG.bad"; exit 9 ;;
esac
DOCKER
chmod +x "$FAKE/docker"
FAKE_NOW=$(date -u +%Y-%m-%dT%H:%M:%S.0Z)
export FAKE_DOCKER_LOG="$TMP/docker.log" HEX1 FAKE_NOW
dsweep() { : > "$FAKE_DOCKER_LOG"; PATH="$FAKE:$PATH" FAKE_VOLUMES="$(printf '%s\n' "$HEX1" keepme_data "$HEX2" "$SHORT")" FAKE_VOLUME_FAIL="${1:-}" FAKE_CTR_FAIL="${2:-}" bash "$HERE/disk-sweep.sh" docker 2>&1; }
out20=$(dsweep); rc20=$?
printf '%s\n' "$out20" | sed 's/^/    | /'
check "docker: exit 0" test "$rc20" -eq 0
check "docker: build cache capped at 5GB by default" grep -qx 'builder prune -f --all --max-used-space 5GB' "$FAKE_DOCKER_LOG"
check "docker: dangling images, then unused images older than 48h" sh -c 'grep -qx "image prune -f" "$1" && grep -qx "image prune -a -f --filter until=48h" "$1"' _ "$FAKE_DOCKER_LOG"
check "docker: both anonymous volumes removed by name" sh -c 'grep -qx "volume rm $1" "$3" && grep -qx "volume rm $2" "$3"' _ "$HEX1" "$HEX2" "$FAKE_DOCKER_LOG"
check "docker: a named volume (and a 63-char name) is never removed" sh -c '! grep -q "volume rm keepme_data" "$2" && ! grep -q "volume rm $1" "$2"' _ "$SHORT" "$FAKE_DOCKER_LOG"
check "docker: volume prune is never run" sh -c '! grep -q "volume prune" "$1" && [ ! -e "$1.bad" ]' _ "$FAKE_DOCKER_LOG"
check "docker: unused named volumes are listed with their size" sh -c 'printf "%s" "$1" | grep -q "unused named volume kept: keepme_data (1.5GB)"' _ "$out20"
check "docker: summary counts 2 removed, 2 named kept" sh -c 'printf "%s" "$1" | grep -q "2 unused anonymous volume(s) removed, 2 unused named volume(s) kept"' _ "$out20"
check "docker: old auto-named containers (exited, and created never run) are removed by id" sh -c 'grep -qx "rm c1" "$1" && grep -qx "rm c4" "$1" && grep -qx "rm c5" "$1"' _ "$FAKE_DOCKER_LOG"
check "docker: a recent, a compose, a restart-policy and an anonymous-volume container stay" sh -c '! grep -qE "^rm c(2|3|6|7|8)$" "$1"' _ "$FAKE_DOCKER_LOG"
check "docker: containers go without -v, container prune is never run" sh -c '! grep -qE "^rm -v|container prune|-v c" "$1"' _ "$FAKE_DOCKER_LOG"
check "docker: summary counts 3 containers removed" sh -c 'printf "%s" "$1" | grep -q "3 stopped auto-named container(s) idle over 7 days removed"' _ "$out20"
out20c=$(dsweep "" c5); rc20c=$?
check "docker: a container that cannot be removed fails the step" sh -c '[ "$1" -ne 0 ] && printf "%s" "$2" | grep -q "1 could not be removed"' _ "$rc20c" "$out20c"
out20b=$(dsweep "$HEX2"); rc20b=$?
check "docker: an anonymous volume that cannot be removed fails the step" sh -c '[ "$1" -ne 0 ] && printf "%s" "$2" | grep -q "1 anonymous volume(s) could not be removed"' _ "$rc20b" "$out20b"

# (m) sim-runtimes: the newest per platform stays, and one a simulator device is on; the rest that simctl calls deletable goes.
cat > "$TMP/runtimes.json" <<'JSON'
{
 "A": {"identifier":"A","platformIdentifier":"com.apple.platform.iphonesimulator","version":"27.0","deletable":true},
 "B": {"identifier":"B","platformIdentifier":"com.apple.platform.iphonesimulator","version":"27.9","deletable":true},
 "C": {"identifier":"C","platformIdentifier":"com.apple.platform.iphonesimulator","version":"27.10","deletable":true},
 "D": {"identifier":"D","platformIdentifier":"com.apple.platform.iphonesimulator","version":"26.0","deletable":false},
 "E": {"identifier":"E","platformIdentifier":"com.apple.platform.appletvsimulator","version":"26.5","deletable":true},
 "F": {"identifier":"F","platformIdentifier":"com.apple.platform.appletvsimulator","version":"26.6","deletable":true},
 "G": {"identifier":"G","platformIdentifier":"com.apple.platform.watchsimulator","version":"11.0","deletable":true},
 "H": {"identifier":"H","platformIdentifier":"com.apple.platform.iphonesimulator","version":"27.1","deletable":true,"runtimeIdentifier":"com.apple.CoreSimulator.SimRuntime.iOS-27-1"}
}
JSON
echo '{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-1":[{"name":"iPhone 17"}],"com.apple.CoreSimulator.SimRuntime.iOS-27-0":[]}}' > "$TMP/devices.json"
cat > "$FAKE/xcrun" <<'XCRUN'
#!/bin/sh
case "$*" in
  "--find simctl") echo /fake/simctl ;;
  "simctl runtime list -j") cat "$FAKE_SIM_JSON" ;;
  "simctl list devices -j") cat "$FAKE_SIM_DEVICES" ;;
  "simctl runtime delete "*) [ "$4" = "$FAKE_SIM_FAIL" ] && exit 1; echo "$4" >> "$FAKE_SIM_LOG" ;;
  *) exit 0 ;;
esac
XCRUN
chmod +x "$FAKE/xcrun"
export FAKE_SIM_JSON="$TMP/runtimes.json" FAKE_SIM_DEVICES="$TMP/devices.json" FAKE_SIM_LOG="$TMP/sim.log"
: > "$FAKE_SIM_LOG"
out21=$(PATH="$FAKE:$PATH" FAKE_SIM_FAIL="" bash "$HERE/disk-sweep.sh" sim-runtimes 2>&1); rc21=$?
printf '%s\n' "$out21" | sed 's/^/    | /'
check "sim-runtimes: exit 0" test "$rc21" -eq 0
check "sim-runtimes: older deletable runtimes of each platform removed (27.0, 27.9, tvOS 26.5)" sh -c 'sort "$1" | tr "\n" " " | grep -qx "A B E "' _ "$FAKE_SIM_LOG"
check "sim-runtimes: the newest of a platform stays (27.10 beats 27.9), so does a lone runtime" sh -c '! grep -qE "^(C|F|G)$" "$1"' _ "$FAKE_SIM_LOG"
check "sim-runtimes: an older runtime with a simulator device on it stays" sh -c '! grep -qx H "$1"' _ "$FAKE_SIM_LOG"
check "sim-runtimes: a runtime simctl calls not deletable stays" sh -c '! grep -qx D "$1"' _ "$FAKE_SIM_LOG"
check "sim-runtimes: the line names what went and what stayed" sh -c 'printf "%s" "$1" | grep -q "3 older runtime(s) removed" && printf "%s" "$1" | grep -q "iphonesimulator 27.10"' _ "$out21"
: > "$FAKE_SIM_LOG"
out21b=$(PATH="$FAKE:$PATH" FAKE_SIM_FAIL="A" bash "$HERE/disk-sweep.sh" sim-runtimes 2>&1); rc21b=$?
check "sim-runtimes: a runtime that cannot be deleted fails the step" sh -c '[ "$1" -ne 0 ] && printf "%s" "$2" | grep -q "1 could not be"' _ "$rc21b" "$out21b"
: > "$FAKE_SIM_LOG"
out21c=$(PATH="$FAKE:$PATH" FAKE_SIM_FAIL="" FAKE_SIM_DEVICES=/nonexistent bash "$HERE/disk-sweep.sh" sim-runtimes 2>&1); rc21c=$?
check "sim-runtimes: without the device list nothing is removed and the step fails" sh -c '[ "$1" -ne 0 ] && [ ! -s "$2" ] && printf "%s" "$3" | grep -q "no runtime removed"' _ "$rc21c" "$FAKE_SIM_LOG" "$out21c"


# (f) pkg-caches npx: an install more than 7 days old goes, a fresh one stays.
mkdir -p "$HOME/.npm/_npx/old-install" "$HOME/.npm/_npx/fresh-install"
echo x > "$HOME/.npm/_npx/old-install/f"; echo x > "$HOME/.npm/_npx/fresh-install/f"
old 10 "$HOME/.npm/_npx/old-install/f" "$HOME/.npm/_npx/old-install"
out8=$(PATH=/usr/bin:/bin /bin/bash "$HERE/disk-sweep.sh" pkg-caches 2>&1); rc8=$?
check "pkg-caches: npx install over 7 days old removed, fresh one kept, exit 0" sh -c '[ "$1" -eq 0 ] && [ ! -e "$2/.npm/_npx/old-install" ] && [ -e "$2/.npm/_npx/fresh-install/f" ] && printf "%s" "$3" | grep -q "npx installs trimmed"' _ "$rc8" "$HOME" "$out8"

# (f2) pkg-caches gh run logs: a run log two days old goes; a fresh one, a nested one and any other file in gh's cache stay.
GHC="$HOME/.cache/gh"; mkdir -p "$GHC/sub"
echo x > "$GHC/run-log-1-1.zip"; echo x > "$GHC/run-log-2-2.zip"; echo x > "$GHC/sub/run-log-3-3.zip"; echo x > "$GHC/config.yml"
old 3 "$GHC/run-log-1-1.zip" "$GHC/sub/run-log-3-3.zip" "$GHC/config.yml"
out_gh=$(PATH=/usr/bin:/bin /bin/bash "$HERE/disk-sweep.sh" pkg-caches 2>&1); rc_gh=$?
check "pkg-caches gh: exit 0, old run log removed, one counted" sh -c '[ "$1" -eq 0 ] && [ ! -e "$2/run-log-1-1.zip" ] && printf "%s" "$3" | grep -q "gh run logs over 2 days removed (1)"' _ "$rc_gh" "$GHC" "$out_gh"
check "pkg-caches gh: a fresh run log stays" test -f "$GHC/run-log-2-2.zip"
check "pkg-caches gh: nested run log and other gh files stay" sh -c '[ -f "$1/sub/run-log-3-3.zip" ] && [ -f "$1/config.yml" ]' _ "$GHC"

# claude-spills: only a tool-results file over a day old goes; transcripts, fresh spills and other dirs stay.
CL="$TMP/claude"; P="$CL/projects/-proj/sess"
mkdir -p "$P/tool-results" "$P/subagents" "$CL/projects/-proj/memory"
echo x > "$P/tool-results/old.txt"; echo x > "$P/tool-results/fresh.txt"
echo x > "$P/subagents/old-agent.jsonl"; echo x > "$CL/projects/-proj/old-transcript.jsonl"; echo x > "$CL/projects/-proj/memory/old.md"
old 3 "$P/tool-results/old.txt" "$P/subagents/old-agent.jsonl" "$CL/projects/-proj/old-transcript.jsonl" "$CL/projects/-proj/memory/old.md"
out_cs=$(DISK_SWEEP_CLAUDE_DIR="$CL" bash "$HERE/disk-sweep.sh" claude-spills 2>&1); rc_cs=$?
check "claude-spills: exit 0, one removed" sh -c '[ "$1" -eq 0 ] && printf "%s" "$2" | grep -q "^claude-spills: 1 tool-result spill"' _ "$rc_cs" "$out_cs"
check "claude-spills: the old spill is gone, the fresh one stays" sh -c '[ ! -e "$1/old.txt" ] && [ -e "$1/fresh.txt" ]' _ "$P/tool-results"
check "claude-spills: old transcripts, subagent logs and memory stay" sh -c '[ -e "$1/subagents/old-agent.jsonl" ] && [ -e "$2/old-transcript.jsonl" ] && [ -e "$2/memory/old.md" ]' _ "$P" "$CL/projects/-proj"
out_cs2=$(DISK_SWEEP_CLAUDE_DIR="$TMP/none" bash "$HERE/disk-sweep.sh" claude-spills 2>&1); rc_cs2=$?
check "claude-spills: no projects dir is a skip, exit 0" sh -c '[ "$1" -eq 0 ] && printf "%s" "$2" | grep -q "claude-spills: skipped"' _ "$rc_cs2" "$out_cs2"

# (g) git-lock: a maintenance.lock over a day old in a main checkout under SourceRoot or IuRoot goes; a fresh one, another lock file,
# and every lock while a git maintenance runs (or pgrep gives no answer) stay.
GL="$HOME/SourceRoot"; GI="$HOME/IuRoot"
mkdir -p "$GL/stale-repo/.git/objects" "$GL/fresh-repo/.git/objects" "$GI/iu-repo/.git/objects"
: > "$GL/stale-repo/.git/objects/maintenance.lock"; old 2 "$GL/stale-repo/.git/objects/maintenance.lock"
: > "$GL/stale-repo/.git/index.lock"; old 2 "$GL/stale-repo/.git/index.lock"
: > "$GL/fresh-repo/.git/objects/maintenance.lock"; touch -t "$(date -v-1H +%Y%m%d%H%M)" "$GL/fresh-repo/.git/objects/maintenance.lock"
: > "$GI/iu-repo/.git/objects/maintenance.lock"; old 2 "$GI/iu-repo/.git/objects/maintenance.lock"
out_gl=$(DISK_SWEEP_PGREP="$FAKE/pgrep-none" bash "$HERE/disk-sweep.sh" git-lock 2>&1); rc_gl=$?
printf '%s\n' "$out_gl" | sed 's/^/    | /'
check "git-lock: exit 0, both stale locks removed" sh -c '[ "$1" -eq 0 ] && [ ! -e "$2" ] && [ ! -e "$3" ] && printf "%s" "$4" | grep -q "^git-lock: 2 stale maintenance.lock"' _ "$rc_gl" "$GL/stale-repo/.git/objects/maintenance.lock" "$GI/iu-repo/.git/objects/maintenance.lock" "$out_gl"
check "git-lock: a lock an hour old stays" test -f "$GL/fresh-repo/.git/objects/maintenance.lock"
check "git-lock: another lock file in the same repo stays" test -f "$GL/stale-repo/.git/index.lock"
check "git-lock: the line names both checkouts" sh -c 'printf "%s" "$1" | grep -q "SourceRoot/stale-repo" && printf "%s" "$1" | grep -q "IuRoot/iu-repo"' _ "$out_gl"
# A git maintenance running: the lock stays, the step is green and says why. The stub records the pattern pgrep was asked with.
GB="$GL/busy-repo/.git/objects"; mkdir -p "$GB"; : > "$GB/maintenance.lock"; old 2 "$GB/maintenance.lock"
printf '%s\n' '#!/bin/sh' 'printf "%s\n" "$@" > "$FAKE_PGREP_ARGV"' 'exit 0' > "$FAKE/pgrep-busy"; chmod +x "$FAKE/pgrep-busy"
export FAKE_PGREP_ARGV="$TMP/pgrep-argv"
out_gb=$(DISK_SWEEP_PGREP="$FAKE/pgrep-busy" bash "$HERE/disk-sweep.sh" git-lock 2>&1); rc_gb=$?
check "git-lock: a running git maintenance keeps the lock, exit 0, says so" sh -c '[ "$1" -eq 0 ] && [ -f "$2" ] && printf "%s" "$3" | grep -q "^git-lock: skipped: a git maintenance"' _ "$rc_gb" "$GB/maintenance.lock" "$out_gb"
pat=$(tail -n 1 "$FAKE_PGREP_ARGV")
check "git-lock: the pattern matches git maintenance run --auto" sh -c 'printf "%s\n" "git maintenance run --auto" | grep -Eq "$1"' _ "$pat"
check "git-lock: the pattern skips a file watcher's fsmonitor daemon" sh -c '! printf "%s\n" "git -c gc.auto=0 -c maintenance.auto=false fsmonitor--daemon run" | grep -Eq "$1"' _ "$pat"
# A pgrep that gives no answer (exit 2): nothing removed, the step fails.
printf '%s\n' '#!/bin/sh' 'exit 2' > "$FAKE/pgrep-broken"; chmod +x "$FAKE/pgrep-broken"
out_gx=$(DISK_SWEEP_PGREP="$FAKE/pgrep-broken" bash "$HERE/disk-sweep.sh" git-lock 2>&1); rc_gx=$?
check "git-lock: a pgrep that gives no answer removes nothing and fails the step" sh -c '[ "$1" -ne 0 ] && [ -f "$2" ] && printf "%s" "$3" | grep -q "git-lock: FAILED: pgrep"' _ "$rc_gx" "$GB/maintenance.lock" "$out_gx"
DISK_SWEEP_PGREP="$FAKE/pgrep-none" bash "$HERE/disk-sweep.sh" git-lock >/dev/null 2>&1; rc_gz=$?
check "git-lock: once git is quiet the held lock goes" sh -c '[ "$1" -eq 0 ] && [ ! -e "$2" ]' _ "$rc_gz" "$GB/maintenance.lock"

# (l) fallow-cache: fallow's own prune, one day old; its "reclaimed" line is the summary, a failure fails the step.
FL="$TMP/fallow-bin"; mkdir -p "$FL"
printf '#!/bin/sh\necho "$@" > "%s"\necho "reclaimed 13.3 GiB across 316 of 589 entries"\necho "<hint/>"\n' "$TMP/fallow.args" > "$FL/fallow"; chmod +x "$FL/fallow"
out_f=$(PATH="$FL:$PATH" bash "$HERE/disk-sweep.sh" fallow-cache 2>&1); rc_f=$?
check "fallow-cache: prunes at one day and reports what it reclaimed" sh -c '[ "$1" -eq 0 ] && grep -q "^audit-cache prune --max-age-days 1 " "$3" && printf "%s" "$2" | grep -q "^fallow-cache: reclaimed 13.3 GiB across 316 of 589 entries, free space"' _ "$rc_f" "$out_f" "$TMP/fallow.args"
printf '#!/bin/sh\necho "cache lock held" >&2\nexit 2\n' > "$FL/fallow"
out_f2=$(PATH="$FL:$PATH" bash "$HERE/disk-sweep.sh" fallow-cache 2>&1); rc_f2=$?
check "fallow-cache: a failing prune fails the step and says why" sh -c '[ "$1" -ne 0 ] && printf "%s" "$2" | grep -q "^fallow-cache: FAILED: cache lock held"' _ "$rc_f2" "$out_f2"
printf '#!/bin/sh\nexec sleep 5\n' > "$FL/fallow"
out_f3=$(PATH="$FL:$PATH" DISK_SWEEP_FALLOW_TIMEOUT=1 bash "$HERE/disk-sweep.sh" fallow-cache 2>&1); rc_f3=$?
check "fallow-cache: a prune that runs out of time says so" sh -c '[ "$1" -ne 0 ] && printf "%s" "$2" | grep -q "^fallow-cache: FAILED: timed out after 1 s"' _ "$rc_f3" "$out_f3"

# (m) docker, VM stopped: a ~/.colima over the cap is named on one line; under it the step still only skips.
mkdir -p "$TMP/stopped" "$HOME/.colima/default"
printf '#!/bin/sh\nexit 1\n' > "$TMP/stopped/docker"; chmod +x "$TMP/stopped/docker"
echo x > "$HOME/.colima/default/disk"
out_vm=$(PATH="$TMP/stopped:$PATH" DISK_SWEEP_STOPPED_VM_MAX_GB=0 bash "$HERE/disk-sweep.sh" docker 2>&1); rc_vm=$?
check "docker: a stopped VM over the cap is named on one line, exit 0" sh -c '[ "$1" -eq 0 ] && printf "%s" "$2" | grep -q "^docker: skipped: docker info did not answer; ~/.colima holds .* GiB (over 0 GiB)"' _ "$rc_vm" "$out_vm"
out_vm2=$(PATH="$TMP/stopped:$PATH" bash "$HERE/disk-sweep.sh" docker 2>&1); rc_vm2=$?
check "docker: a stopped VM under the cap is only skipped, exit 0" sh -c '[ "$1" -eq 0 ] && printf "%s" "$2" | grep -qx "docker: skipped: daemon not reachable"' _ "$rc_vm2" "$out_vm2"

# (n) apple-container: a stopped builder goes, then untagged images; a running builder stays; a stopped service is said, not "nothing to do".
AC="$TMP/apple"; mkdir -p "$AC"
cat > "$AC/container" <<'CONTAINER'
#!/bin/sh
echo "$*" >> "$FAKE_AC_LOG"
case "$*" in
  "system status") case "$FAKE_AC_STATUS" in
      down) echo "apiserver is not running and not registered with launchd"; exit 1 ;;
      broken) echo "boom"; exit 70 ;;
    esac ;;
  "list --all --format json") printf '[{"configuration":{"id":"buildkit"},"status":{"state":"%s"}},{"configuration":{"id":"vpn"},"status":{"state":"running"}}]\n' "$FAKE_AC_BUILDER" ;;
  "image prune") [ -z "$FAKE_AC_PRUNE_FAIL" ] || echo "Error: failed to prune image ref=x" >&2; echo "Reclaimed 15 GB in disk space" >&2 ;;
esac
CONTAINER
chmod +x "$AC/container"
export FAKE_AC_LOG="$TMP/apple.log"
acsweep() { : > "$FAKE_AC_LOG"; DISK_SWEEP_CONTAINER="$AC/container" FAKE_AC_STATUS="${1:-}" FAKE_AC_BUILDER="${2:-stopped}" FAKE_AC_PRUNE_FAIL="${3:-}" bash "$HERE/disk-sweep.sh" apple-container 2>&1; }
out_ac=$(acsweep); rc_ac=$?
printf '%s\n' "$out_ac" | sed 's/^/    | /'
check "apple-container: exit 0, says what it freed" sh -c '[ "$1" -eq 0 ] && printf "%s" "$2" | grep -q "^apple-container: untagged images pruned (reclaimed 15 GB), stopped builder deleted, free space"' _ "$rc_ac" "$out_ac"
check "apple-container: never --all, no volume command" sh -c 'grep -qx "builder delete" "$1" && grep -qx "image prune" "$1" && ! grep -qE "^image prune .|volume" "$1"' _ "$FAKE_AC_LOG"
out_ac=$(acsweep "" running); rc_ac=$?
check "apple-container: a running builder stays" sh -c '[ "$1" -eq 0 ] && ! grep -q "builder delete" "$2" && printf "%s" "$3" | grep -q "builder running, left alone"' _ "$rc_ac" "$FAKE_AC_LOG" "$out_ac"
out_ac=$(acsweep down); rc_ac=$?
check "apple-container: a stopped service is said, nothing is run" sh -c '[ "$1" -eq 0 ] && ! grep -q prune "$2" && printf "%s" "$3" | grep -q "could not look, the container service is not running"' _ "$rc_ac" "$FAKE_AC_LOG" "$out_ac"
out_ac=$(acsweep broken); rc_ac=$?
check "apple-container: a status that fails otherwise fails the step" sh -c '[ "$1" -ne 0 ] && printf "%s" "$2" | grep -q "FAILED: could not look.*boom"' _ "$rc_ac" "$out_ac"
out_ac=$(acsweep "" stopped 1); rc_ac=$?
check "apple-container: an image that cannot be pruned fails the step" sh -c '[ "$1" -ne 0 ] && printf "%s" "$2" | grep -q "1 image(s) could not be pruned"' _ "$rc_ac" "$out_ac"

# (o) derived-data: an idle entry goes, a fresh one and an idle one held open stay.
DD="$TMP/dd"; mkdir -p "$DD/idle-aaa/Logs" "$DD/fresh-bbb/Logs" "$DD/held-ccc" "$DD/SourcePackages"
echo x > "$DD/idle-aaa/Logs/f"; echo x > "$DD/fresh-bbb/Logs/f"; echo x > "$DD/held-ccc/f"
old 5 "$DD/idle-aaa/Logs/f" "$DD/idle-aaa/Logs" "$DD/idle-aaa" "$DD/fresh-bbb" "$DD/held-ccc/f" "$DD/held-ccc" "$DD/SourcePackages"
printf '#!/bin/sh\necho p1; echo "n%s"\n' "$(cd "$DD" && pwd -P)/held-ccc/f" > "$FAKE/lsof-dd"; chmod +x "$FAKE/lsof-dd"
out_dd=$(DISK_SWEEP_DERIVED_DATA="$DD" DISK_SWEEP_LSOF="$FAKE/lsof-dd" bash "$HERE/disk-sweep.sh" derived-data 2>&1); rc_dd=$?
check "derived-data: exit 0, one removed" sh -c '[ "$1" -eq 0 ] && printf "%s" "$2" | grep -q "^derived-data: 1 entries"' _ "$rc_dd" "$out_dd"
check "derived-data: the idle entry is gone, the fresh and the held one stay" sh -c '[ ! -e "$1/idle-aaa" ] && [ -e "$1/fresh-bbb/Logs/f" ] && [ -e "$1/held-ccc/f" ] && [ -d "$1/SourcePackages" ]' _ "$DD"
out_dd=$(DISK_SWEEP_DERIVED_DATA="$DD" DISK_SWEEP_LSOF="$FAKE/lsof-dead" bash "$HERE/disk-sweep.sh" derived-data 2>&1); rc_dd=$?
check "derived-data: dead lsof fails the step" sh -c '[ "$1" -ne 0 ] && printf "%s" "$2" | grep -q "nothing removed"' _ "$rc_dd" "$out_dd"

exit "$fail"
