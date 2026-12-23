#!/bin/bash
# Hermetic suite for host-waste-check.sh: ps, launchctl, tailscale and sleep are stubs; nothing on the host is read or changed.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail=0
check() { local name=$1; shift; if "$@"; then echo "  ok  $name"; else echo "  FAIL $name"; fail=1; fi; }
has() { printf '%s' "$out" | grep -q -- "$1"; }
rc_is() { [ "$rc" -eq "$1" ]; }

printf '#!/bin/sh\nexit 0\n' > "$TMP/sleep"

# ps answers by its -o list; each scenario is a directory of canned outputs, chosen by STUB_SCENARIO.
cat > "$TMP/ps" <<STUB
#!/bin/sh
d="$TMP/\${STUB_SCENARIO:-calm}"
case "\$2" in
  ppid=,args=) cat "\$d/ppid-args.txt" ;;
  cputime=,comm=)
    n=\$(cat "$TMP/ps.n" 2>/dev/null || echo 0); echo \$((n + 1)) > "$TMP/ps.n"
    if [ "\$n" -eq 0 ]; then cat "\$d/cpu-1.txt"; else cat "\$d/cpu-2.txt"; fi ;;
  stat=,comm=) cat "\$d/comm.txt" ;;
  pid=,stat=,comm=) cat "\$d/pid-stat-comm.txt" ;;
  pid=,cputime=,comm=)
    n=\$(cat "$TMP/cpu.n" 2>/dev/null || echo 0); echo \$((n + 1)) > "$TMP/cpu.n"
    if [ "\$n" -eq 0 ]; then cat "\$d/pcpu-1.txt"; else cat "\$d/pcpu-2.txt"; fi ;;
  pid=,ppid=,uid=,etime=,args=) cat "\$d/tmp-orphans.txt" ;;
  pid=,ppid=,etime=,args=) cat "\$d/fsmonitor.txt" ;;
  args=) cat "\$d/args.txt" ;;
esac
STUB
# tailscale metrics print: two snapshots, 100 MiB apart in the busy scenario
cat > "$TMP/tailscale" <<STUB
#!/bin/sh
n=\$(cat "$TMP/ts.n" 2>/dev/null || echo 0); echo \$((n + 1)) > "$TMP/ts.n"
d="$TMP/\${STUB_SCENARIO:-calm}"
if [ "\$n" -eq 0 ]; then cat "\$d/metrics-1.txt"; else cat "\$d/metrics-2.txt"; fi
STUB
# launchctl: print-disabled reads the scenario's file; disable records its argument
cat > "$TMP/launchctl" <<STUB
#!/bin/sh
case "\$1" in
  print-disabled) cat "$TMP/\${STUB_SCENARIO:-calm}/disabled.txt" ;;
  disable) echo "\$2" > "$TMP/disabled.arg"; echo "\$2" >> "$TMP/disabled.all"; exit "\${STUB_DISABLE_RC:-0}" ;;
esac
STUB
# kill records its arguments; top answers kernel_task's TIME, 1:00:00 then 1:00:40 (40 s apart)
printf '#!/bin/sh\necho "$@" >> "%s/kill.log"\n' "$TMP" > "$TMP/kill"
cat > "$TMP/top" <<STUB
#!/bin/sh
n=\$(cat "$TMP/top.n" 2>/dev/null || echo 0); echo \$((n + 1)) > "$TMP/top.n"
echo "PID    TIME"
if [ "\$n" -eq 0 ]; then echo "0      1:00:00"; else echo "0      1:00:40"; fi
STUB
printf '#!/bin/sh\necho p1\necho fcwd\necho n/tmp/fake/basalt-ui/.git/fsmonitor--daemon.ipc\n' > "$TMP/lsof"
cat > "$TMP/footprint" <<STUB
#!/bin/sh
d="$TMP/\${STUB_SCENARIO:-calm}"
mb=\$(awk -v p="\$2" '\$1 == p { print \$2 }' "\$d/footprint.txt" 2>/dev/null)
echo "proc [\$2]: 64-bit    Footprint: \${mb:-1} MB (16384 bytes per page)"
STUB
chmod +x "$TMP/footprint"
rm -f "$TMP/top.n"
chmod +x "$TMP"/sleep "$TMP"/ps "$TMP"/tailscale "$TMP"/launchctl "$TMP"/kill "$TMP"/top "$TMP"/lsof

