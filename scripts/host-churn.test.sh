#!/bin/bash
# A German locale prints decimal commas and German git/tool messages; the assertions expect C.
export LC_ALL=C LANG=C
# Hermetic suite for host-churn.sh: top and ps are stubs, the log and state live in a scratch directory.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail=0
check() { local name=$1; shift; if "$@"; then echo "  ok  $name"; else echo "  FAIL $name"; fail=1; fi; }
has() { printf '%s' "$out" | grep -q -- "$1"; }

cat > "$TMP/top" <<'STUB'
#!/bin/sh
cat <<'EOF'
CPU usage: 1.00% user, 1.00% sys, 98.00% idle
  PID PPID %CPU COMMAND
    1    0 5.0 launchd
CPU usage: 30.00% user, 55.50% sys, 14.50% idle
  PID PPID %CPU COMMAND
  101    1 80.0 fseventsd
  202  101 60.5 rm
EOF
STUB
cat > "$TMP/ps" <<'STUB'
#!/bin/sh
case "$*" in
  *"comm="*) echo /usr/libexec/fakeparent ;;
  *"time="*) n=$(cat "$HOST_CHURN_STATE.n" 2>/dev/null || echo 0); echo $((n + 1)) > "$HOST_CHURN_STATE.n"
             if [ "$n" -eq 0 ]; then echo "10:00.00"; else echo "10:30.00"; fi ;;
esac
STUB
mkdir -p "$TMP/bin"
cat > "$TMP/bin/pgrep" <<'STUB'
#!/bin/sh
# fseventsd is pid 4242; no claude process runs (pgrep exits 1 on no match, as the real one does)
[ "$2" = fseventsd ] && { echo 4242; exit 0; }
exit 1
STUB
chmod +x "$TMP/top" "$TMP/ps" "$TMP/bin/pgrep"
export PATH="$TMP/bin:$PATH"
export HOST_CHURN_LOG="$TMP/log.tsv" HOST_CHURN_STATE="$TMP/prev" TOP_BIN="$TMP/top" PS_BIN="$TMP/ps"

out=$(bash "$HERE/host-churn.sh" sample 2>&1); rc=$?
check "sample exits 0" [ "$rc" -eq 0 ]
row=$(tail -n 1 "$TMP/log.tsv")
check "row carries the second top sample's system share" bash -c "printf '%s' '$row' | cut -f3 | grep -qx '55.50'"
check "row names the busiest process with its parent" bash -c "printf '%s' '$row' | grep -q 'fseventsd(101<-fakeparent)=80.0;'"
check "first row has no fseventsd delta" bash -c "printf '%s' '$row' | cut -f6 | grep -qx -- '-'"

check "...and zero claude processes is a row, not an abort" bash -c "tail -n 1 '$TMP/log.tsv' | cut -f7 | grep -qx 0"
sleep 1
bash "$HERE/host-churn.sh" sample >/dev/null 2>&1
check "second row has an fseventsd delta in cores" bash -c "tail -n 1 '$TMP/log.tsv' | cut -f6 | grep -Eq '^[0-9]+\\.[0-9]+$'"

# report: rows older than the window are left out, the rest are averaged
now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
old=$(date -u -v-3H +%Y-%m-%dT%H:%M:%SZ)
printf '%s\t10\t90.0\t5.0\t5.0\t1.00\t3\told(1<-x)=99;\n' "$old" > "$HOST_CHURN_LOG"
printf '%s\t40\t60.0\t30.0\t10.0\t0.50\t10\trm(7<-bash)=70;\n' "$now" >> "$HOST_CHURN_LOG"
printf '%s\t44\t50.0\t40.0\t10.0\t0.30\t12\trm(8<-bash)=60;fseventsd(9<-launchd)=30;glitch(5<-launchd)=56138482.;\n' "$now" >> "$HOST_CHURN_LOG"
out=$(bash "$HERE/host-churn.sh" report 60 2>&1)
check "report counts only the window's rows" has "(2 rows)"
check "report averages system CPU" has "system 55.0 %"
check "report averages fseventsd cores" has "0.40 cores mean"
check "report sums the busiest processes by name" has "130  rm"
check "report drops a sample top misread as millions of percent" bash -c "! printf '%s' '$out' | grep -q glitch"
check "report leaves the old row out" bash -c "! printf '%s' '$out' | grep -q old"

out=$(bash "$HERE/host-churn.sh" bogus 2>&1); rc=$?
check "an unknown verb exits 64" [ "$rc" -eq 64 ]

[ "$fail" -eq 0 ] && echo "host-churn: all checks passed" || { echo "host-churn: FAILED"; exit 1; }