mkdir "$TMP/calm" "$TMP/busy"
# calm: no orphans, tailscaled 1 CPU s in the 10 s window (10 %), 1 MiB moved, agent disabled and stopped, 4 sshd processes
printf '    1 /sbin/launchd\n  500 sleep 5\n    1 /usr/bin/other 3\n' > "$TMP/calm/ppid-args.txt"
printf '  5:00.00 /opt/homebrew/opt/tailscale/bin/tailscaled\n' > "$TMP/calm/cpu-1.txt"
printf '  5:01.00 /opt/homebrew/opt/tailscale/bin/tailscaled\n' > "$TMP/calm/cpu-2.txt"
printf 'tailscaled_inbound_bytes_total{path="direct_ipv4"} 1048576\ntailscaled_outbound_bytes_total{path="derp"} 0\n' > "$TMP/calm/metrics-1.txt"
printf 'tailscaled_inbound_bytes_total{path="direct_ipv4"} 2097152\ntailscaled_outbound_bytes_total{path="derp"} 0\n' > "$TMP/calm/metrics-2.txt"
printf '\t"com.apple.mediaanalysisd" => disabled\n\t"com.apple.other" => enabled\n' > "$TMP/calm/disabled.txt"
printf 'S     /usr/libexec/other\nS     /System/Library/PrivateFrameworks/MediaAnalysisAccess.framework/x/mediaanalysisd-access\n' > "$TMP/calm/comm.txt"
printf 'sshd-session: jk [postauth]\nsshd-session: jk@notty\nsshd-session: jk [postauth]\nsshd-session: jk\n' > "$TMP/calm/args.txt"
# busy: 12 orphaned sleeps (41-style), tailscaled 6 CPU s in 10 s (60 %), 100 MiB moved, agent enabled and running, 30 sshd processes
{ for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do echo '    1 /bin/sleep 180'; done; echo '    1 sleep 30'; } > "$TMP/busy/ppid-args.txt"
printf '  1-00:00:00.00 /opt/homebrew/opt/tailscale/bin/tailscaled\n' > "$TMP/busy/cpu-1.txt"
printf '  1-00:00:06.00 /opt/homebrew/opt/tailscale/bin/tailscaled\n' > "$TMP/busy/cpu-2.txt"
printf 'tailscaled_inbound_bytes_total{path="direct_ipv4"} 0\ntailscaled_outbound_bytes_total{path="direct_ipv6"} 0\n' > "$TMP/busy/metrics-1.txt"
printf 'tailscaled_inbound_bytes_total{path="direct_ipv4"} 52428800\ntailscaled_outbound_bytes_total{path="direct_ipv6"} 52428800\n' > "$TMP/busy/metrics-2.txt"
printf '\t"com.apple.other" => enabled\n' > "$TMP/busy/disabled.txt"
printf 'Ss    /System/Library/PrivateFrameworks/MediaAnalysis.framework/Versions/A/mediaanalysisd\n' > "$TMP/busy/comm.txt"
{ for _ in $(seq 1 15); do echo 'sshd-session: jk [postauth]'; echo 'sshd-session: jk@notty'; done; } > "$TMP/busy/args.txt"

run() { local scenario=$1; shift; rm -f "$TMP/ps.n" "$TMP/ts.n" "$TMP/disabled.arg" "$TMP/disabled.all"
  out=$(env STUB_SCENARIO="$scenario" PS_BIN="$TMP/ps" LAUNCHCTL_BIN="$TMP/launchctl" TAILSCALE_BIN="$TMP/tailscale" FOOTPRINT_BIN="$TMP/footprint" TMPDIR="$TMP/tdir/" KILL_BIN="$TMP/kill" \
    HOST_WASTE_SLEEP_BIN="$TMP/sleep" LSOF_BIN="$TMP/lsof" TAILSCALED_WINDOW=10 bash "$HERE/host-waste-check.sh" "$@" 2>&1); rc=$?; }

echo "orphan-sleeps"
run calm orphan-sleeps
check "a sleep under a shell does not count: exit 0" rc_is 0
check "...says 0" has "^0 orphaned"
run busy orphan-sleeps
check "13 orphans over the limit of 10: WARN (2)" rc_is 2
check "...names the 180 s ones" has "sleep 180 x12"

echo "tailscaled"
run calm tailscaled
check "10 % over the window: exit 0" rc_is 0
check "...reports share and rate" has "at 10% of one core over 10s.*0.1 MiB/s"
run busy tailscaled
check "60 % over the window: WARN (2)" rc_is 2
check "...names the transfer volume" has "10.0 MiB/s moved"
check "...points at the doc" has "docs/host-waste.md"

echo "mediaanalysisd"
run calm mediaanalysisd
check "disabled and not running: exit 0" rc_is 0
run busy mediaanalysisd
check "enabled: WARN (2)" rc_is 2
check "...names the fix" has "make photos-analysis-off"
run calm mediaanalysisd
printf 'Ss    /System/Library/PrivateFrameworks/MediaAnalysis.framework/Versions/A/mediaanalysisd\n' > "$TMP/calm/comm.txt"
run calm mediaanalysisd
check "disabled but still running: WARN (2)" rc_is 2
check "...says it is still running" has "still running"

printf 'T     /System/Library/PrivateFrameworks/MediaAnalysis.framework/Versions/A/mediaanalysisd\n' > "$TMP/calm/comm.txt"
run calm mediaanalysisd
check "disabled and SIGSTOPped (state T): exit 0" rc_is 0

echo "stop-mediaanalysisd"
printf ' 4001 Ss /System/Library/PrivateFrameworks/MediaAnalysis.framework/Versions/A/mediaanalysisd\n 4002 S /x/mediaanalysisd-access\n 4003 T /System/Library/PrivateFrameworks/MediaAnalysis.framework/Versions/A/mediaanalysisd\n 4004 R /usr/bin/other\n' > "$TMP/calm/pid-stat-comm.txt"
rm -f "$TMP/kill.log"
out=$(env STUB_SCENARIO=calm PS_BIN="$TMP/ps" KILL_BIN="$TMP/kill" bash "$HERE/host-waste-check.sh" stop-mediaanalysisd 2>&1); rc=$?
check "stops the running daemon: exit 0" rc_is 0
check "...with SIGSTOP on pid 4001 only (not the -access helper, not the already stopped one)" test "$(cat "$TMP/kill.log")" = "-STOP 4001"
check "...says one process" has "stopped 1 process"
rm -f "$TMP/kill.log"
printf ' 4003 T /System/Library/PrivateFrameworks/MediaAnalysis.framework/Versions/A/mediaanalysisd\n' > "$TMP/calm/pid-stat-comm.txt"
out=$(env STUB_SCENARIO=calm PS_BIN="$TMP/ps" KILL_BIN="$TMP/kill" bash "$HERE/host-waste-check.sh" stop-mediaanalysisd 2>&1); rc=$?
check "an already stopped daemon is left alone" test ! -e "$TMP/kill.log"

echo "stop: photoanalysisd goes with it"
printf ' 4001 Ss /System/Library/PrivateFrameworks/PhotoAnalysis.framework/Versions/A/Support/photoanalysisd\n 4002 S /x/photolibraryd\n' > "$TMP/calm/pid-stat-comm.txt"
rm -f "$TMP/kill.log"
out=$(env STUB_SCENARIO=calm PS_BIN="$TMP/ps" KILL_BIN="$TMP/kill" bash "$HERE/host-waste-check.sh" stop-mediaanalysisd 2>&1); rc=$?
check "SIGSTOP on photoanalysisd, not on photolibraryd (the sync Download Originals needs)" test "$(cat "$TMP/kill.log")" = "-STOP 4001"

echo "bun-clone"
mkdir -p "$TMP/bunc/cache/a" "$TMP/bunc/tmp" "$TMP/bunc/root"
printf 'x' > "$TMP/bunc/cache/a/f"
printf '#!/bin/sh\nshift 2\ncase "$1" in */tmp) echo 9 ;; *) echo 7 ;; esac\n' > "$TMP/stat-split"
chmod +x "$TMP/stat-split"
out=$(env HOST_WASTE_BUN_CACHE="$TMP/bunc/cache" HOST_WASTE_TMP="$TMP/bunc/tmp" HOST_WASTE_ROOT="$TMP/bunc/root" bash "$HERE/host-waste-check.sh" bun-clone 2>&1); rc=$?
check "one volume and a working clone: exit 0" rc_is 0
out=$(env STAT_BIN="$TMP/stat-split" HOST_WASTE_BUN_CACHE="$TMP/bunc/cache" HOST_WASTE_TMP="$TMP/bunc/tmp" HOST_WASTE_ROOT="$TMP/bunc/root" bash "$HERE/host-waste-check.sh" bun-clone 2>&1); rc=$?
check "TMPDIR on another volume: WARN (2)" rc_is 2
check "...names TMPDIR" has "TMPDIR"
out=$(env HOST_WASTE_BUN_CACHE="$TMP/bunc/none" bash "$HERE/host-waste-check.sh" bun-clone 2>&1); rc=$?
check "no cache yet: exit 0" rc_is 0

echo "cpu"
printf ' 10 1:00.00 /usr/sbin/mediaanalysisd\n 11 0:10.00 /x/tailscaled\n 12 5:00.00 /usr/bin/other\n' > "$TMP/calm/pcpu-1.txt"
printf ' 10 1:30.00 /usr/sbin/mediaanalysisd\n 11 0:25.00 /x/tailscaled\n 12 6:00.00 /usr/bin/other\n 13 0:15.00 /usr/sbin/mediaanalysisd\n' > "$TMP/calm/pcpu-2.txt"
rm -f "$TMP/cpu.n"
out=$(env STUB_SCENARIO=calm PS_BIN="$TMP/ps" TOP_BIN="$TMP/top" HOST_WASTE_SLEEP_BIN="$TMP/sleep" bash "$HERE/host-waste-check.sh" cpu 30 2>&1); rc=$?
check "exit 0" rc_is 0
check "a respawned pid counts in full: mediaanalysisd (30 + 15) s / 30 s = 1.50 cores" has "1.50 cores  mediaanalysisd"
check "tailscaled 15 s / 30 s = 0.50 cores" has "0.50 cores  tailscaled"
check "kernel_task from top: 40 s / 30 s = 1.33 cores" has "1.33 cores  kernel_task"
check "an unlisted process is not counted" test -z "$(printf '%s' "$out" | grep other)"
check "total is the sum: 3.33 cores" has "3.33 cores  total"

echo "sshd-sessions"
run calm sshd-sessions
check "2 logins (4 processes, 2 [postauth]): exit 0" rc_is 0
run busy sshd-sessions
check "15 logins (30 processes, 15 [postauth]) under the limit of 20: exit 0" rc_is 0
out=$(env PS_BIN="$TMP/ps" STUB_SCENARIO=busy SSHD_SESSIONS_MAX=10 bash "$HERE/host-waste-check.sh" sshd-sessions 2>&1); rc=$?
check "a limit of 10 turns the same 15 into a WARN (2)" rc_is 2

echo "fix-mediaanalysisd"
run calm fix-mediaanalysisd
check "disables the user-domain agent" grep -q "gui/[0-9]*/com.apple.mediaanalysisd" "$TMP/disabled.arg"
check "...and photoanalysisd, the coordinator, first" bash -c "head -1 '$TMP/disabled.all' | grep -q 'gui/[0-9]*/com.apple.photoanalysisd' && grep -q 'com.apple.mediaanalysisd' '$TMP/disabled.all'"
check "...exit 0 and names the undo" has "undo: launchctl enable"
out=$(env STUB_DISABLE_RC=1 LAUNCHCTL_BIN="$TMP/launchctl" bash "$HERE/host-waste-check.sh" fix-mediaanalysisd 2>&1); rc=$?
check "a refused disable is a failure (1)" rc_is 1

echo "fsmonitor"
printf '    1     0 10-00:00:00 /sbin/launchd\n  100     1 05:00:00 /opt/homebrew/bin/git -c core.fsmonitor=true fsmonitor--daemon run\n' > "$TMP/calm/fsmonitor.txt"
printf '    1     0 10-00:00:00 /sbin/launchd\n 23336     1 2-00:00:00 /bin/zsh -l\n 7173 23336 13:47:34 /bin/sh -c exec 3<&0; "$@" fsmonitor--daemon run\n 7175  7173 13:47:34 /opt/homebrew/bin/git -c core.fsmonitor= fsmonitor--daemon run\n 7180     1 13:47:34 /opt/homebrew/bin/git -c core.fsmonitor=true fsmonitor--daemon run --detach --ipc-threads=8\n' > "$TMP/busy/fsmonitor.txt"
run calm fsmonitor
check "a daemon 5 h old is under the 6 h limit: exit 0" rc_is 0
check "...and the line says none" has "0 fsmonitor daemons over 6 h or 300 MB"
run busy fsmonitor
check "a daemon 13 h old WARNs (2)" rc_is 2
check "...counts each git daemon once, not its sh wrapper" has "2 fsmonitor daemons over 6 h or 300 MB"
check "...names the pid" has "pid 7175"
check "...matches a detached daemon (run --detach --ipc-threads=8)" has "pid 7180"
check "...names the socket, which lies in the repo .git" has "basalt-ui/.git/fsmonitor--daemon.ipc"
check "...walks the parents up to launchd" has "/bin/zsh -l <- 1 /sbin/launchd"
out=$(env STUB_SCENARIO=busy PS_BIN="$TMP/ps" LSOF_BIN="$TMP/lsof" FSMONITOR_MAX_AGE=999999 FOOTPRINT_BIN="$TMP/footprint" bash "$HERE/host-waste-check.sh" fsmonitor 2>&1); rc=$?
check "a limit above the daemon's age: exit 0" rc_is 0

echo "fsmonitor, a grown daemon"
mkdir "$TMP/grown"
printf '    1     0 10-00:00:00 /sbin/launchd\n  500     1 01:00:00 /opt/homebrew/bin/git -c core.fsmonitor=true fsmonitor--daemon run\n' > "$TMP/grown/fsmonitor.txt"
printf '500 412\n' > "$TMP/grown/footprint.txt"
run grown fsmonitor
check "a daemon 1 h old at 412 MB phys footprint WARNs (2)" rc_is 2
check "...names the footprint" has "pid 500, up 1 h, 412 MB phys footprint"
run calm fsmonitor
check "a daemon under 6 h and 300 MB: exit 0" rc_is 0

echo "tmp-orphans"
U="$(id -u)"
printf "  300     1 $U 02:00:00 /private/tmp/oc-young/opencode.exe serve\n  301    77 $U 05-00:00:00 /private/tmp/oc-live/opencode.exe serve\n  302     1 $U 05-00:00:00 /usr/local/bin/tool\n  303     1 65000 05-00:00:00 /private/tmp/root-owned/tool\n" > "$TMP/calm/tmp-orphans.txt"
run calm tmp-orphans
check "young, live-parent, outside-tmp and other-user processes: exit 0" rc_is 0
check "...says 0" has "^0 orphaned temp-folder processes"
printf "  400     1 $U 05-02:00:00 /private/tmp/oc-root.X/opencode.exe serve --port 1\n  401     1 $U 02:00:00 /private/tmp/oc-young/opencode.exe serve\n  402    77 $U 05-00:00:00 /private/tmp/oc-live/opencode.exe serve\n  403     1 $U 05-00:00:00 /usr/local/bin/tool\n  404     1 $U 02-00:00:00 $TMP/tdir/job/tool run\n  405     1 65000 05-00:00:00 /private/tmp/root-owned/tool\n" > "$TMP/busy/tmp-orphans.txt"
printf '400 113\n404 40\n' > "$TMP/busy/footprint.txt"
rm -f "$TMP/kill.log"
run busy tmp-orphans
check "two orphans over a day from a temp folder: WARN (2)" rc_is 2
check "...says 2" has "^2 orphaned temp-folder processes"
check "...names the /private/tmp one with its age and footprint" has "pid 400, up 122 h, 113 MB phys footprint"
check "...names the one under TMPDIR" has "pid 404, up 48 h, 40 MB phys footprint"
check "...not the young one" test -z "$(printf '%s' "$out" | grep 'pid 401')"
check "...not the one with a live parent" test -z "$(printf '%s' "$out" | grep 'pid 402')"
check "...not a program outside a temp folder" test -z "$(printf '%s' "$out" | grep 'pid 403')"
check "...not another user's" test -z "$(printf '%s' "$out" | grep 'pid 405')"
check "...and it kills nothing" test ! -e "$TMP/kill.log"

echo "usage"
run calm bogus
check "an unknown verb is a usage error" rc_is 64

exit $fail