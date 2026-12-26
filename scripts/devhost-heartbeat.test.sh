#!/usr/bin/env bash
# A German locale prints decimal commas and German git/tool messages; the assertions expect C.
export LC_ALL=C LANG=C
# devhost-heartbeat.test.sh — the bounded run, the composite budget, the side-monitors-first order and the
# exit semantics of devhost-health-check.sh, end to end with a stub `curl` first on PATH (records every
# push) and stub tool binaries. DEVHOST_COMPONENTS narrows the composite to the components under test.
# Usage: scripts/devhost-heartbeat.test.sh   (exit 0 = all pass)
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
pass=0; fail=0
ok()  { printf '  \033[32mok\033[0m   %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; [[ -n "${2:-}" ]] && printf '         %s\n' "$2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1" "expected [$2] got [$3]"; fi; }
assert_contains() { case "$3" in *"$2"*) ok "$1" ;; *) bad "$1" "[$3] does not contain [$2]" ;; esac; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/devhost-heartbeat-test.XXXXXX")" || exit 2
cleanup() {
  # Only the sleepers this test's stub recorded, by pid; never a pattern kill.
  [[ -f "$TMP/sleeper.pids" ]] && while read -r p; do kill -KILL "$p" 2>/dev/null; done < "$TMP/sleeper.pids"
  rm -rf "$TMP"
}
trap cleanup EXIT
mkdir -p "$TMP/bin" "$TMP/state" "$TMP/diag" "$TMP/vm"
printf '#!/bin/sh\necho stub-token\n' > "$TMP/secrets-run-default"; chmod +x "$TMP/secrets-run-default"

# curl stub: records the full arg list of every call; STUB_CURL_FAIL=1 fails like a refused push.
cat > "$TMP/bin/curl" <<STUB
#!/bin/sh
k=""; p=""; for a in "\$@"; do [ "\$p" = -K ] && k=\$(sed 's/^url = //' "\$a" | tr -d '"'); p="\$a"; done
args="\$* \$k"
echo "\$args" >> "$TMP/curl.log"
case "\$args" in *kuma-door.stub*) echo 200; exit 0 ;; esac
case "\$args" in *api/push/composite*) date +%s >> "$TMP/liveness.ts" ;; esac
[ "\${STUB_NTFY_FAIL:-0}" = 1 ] && case "\$args" in *ntfy.invalid*) exit 22 ;; esac
case "\$args" in *api/push/*) ;; *7793*)
  # STUB_FACTORY_DOWN=1: refused every time; =N>1: refused the first N-1 calls, then answers (a restart gap).
  if [ "\${STUB_FACTORY_DOWN:-0}" != 0 ]; then
    n=\$(cat "$TMP/factory.calls" 2>/dev/null || echo 0); n=\$((n + 1)); echo "\$n" > "$TMP/factory.calls"
    if [ "\${STUB_FACTORY_DOWN}" = 1 ] || [ "\$n" -lt "\${STUB_FACTORY_DOWN}" ]; then exit 7; fi
  fi
  # STUB_FACTORY_ROUTES: extra heartbeat fields, e.g. ',"routeP95Ms":3000,"routeSamples":25'.
  echo "{\"heartbeat\":{\"ok\":true,\"tickAt\":\"t\",\"queueMovedAt\":\"q\"\${STUB_FACTORY_ROUTES:-}}}"; exit 0 ;; esac
case "\$args" in *--unix-socket*_ping*) echo OK; exit 0 ;; esac
# STUB_CHROME_DOWN=1: the research Chrome's DevTools port refuses (curl -f / connection refused).
[ "\${STUB_CHROME_DOWN:-0}" = 1 ] && case "\$args" in *:9222/*) exit 7 ;; esac
[ "\${STUB_CURL_FAIL:-0}" = 1 ] && exit 22
# STUB_CURL_TIMEOUT=once: the first push call times out (rc 28), later ones answer; =always: every push call does.
case "\$args" in *api/push/*)
  if [ "\${STUB_CURL_TIMEOUT:-0}" != 0 ]; then
    n=\$(cat "$TMP/timeout.calls" 2>/dev/null || echo 0); n=\$((n + 1)); echo "\$n" > "$TMP/timeout.calls"
    if [ "\${STUB_CURL_TIMEOUT}" = always ] || [ "\$n" = 1 ]; then exit 28; fi
  fi ;; esac
exit 0
STUB
# obsidian stub: version answers, or hangs (and leaves a grandchild sleeper) when STUB_OBSIDIAN_HANG=1.
cat > "$TMP/obsidian" <<STUB
#!/bin/sh
if [ "\${STUB_OBSIDIAN_HANG:-0}" = 1 ]; then
  sh -c 'echo \$\$ >> "$TMP/sleeper.pids"; exec sleep 300' &
  sleep 300
fi
echo 1.0.0
STUB
# drift stub: counts its runs; STUB_DRIFT_HANG=1 hangs (with a grandchild sleeper) like a stuck network call.
cat > "$TMP/drift-stub.sh" <<STUB
#!/bin/bash
echo run >> "$TMP/drift.runs"
if [ "\${STUB_DRIFT_HANG:-0}" = 1 ]; then
  sh -c 'echo \$\$ >> "$TMP/sleeper.pids"; exec sleep 300' &
  sleep 300
fi
exit 0
STUB
# Load stub: every run reads a quiet 8-CPU host unless STUB_LOAD says otherwise, never the real one.
cat > "$TMP/load-sysctl" <<'STUB'
#!/bin/sh
case "$*" in *hw.ncpu*) echo 8 ;; *vm.loadavg*) echo "{ ${STUB_LOAD:-1.5} 1.0 1.0 }" ;; *) exit 1 ;; esac
STUB
chmod +x "$TMP/bin/curl" "$TMP/obsidian" "$TMP/load-sysctl"
# ask-human stub (every case gets it, so no test can raise a real Errand): logs its argv to ask.log and a marker to
# curl.log, so a test can see the order against the pushes. STUB_ASK_HANG=1 hangs like a stuck factory call.
cat > "$TMP/ask-human-stub" <<STUB
#!/bin/sh
if [ "\${1:-}" = reap ]; then
  echo reap >> "$TMP/reap.log"
  echo "human-queue reaped" >> "$TMP/curl.log"
  if [ "\${STUB_REAP_HANG:-0}" = 1 ]; then sleep 300; fi
  exit "\${STUB_REAP_RC:-0}"
fi
echo "\$*" >> "$TMP/ask.log"
echo "ask-human called" >> "$TMP/curl.log"
if [ "\${STUB_ASK_HANG:-0}" = 1 ]; then sleep 300; fi
echo errand_test
exit 0
STUB
# tailscale stub: status --json prints ts-status.json (written by ts_status below); any other call fails.
cat > "$TMP/tailscale-stub" <<STUB
#!/bin/sh
case "\$*" in *"status --json"*) cat "$TMP/ts-status.json" ;; *) exit 1 ;; esac
STUB
chmod +x "$TMP/ask-human-stub" "$TMP/tailscale-stub"
printf 'http://kuma.invalid/api/push/composite\n' > "$TMP/composite-url"
printf 'http://kuma.invalid/api/push/detail\n' > "$TMP/detail-url"
printf 'http://kuma.invalid/api/push/factory\n' > "$TMP/factory-url"

# run_script <env assignments...> — runs the real script; sets RC and ELAPSED (output in $TMP/out.log).
run_script() {
  : > "$TMP/curl.log"
  local t0=$SECONDS
  env PATH="$TMP/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
    DEVHOST_HEALTH_STATE_DIR="$TMP/state" \
    DEVHOST_PUSH_URL_FILE="$TMP/composite-url" DEVHOST_DETAIL_PUSH_URL_FILE="$TMP/detail-url" \
    DEVHOST_LIVENESS="" \
    DEVHOST_LOAD_SYSCTL_BIN="$TMP/load-sysctl" \
    FACTORY_PUSH_URL_FILE="$TMP/factory-url" FACTORY_HEALTH_URL="http://127.0.0.1:7793/health" \
    SECRETS_FRESHNESS_PUSH_URL_FILE="$TMP/none-secrets-url" \
    CURL_BIN="$TMP/bin/curl" JQ_BIN=/usr/bin/jq \
    DEVHOST_DRIFT_CHECK_BIN="$TMP/none-drift.sh" \
    DEVHOST_FACTORY_HOME="$TMP/factory-home" DEVHOST_FACTORY_BIN="$TMP/factory-cli" \
    DEVHOST_DELIBERATE_RESTART_DIR="$TMP/restart-marks" \
    DEVHOST_DIAGNOSTIC_REPORTS_DIR="$TMP/diag" DEVHOST_SNAPSHOT_LOG="$TMP/snapshots.jsonl" DEVHOST_SWAP_DIR="$TMP/vm" \
    NTFY_URL="http://ntfy.invalid" NTFY_CONFIG="$TMP/none-ntfy.yml" SECRETS_RUN_BIN="$TMP/secrets-run-default" \
    OBSIDIAN_BIN="$TMP/obsidian" TAILSCALE_BIN=/usr/bin/false DEVHOST_ASK_HUMAN_BIN="$TMP/ask-human-stub" \
    DEVHOST_SNAPSHOT_START_LIMIT=0 DEVHOST_TRANSIENT_FAILS=1 DEVHOST_BOOT_GRACE_SECONDS=0 DEVHOST_BOOT_RECORD=0 \
    "$@" /bin/bash "$HERE/devhost-health-check.sh" >"$TMP/out.log" 2>&1
  RC=$?
  ELAPSED=$(( SECONDS - t0 ))
}
pushes() { /usr/bin/grep -c 'api/push/' "$TMP/curl.log"; }

echo "healthy components: one up push, exit 0"
run_script DEVHOST_COMPONENTS="check_obsidian"
assert_eq "exit 0" 0 "$RC"
assert_contains "composite pushed up" "status=up" "$(/usr/bin/grep 'push/detail' "$TMP/curl.log")"

echo "a hung tool fails only its own component, the push still goes out"
run_script DEVHOST_COMPONENTS="check_obsidian check_agents_md_flag" DEVHOST_COMPONENT_TIMEOUT=1 STUB_OBSIDIAN_HANG=1
composite=$(/usr/bin/grep 'push/detail' "$TMP/curl.log")
assert_contains "push is down" "status=down" "$composite"
assert_contains "msg names the component and the timeout" "check_obsidian timed out after 1s" "$composite"
assert_eq "a DOWN verdict that was delivered exits 0" 0 "$RC"
(( ELAPSED < 20 )) && ok "bounded runtime (${ELAPSED}s)" || bad "bounded runtime" "took ${ELAPSED}s"
# side monitors push independently, before the composite, even when a composite component hangs (same run)
assert_eq "liveness + factory + composite summary + detail = 4 pushes" 4 "$(pushes)"
order=$(/usr/bin/grep -o 'push/[a-z]*' "$TMP/curl.log" | /usr/bin/tr '\n' ' ')
assert_eq "liveness first, side monitors next, detail last" "push/composite push/factory push/detail push/composite " "$order"
assert_contains "the hung component does not turn the composite DOWN" "status=up" "$(/usr/bin/grep 'push/composite' "$TMP/curl.log" | /usr/bin/tail -1)"
assert_contains "factory relayed up" "status=up" "$(/usr/bin/grep 'push/factory' "$TMP/curl.log")"
left=0
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  left=0
  if [[ -f "$TMP/sleeper.pids" ]]; then
    while read -r p; do kill -0 "$p" 2>/dev/null && left=$((left + 1)); done < "$TMP/sleeper.pids"
  fi
  (( left == 0 )) && break
  sleep 0.1
done
assert_eq "no grandchild sleeper survives the group kill" 0 "$left"

echo "check_claude_auth has its own, wider bound (a slow claude cold start is not a hang)"
cat > "$TMP/claude-slow" <<STUB
#!/bin/sh
sleep 3
echo '{"loggedIn":true,"subscriptionType":"max"}'
STUB
chmod +x "$TMP/claude-slow"
run_script DEVHOST_COMPONENTS="check_claude_auth" DEVHOST_COMPONENT_TIMEOUT=1 DEVHOST_CLAUDE_AUTH_TIMEOUT=15 \
  DEVHOST_SLOW_COMPONENT_LOG=2 CLAUDE_BIN="$TMP/claude-slow" DEVHOST_CLAUDE_ACCOUNTS_REGISTRY="$TMP/none-registry.json"
composite=$(/usr/bin/grep 'push/detail' "$TMP/curl.log")
assert_contains "slow auth probe still reads as up" "status=up" "$composite"
assert_contains "slow component is named in the local log" "slow component: check_claude_auth took" "$(/bin/cat "$TMP/out.log")"
run_script DEVHOST_COMPONENTS="check_claude_auth" DEVHOST_COMPONENT_TIMEOUT=1 DEVHOST_CLAUDE_AUTH_TIMEOUT=1 \
  CLAUDE_BIN="$TMP/claude-slow" DEVHOST_CLAUDE_ACCOUNTS_REGISTRY="$TMP/none-registry.json"
assert_contains "past its own bound it still fails as a hung tool" "check_claude_auth timed out after 1s" "$(/usr/bin/grep 'push/detail' "$TMP/curl.log")"

echo "budget spent: a component the budget skipped is WARN, never FAIL, and keeps its failure streak"
run_script DEVHOST_COMPONENTS="check_obsidian check_agents_md_flag" DEVHOST_COMPONENT_TIMEOUT=30 DEVHOST_HEARTBEAT_BUDGET=1 STUB_OBSIDIAN_HANG=1
composite=$(/usr/bin/grep 'push/detail' "$TMP/curl.log")
assert_contains "later component not run is a WARN" "WARN: check_agents_md_flag not run (heartbeat budget spent)" "$composite"
case "$composite" in *"FAIL: check_agents_md_flag"*) bad "later component is never a FAIL" "$composite" ;; *) ok "later component is never a FAIL" ;; esac
(( ELAPSED < 20 )) && ok "bounded runtime (${ELAPSED}s)" || bad "bounded runtime" "took ${ELAPSED}s"
run_script DEVHOST_COMPONENTS="check_obsidian" DEVHOST_HEARTBEAT_BUDGET=0
assert_contains "zero budget runs nothing, as a WARN" "WARN: check_obsidian not run (heartbeat budget spent)" "$(/usr/bin/grep 'push/detail' "$TMP/curl.log")"
assert_contains "zero budget: the detail push is up" "status=up" "$(/usr/bin/grep 'push/detail' "$TMP/curl.log")"
printf '2\n' > "$TMP/state/fail-check_obsidian"
run_script DEVHOST_COMPONENTS="check_obsidian" DEVHOST_HEARTBEAT_BUDGET=0
assert_eq "a not-run component keeps its failure streak" 2 "$(cat "$TMP/state/fail-check_obsidian")"

echo "a timeout on an overloaded host is slow, not broken: it needs the longer streak; a cut-off one is not run"
rm -f "$TMP/state/fail-check_obsidian"
overload_run() { run_script DEVHOST_COMPONENTS="check_obsidian" DEVHOST_COMPONENT_TIMEOUT=1 STUB_OBSIDIAN_HANG=1 STUB_LOAD=40; composite=$(/usr/bin/grep 'push/detail' "$TMP/curl.log"); }
overload_run
assert_contains "overloaded: push stays up" "status=up" "$composite"
assert_contains "overloaded: the streak is 6" "check_obsidian timed out after 1s (hung tool; killed) on an overloaded host (degraded 1/6" "$composite"
printf '5\n' > "$TMP/state/fail-check_obsidian"
overload_run
assert_contains "overloaded past the longer streak: down" "status=down" "$composite"
printf '2\n' > "$TMP/state/fail-check_obsidian"
run_script DEVHOST_COMPONENTS="check_obsidian" DEVHOST_COMPONENT_TIMEOUT=30 DEVHOST_HEARTBEAT_BUDGET=5 STUB_OBSIDIAN_HANG=1
composite=$(/usr/bin/grep 'push/detail' "$TMP/curl.log")
assert_contains "cut off by the budget: push stays up" "status=up" "$composite"
assert_contains "cut off by the budget: WARN" "WARN: check_obsidian not " "$composite"
assert_eq "cut off by the budget: keeps the streak" 2 "$(cat "$TMP/state/fail-check_obsidian")"
rm -f "$TMP/state/fail-check_obsidian"

echo "exit 75 (undelivered) only when a push was not delivered; exit 1 when no push URL resolves"
run_script DEVHOST_COMPONENTS="check_obsidian" STUB_CURL_FAIL=1
assert_eq "failed push exits 75" 75 "$RC"
run_script DEVHOST_COMPONENTS="check_obsidian" DEVHOST_PUSH_URL_FILE="$TMP/missing-url"
assert_eq "no push URL exits 1" 1 "$RC"
assert_eq "...and pushes nothing" 0 "$(pushes)"

echo "a push that times out once is retried: exit 0; a dead Kuma still exits 75 and retries only once"
rm -f "$TMP/timeout.calls"
run_script DEVHOST_COMPONENTS="check_obsidian" STUB_CURL_TIMEOUT=once
assert_eq "one timed-out push is absorbed by the retry" 0 "$RC"
base=$(( $(pushes) - 1 ))
rm -f "$TMP/timeout.calls"
run_script DEVHOST_COMPONENTS="check_obsidian" STUB_CURL_TIMEOUT=always
assert_eq "Kuma down: exit 75" 75 "$RC"
assert_eq "Kuma down: one retry in the whole run, not one per push" $(( base + 1 )) "$(pushes)"

echo "human queue: every run reaps after the composite push; a hung or failing reap never touches the verdict"
: > "$TMP/reap.log"
run_script DEVHOST_COMPONENTS="check_obsidian"
assert_eq "one reap per run" 1 "$(/usr/bin/wc -l < "$TMP/reap.log" | /usr/bin/tr -d ' ')"
detl=$(/usr/bin/grep -n 'push/detail' "$TMP/curl.log" | /usr/bin/head -1 | /usr/bin/cut -d: -f1)
reapl=$(/usr/bin/grep -n 'human-queue reaped' "$TMP/curl.log" | /usr/bin/head -1 | /usr/bin/cut -d: -f1)
(( detl < reapl )) && ok "the pushes go before the reap" || bad "the pushes go before the reap" "push line $detl, reap line $reapl"
run_script DEVHOST_COMPONENTS="check_obsidian" STUB_REAP_HANG=1 DEVHOST_HUMAN_REAP_TIMEOUT=1
assert_eq "hung reap: heartbeat exits 0" 0 "$RC"
assert_contains "hung reap is logged" "human-queue sweep failed (rc 124)" "$(cat "$TMP/out.log")"
(( ELAPSED < 20 )) && ok "a hung reap is bounded (${ELAPSED}s)" || bad "a hung reap is bounded" "took ${ELAPSED}s"
run_script DEVHOST_COMPONENTS="check_obsidian" STUB_REAP_RC=1
assert_eq "failed reap: heartbeat exits 0" 0 "$RC"
assert_contains "failed reap is logged" "human-queue sweep failed (rc 1)" "$(cat "$TMP/out.log")"

echo "drift: runs once after the composite, the stamp holds it back for 20 h"
rm -f "$TMP/drift.runs" "$TMP/state/drift-last-run"
runs() { if [[ -f "$TMP/drift.runs" ]]; then /usr/bin/wc -l < "$TMP/drift.runs" | /usr/bin/tr -d ' '; else echo 0; fi; }
run_script DEVHOST_COMPONENTS="check_obsidian" DEVHOST_DRIFT_CHECK_BIN="$TMP/drift-stub.sh"
assert_eq "first run executes drift" 1 "$(runs)"
assert_eq "exit 0" 0 "$RC"
[[ -f "$TMP/state/drift-last-run" ]] && ok "stamp written" || bad "stamp written"
run_script DEVHOST_COMPONENTS="check_obsidian" DEVHOST_DRIFT_CHECK_BIN="$TMP/drift-stub.sh"
assert_eq "second run within 20 h skips drift" 1 "$(runs)"
touch -t 200001010000 "$TMP/state/drift-last-run"
run_script DEVHOST_COMPONENTS="check_obsidian" DEVHOST_DRIFT_CHECK_BIN="$TMP/drift-stub.sh"
assert_eq "an old stamp runs drift again" 2 "$(runs)"

echo "drift: a hung script is killed at its timeout, the heartbeat still exits 0, the retry comes in ~1 h"
rm -f "$TMP/state/drift-last-run"
run_script DEVHOST_COMPONENTS="check_obsidian" DEVHOST_DRIFT_CHECK_BIN="$TMP/drift-stub.sh" DEVHOST_DRIFT_TIMEOUT=1 STUB_DRIFT_HANG=1
assert_eq "hung drift: heartbeat exits 0" 0 "$RC"
assert_contains "timeout is logged" "drift-check timed out after 1s" "$(cat "$TMP/out.log")"
assert_contains "composite still pushed" "status=up" "$(/usr/bin/grep 'push/detail' "$TMP/curl.log")"
(( ELAPSED < 20 )) && ok "bounded runtime (${ELAPSED}s)" || bad "bounded runtime" "took ${ELAPSED}s"
age=$(( $(date +%s) - $(stat -f %m "$TMP/state/drift-last-run") ))
(( age >= 68000 && age <= 69000 )) && ok "timed-out run is stamped to retry in ~1 h" || bad "retry stamp" "age ${age}s"
run_script DEVHOST_COMPONENTS="check_obsidian" DEVHOST_DRIFT_CHECK_BIN="$TMP/drift-stub.sh" DEVHOST_DRIFT_TIMEOUT=2
assert_eq "no retry before the hour is up" 3 "$(runs)"

echo "check_claude_auth wired through the real script: composite verdict and message"
cat > "$TMP/claude" <<'STUB'
#!/bin/sh
if [ "${STUB_CLAUDE_DEAD:-0}" = 1 ]; then echo '{"loggedIn":false}'; else echo '{"loggedIn":true,"subscriptionType":"max"}'; fi
STUB
printf '#!/bin/sh\nexit 1\n' > "$TMP/secrets-run"
printf '#!/bin/sh\necho %s\n' "'{\"accounts\":[{\"id\":\"iu\",\"severity\":\"PASS\",\"detail\":\"login valid\"}]}'" > "$TMP/ca"
echo '{"accounts":{"iu":{"dir":null,"enabled":true}}}' > "$TMP/registry.json"
chmod +x "$TMP/claude" "$TMP/secrets-run" "$TMP/ca"
run_script DEVHOST_COMPONENTS="check_claude_auth" CLAUDE_BIN="$TMP/claude" SECRETS_RUN_BIN="$TMP/secrets-run" \
  DEVHOST_CLAUDE_ACCOUNT_BIN="$TMP/ca" DEVHOST_CLAUDE_ACCOUNTS_REGISTRY="$TMP/registry.json"
composite=$(/usr/bin/grep 'push/detail' "$TMP/curl.log")
assert_contains "logged in: push is up" "status=up" "$composite"
assert_contains "logged in: message" "claude auth ok (max)" "$composite"
run_script DEVHOST_COMPONENTS="check_claude_auth" CLAUDE_BIN="$TMP/claude" SECRETS_RUN_BIN="$TMP/secrets-run" \
  DEVHOST_CLAUDE_ACCOUNT_BIN="$TMP/ca" DEVHOST_CLAUDE_ACCOUNTS_REGISTRY="$TMP/registry.json" STUB_CLAUDE_DEAD=1
composite=$(/usr/bin/grep 'push/detail' "$TMP/curl.log")
assert_contains "dead login, dead token: push is down" "status=down" "$composite"
assert_contains "dead login: message" "billing API credits" "$composite"

echo "check_quota: each account's mode mark and, when it will not be full at its reset, the forecast in words (fixture status output)"
cat > "$TMP/ca-quota" <<'STUB'
#!/bin/sh
case "$1" in
  usage) cat <<'JSON'
{"default_account":"iu","accounts":[
 {"id":"iu","enabled":true,"five_hour":null,"seven_day":20,"age_s":30},
 {"id":"me","enabled":true,"five_hour":25,"seven_day":3,"age_s":30},
 {"id":"me2","enabled":true,"five_hour":4,"seven_day":0,"age_s":30}]}
JSON
  ;;
  status) [ "${STUB_STATUS_FAIL:-0}" = 1 ] && exit 1; cat <<'JSON'
{"accounts":[
 {"id":"iu","mode":{"kind":"reserve","for":"fable","expired":false},"forecast":{"weekly_at_reset":20,"full_at":null,"waste_percent":80}},
 {"id":"me","mode":{"kind":"normal","expired":false},"forecast":{"weekly_at_reset":100,"full_at":"2026-11-24T04:03:36.978Z","waste_percent":0}},
 {"id":"me2","mode":{"kind":"drain","until":"reset","expired":false},"forecast":{"weekly_at_reset":0,"full_at":null,"waste_percent":100}}]}
JSON
  ;;
esac
STUB
chmod +x "$TMP/ca-quota"
quota_run() { run_script DEVHOST_COMPONENTS="check_quota" DEVHOST_CLAUDE_ACCOUNT_BIN="$TMP/ca-quota" "$@"; composite=$(/usr/bin/grep 'push/detail' "$TMP/curl.log"); }
quota_run
assert_contains "drain and reserve show their marks beside the id" "me2↓ 5h 4% · 7d 0%" "$composite"
assert_contains "reserve mark" "iu◆ 7d 20%" "$composite"
assert_contains "a normal account has no mark" "me 5h 25% · 7d 3%" "$composite"
assert_contains "forecast in words for an account that will not be full" "ends the week at 0%, 100% unused at reset" "$composite"
assert_contains "forecast for the reserve account" "ends the week at 20%, 80% unused at reset" "$composite"
assert_eq "no forecast for an account that fills" 2 "$(printf '%s' "$composite" | /usr/bin/grep -o 'ends the week' | wc -l | tr -d ' ')"
quota_run STUB_STATUS_FAIL=1
assert_contains "status unreadable: the row is as before" "iu 7d 20% | me 5h 25% · 7d 3% | me2 5h 4% · 7d 0%" "$composite"

echo "check_memory: parked swap is a WARN, only a leak-sized share FAILs; fseventsd over the limit is named"
cat > "$TMP/sysctl" <<'STUB'
#!/bin/sh
case "$*" in
  *pressure_level*) echo "${STUB_PRESSURE:-1}" ;;
  *swapusage*) echo "total = 40960.00M  used = ${STUB_SWAP_MB:-100}.00M  free = 1.00M  (encrypted)" ;;
  *memsize*) echo 34359738368 ;;
esac
STUB
printf '#!/bin/sh\n[ "${STUB_FSEVENTSD:-0}" = 0 ] && exit 1\necho 551\n' > "$TMP/pgrep"
printf '#!/bin/sh\necho "MEM"\necho "${STUB_FSEVENTSD_MEM:-4544K}"\n' > "$TMP/top"
chmod +x "$TMP/sysctl" "$TMP/pgrep" "$TMP/top"
mem_run() { run_script DEVHOST_COMPONENTS="check_memory" SYSCTL_BIN="$TMP/sysctl" PGREP_BIN="$TMP/pgrep" TOP_BIN="$TMP/top" "$@"; composite=$(/usr/bin/grep 'push/detail' "$TMP/curl.log"); }
mem_run STUB_SWAP_MB=100 STUB_FSEVENTSD=1
assert_contains "idle host, small fseventsd: up" "status=up" "$composite"
mem_run STUB_SWAP_MB=9300
assert_contains "28% swap, pressure normal: still up (WARN)" "status=up" "$composite"
assert_contains "28% swap: WARN text" "parked pages" "$composite"
mem_run STUB_SWAP_MB=30000
assert_contains "87% swap: down" "status=down" "$composite"
mem_run STUB_SWAP_MB=100 STUB_FSEVENTSD=1 STUB_FSEVENTSD_MEM=61G
assert_contains "fseventsd 61G: up (WARN), not a page" "status=up" "$composite"
assert_contains "fseventsd 61G: named with the fix" "fseventsd holds 61G" "$composite"
assert_contains "fseventsd 61G: killall, not kickstart" "sudo killall fseventsd" "$composite"
mem_run STUB_SWAP_MB=100 STUB_FSEVENTSD=1 STUB_FSEVENTSD_MEM=9G
assert_eq "fseventsd 9G: no note" 0 "$(printf '%s' "$composite" | /usr/bin/grep -c 'fseventsd holds')"

echo "factory monitor: a deploy restart gap does not page, a server that stays down does"
factory_run() { rm -f "$TMP/factory.calls"; run_script DEVHOST_COMPONENTS="check_obsidian" FACTORY_PROBE_PAUSE=0 \
  DEVHOST_DELIBERATE_RESTART_DIR="$TMP/restart-marks" "$@"; factory_push=$(/usr/bin/grep 'push/factory' "$TMP/curl.log"); }
mkdir -p "$TMP/restart-marks"
factory_run STUB_FACTORY_DOWN=3
assert_contains "gap shorter than the retries: up" "status=up" "$factory_push"
assert_eq "answered on the 3rd probe" 3 "$(cat "$TMP/factory.calls")"
factory_run STUB_FACTORY_DOWN=1
assert_contains "down with no mark: pages" "status=down" "$factory_push"
assert_contains "down names the tries" "3 tries" "$factory_push"
assert_eq "retried 3 times" 3 "$(cat "$TMP/factory.calls")"
date +%s > "$TMP/restart-marks/com.jkrumm.software-factory"
factory_run STUB_FACTORY_DOWN=1
assert_contains "fresh mark: restarting, up" "status=up" "$factory_push"
assert_contains "fresh mark: says restarting" "restarting" "$factory_push"
assert_eq "fresh mark: no retry wait" 1 "$(cat "$TMP/factory.calls")"
assert_eq "mark is read only, not consumed" 1 "$(wc -l < "$TMP/restart-marks/com.jkrumm.software-factory" | tr -d ' ')"
echo $(( $(date +%s) - 3600 )) > "$TMP/restart-marks/com.jkrumm.software-factory"
factory_run STUB_FACTORY_DOWN=1
assert_contains "stale mark: pages" "status=down" "$factory_push"
rm -f "$TMP/restart-marks/com.jkrumm.software-factory"

echo "factory watchdog: only a silent server with nothing to explain it is killed, once, with a backoff"
# The "server" is a sleeper of this test; every tool that finds and checks it is a stub.
printf '#!/bin/sh\necho "pid = 4242"\n' > "$TMP/w-launchctl"
printf '#!/bin/sh\ncat "%s/w-server.pid"\n' "$TMP" > "$TMP/w-pgrep"
printf '#!/bin/sh\necho "bun apps/server/src/main.ts"\n' > "$TMP/w-ps"
printf '#!/bin/sh\necho "p1"; echo "fcwd"; echo "n%s/factory-home/releases/abc"\n' "$TMP" > "$TMP/w-lsof"
cat > "$TMP/w-sysctl" <<'STUB'
#!/bin/sh
case "$*" in *hw.ncpu*) echo 8 ;; *vm.loadavg*) echo "{ ${STUB_LOAD:-1.5} 1.0 1.0 }" ;; *) exit 1 ;; esac
STUB
cat > "$TMP/factory-cli" <<STUB
#!/bin/sh
echo "\$*" >> "$TMP/factory-cli.log"
exit \${STUB_SIGNAL_RC:-0}
STUB
chmod +x "$TMP/w-launchctl" "$TMP/w-pgrep" "$TMP/w-ps" "$TMP/w-lsof" "$TMP/w-sysctl" "$TMP/factory-cli"
mkdir -p "$TMP/factory-home/data"
marks="$TMP/restart-marks/com.jkrumm.software-factory"
server_start() { sleep 300 & server=$!; echo "$server" >> "$TMP/sleeper.pids"; echo "$server" > "$TMP/w-server.pid"; }
server_alive() { kill -0 "$server" 2>/dev/null && [[ "$(/bin/ps -o stat= -p "$server")" != Z* ]]; }
w_reset() {
  [[ -z "${server:-}" ]] || { kill -KILL "$server" 2>/dev/null; wait "$server" 2>/dev/null; }
  rm -rf "$TMP/state/factory-"* "$marks" "$TMP/factory-cli.log" "$TMP/factory-home/data/deploy.lock"
  server_start
}
w_run() {
  factory_run LAUNCHCTL_BIN="$TMP/w-launchctl" PGREP_BIN="$TMP/w-pgrep" PS_BIN="$TMP/w-ps" LSOF_BIN="$TMP/w-lsof" \
    SYSCTL_BIN="$TMP/w-sysctl" DEVHOST_FACTORY_SILENT_MIN_SECS=0 "$@"
}
kills() { if [[ -f "$marks" ]]; then /usr/bin/grep -c ' kill$' "$marks"; else echo 0; fi; }
signals() { if [[ -f "$TMP/factory-cli.log" ]]; then /usr/bin/grep -c 'signal file' "$TMP/factory-cli.log"; else echo 0; fi; }
no_kill() { # $1 name, rest: env of both runs
  local name="$1"; shift
  w_run STUB_FACTORY_DOWN=1 "$@"; w_run STUB_FACTORY_DOWN=1 "$@"
  if server_alive && [[ "$(kills)" == 0 ]]; then ok "$name: no kill"; else bad "$name: no kill" "$(/usr/bin/grep watchdog "$TMP/out.log")"; fi
}

w_reset
w_run STUB_FACTORY_DOWN=1
server_alive && ok "one silent run: no kill" || bad "one silent run: no kill"
w_run STUB_FACTORY_DOWN=1
server_alive && bad "two silent runs: killed" "$(/usr/bin/grep watchdog "$TMP/out.log")" || ok "two silent runs: killed"
wait "$server" 2>/dev/null; assert_eq "by SIGKILL" 137 "$?"
assert_eq "one kill mark" 1 "$(kills)"
assert_contains "the log says it restarted" "factory watchdog: RESTARTED" "$(cat "$TMP/out.log")"
assert_eq "no signal while it is silent" 0 "$(signals)"
w_run STUB_SIGNAL_RC=1
assert_eq "answered: files the signal" 1 "$(signals)"
[[ -s "$TMP/state/factory-restart-unreported" ]] && ok "refused signal is kept" || bad "refused signal is kept"
rm -f "$TMP/factory-cli.log"
w_run
w_run
assert_eq "signal filed once" 1 "$(signals)"
assert_contains "with the title" "--repo software-factory --title The server did not answer and was restarted from outside" "$(cat "$TMP/factory-cli.log")"
assert_contains "from this repo" "--from agent:dotfiles" "$(cat "$TMP/factory-cli.log")"

w_reset; ln -s "$$" "$TMP/factory-home/data/deploy.lock"; no_kill "live deploy lock"
w_reset; ln -s "not-a-pid" "$TMP/factory-home/data/deploy.lock"; no_kill "unreadable deploy lock"
w_reset; date +%s > "$marks"; no_kill "fresh deliberate-restart mark"
w_reset; no_kill "load over the gate" STUB_LOAD=64.9 DEVHOST_FACTORY_LOAD_MAX=63
w_reset; no_kill "load over 8 per core" STUB_LOAD=65.0
w_reset; w_run STUB_FACTORY_ROUTES=',"ok":false'; w_run STUB_FACTORY_ROUTES=',"ok":false'
assert_contains "ok false is a down push" "status=down" "$factory_push"
server_alive && ok "an answer with ok false: no kill" || bad "an answer with ok false: no kill"
w_reset; echo "$(date +%s) 1" > "$TMP/state/factory-restarts"; no_kill "silence inside the backoff"
assert_contains "the log names the backoff" "backoff" "$(cat "$TMP/out.log")"
w_reset; echo "$(( $(date +%s) - 1000 )) 2" > "$TMP/state/factory-restarts"; no_kill "second restart waits 30 minutes"
w_reset; echo "$(( $(date +%s) - 7100 )) 9" > "$TMP/state/factory-restarts"; no_kill "the wait caps at 120 minutes, not under"
w_reset; echo "$(( $(date +%s) - 7300 )) 9" > "$TMP/state/factory-restarts"
w_run STUB_FACTORY_DOWN=1; w_run STUB_FACTORY_DOWN=1
server_alive && bad "past 120 minutes: killed" || ok "past 120 minutes: killed"
w_reset; w_run STUB_FACTORY_DOWN=1; echo 1 > "$TMP/w-server.pid.old"; server_old=$server; server_start
w_run STUB_FACTORY_DOWN=1
server_alive && ok "another pid between the runs: no kill" || bad "another pid between the runs: no kill"
kill -KILL "$server_old" 2>/dev/null; wait "$server_old" 2>/dev/null
w_reset; w_run STUB_FACTORY_DOWN=1 DEVHOST_FACTORY_SILENT_MIN_SECS=240; w_run STUB_FACTORY_DOWN=1 DEVHOST_FACTORY_SILENT_MIN_SECS=240
server_alive && ok "two runs seconds apart count once" || bad "two runs seconds apart count once"
w_reset; w_run STUB_FACTORY_DOWN=1 FACTORY_PUSH_URL_FILE="$TMP/none-url"; w_run STUB_FACTORY_DOWN=1 FACTORY_PUSH_URL_FILE="$TMP/none-url"
server_alive && bad "no push URL file: still recorded and killed" || ok "no push URL file: still recorded and killed"
w_reset; echo "$(date +%s) 3" > "$TMP/state/factory-restarts"; echo "$(( $(date +%s) - 3700 ))" > "$TMP/state/factory-answered-since"
w_run
[[ -f "$TMP/state/factory-restarts" ]] && bad "an hour answered resets the backoff" || ok "an hour answered resets the backoff"
kill -KILL "$server" 2>/dev/null; wait "$server" 2>/dev/null
rm -f "$marks" "$TMP/state/factory-"*

echo "factory monitor: slow routes push down, unknown or thin evidence does not"
factory_run FACTORY_ROUTE_SLOW_RUNS=1 STUB_FACTORY_ROUTES=',"routeP95Ms":3000,"routeSamples":25'
assert_contains "p95 3000 over 25 samples: down" "status=down" "$factory_push"
assert_contains "down names the p95" "p95 3000 ms" "$factory_push"
factory_run STUB_FACTORY_ROUTES=',"routeP95Ms":2000,"routeSamples":50'
assert_contains "p95 exactly at the line: up" "status=up" "$factory_push"
factory_run FACTORY_ROUTE_SLOW_RUNS=1 STUB_FACTORY_ROUTES=',"routeP95Ms":9000,"routeSamples":19'
assert_contains "slow but 19 samples: up" "status=up" "$factory_push"
factory_run FACTORY_ROUTE_SLOW_RUNS=1 STUB_FACTORY_ROUTES=',"routeP95Ms":3000,"routeSamples":20'
assert_contains "p95 over the line with exactly 20: down" "status=down" "$factory_push"
rm -f "$TMP/state/factory-routes-slow"
factory_run DEVHOST_FACTORY_SILENT_MIN_SECS=0 STUB_FACTORY_ROUTES=',"routeP95Ms":5000,"routeSamples":900'
assert_eq "a slow run with no streak file reads it without a message" 0 "$(/usr/bin/grep -c 'No such file' "$TMP/out.log")"
rm -f "$TMP/state/factory-routes-slow"

echo "factory monitor: slow routes page only after three runs in a row"
slow_run() { factory_run DEVHOST_FACTORY_SILENT_MIN_SECS=0 STUB_FACTORY_ROUTES=',"routeP95Ms":5000,"routeSamples":900'; }
slow_run
assert_contains "first slow run: up" "status=up" "$factory_push"
assert_contains "first slow run says how far from down" "run 1 of 3 before down" "$factory_push"
slow_run
assert_contains "second slow run: up" "status=up" "$factory_push"
slow_run
assert_contains "third slow run in a row: down" "status=down" "$factory_push"
assert_contains "down names the streak" "3 runs in a row" "$factory_push"
factory_run STUB_FACTORY_ROUTES=',"routeP95Ms":400,"routeSamples":80'
assert_contains "a fast run: up" "status=up" "$factory_push"
[[ -f "$TMP/state/factory-routes-slow" ]] && bad "a fast run ends the streak" || ok "a fast run ends the streak"
slow_run; slow_run
assert_contains "after a fast run the count starts over" "run 2 of 3" "$factory_push"
rm -f "$TMP/state/factory-routes-slow"
factory_run STUB_FACTORY_ROUTES=',"routeP95Ms":5000,"routeSamples":900'; factory_run STUB_FACTORY_ROUTES=',"routeP95Ms":5000,"routeSamples":900'
factory_run STUB_FACTORY_ROUTES=',"routeP95Ms":5000,"routeSamples":900'
assert_contains "runs seconds apart count once" "run 1 of 3" "$factory_push"
echo "1 $(( $(date +%s) - 1000 ))" > "$TMP/state/factory-routes-slow"
slow_run; slow_run
assert_contains "a streak older than 15 minutes starts over" "run 2 of 3" "$factory_push"
rm -f "$TMP/state/factory-routes-slow"
factory_run STUB_FACTORY_ROUTES=',"routeP95Ms":9000'
assert_contains "samples absent: unknown, up" "status=up" "$factory_push"
factory_run STUB_FACTORY_ROUTES=',"routeP95Ms":null,"routeSamples":0'
assert_contains "nulls: unknown, up" "status=up" "$factory_push"
factory_run STUB_FACTORY_ROUTES=',"routeP95Ms":400,"routeSamples":80'
assert_contains "fast routes: up" "status=up" "$factory_push"
factory_run
assert_contains "older server, no fields: up" "status=up" "$factory_push"

echo "liveness first: a hung slow component never delays or downgrades the liveness push (acceptance)"
# DEVHOST_LIVENESS names the dead-machine checks; the stub netstat makes sshd listen.
printf '#!/bin/sh\necho "tcp4  0  0  *.22  *.*  LISTEN"\n' > "$TMP/netstat-ok"
printf '#!/bin/sh\nexit 0\n' > "$TMP/netstat-dead"
chmod +x "$TMP/netstat-ok" "$TMP/netstat-dead"
# check_sshd calls /usr/sbin/netstat by absolute path, so the liveness stub is a function the test injects:
cat > "$TMP/liveness-lib.sh" <<'STUB'
liveness_stub_ok() { echo "stub alive"; }
liveness_stub_dead() { echo "stub dead"; return 1; }
liveness_stub_slow() { /bin/sleep 30; }
liveness_stub_err() { echo "stub alive"; echo "stub-stderr-line" >&2; }
STUB
run_script DEVHOST_LIVENESS="liveness_stub_ok" DEVHOST_TEST_LIB="$TMP/liveness-lib.sh" DEVHOST_COMPONENTS="check_obsidian check_agents_md_flag" \
  DEVHOST_COMPONENT_TIMEOUT=1 STUB_OBSIDIAN_HANG=1
first=$(/usr/bin/grep 'api/push/' "$TMP/curl.log" | /usr/bin/head -1)
assert_contains "the FIRST push is the liveness push" "push/composite?" "$(printf '%s?' "$first")"
assert_contains "liveness push is up" "status=up" "$first"
assert_contains "liveness msg" "stub alive" "$first"
mapfile_like=$(/usr/bin/grep 'push/composite' "$TMP/curl.log" | /usr/bin/tail -1)
assert_contains "second composite push carries the detail, still up" "check_obsidian timed out after 1s" "$mapfile_like"
assert_contains "second composite push is up" "status=up" "$mapfile_like"
assert_contains "detail monitor is the one that goes down" "status=down" "$(/usr/bin/grep 'push/detail' "$TMP/curl.log")"
assert_eq "no composite push is ever down" 0 "$(/usr/bin/grep 'push/composite' "$TMP/curl.log" | /usr/bin/grep -c 'status=down')"

echo "liveness: the push lands within 20 s while a slow component is still hanging"
# A component that outlives the whole run: the liveness push is already out before it starts.
rm -f "$TMP/liveness.ts"
t0=$(date +%s)
run_script DEVHOST_LIVENESS="liveness_stub_ok" DEVHOST_TEST_LIB="$TMP/liveness-lib.sh" DEVHOST_COMPONENTS="check_obsidian" \
  DEVHOST_COMPONENT_TIMEOUT=6 STUB_OBSIDIAN_HANG=1
tl=$(/usr/bin/head -1 "$TMP/liveness.ts" 2>/dev/null || echo 0)
(( tl > 0 && tl - t0 <= 3 )) && ok "liveness push landed $(( tl - t0 )) s after the start, the hang ran 6 s" || bad "liveness push timing" "first composite push at +$(( tl - t0 )) s"

echo "liveness: only a dead-machine check failing pushes down"
run_script DEVHOST_LIVENESS="liveness_stub_dead" DEVHOST_TEST_LIB="$TMP/liveness-lib.sh" DEVHOST_COMPONENTS="check_agents_md_flag"
first=$(/usr/bin/grep 'api/push/' "$TMP/curl.log" | /usr/bin/head -1)
assert_contains "dead machine: liveness push is down" "status=down" "$first"
assert_contains "dead machine: names the check" "stub dead" "$first"
assert_eq "dead machine: the detail push does not overwrite DOWN with up" 0 "$(/usr/bin/grep 'push/composite' "$TMP/curl.log" | /usr/bin/grep -c 'status=up')"
assert_eq "dead machine: exit 0 (delivered verdict)" 0 "$RC"
run_script DEVHOST_LIVENESS="liveness_stub_dead" DEVHOST_TEST_LIB="$TMP/liveness-lib.sh" DEVHOST_COMPONENTS="check_agents_md_flag" \
  DEVHOST_TRANSIENT_FAILS=3
assert_contains "below the streak: still up, degraded" "status=up" "$(/usr/bin/grep 'api/push/' "$TMP/curl.log" | /usr/bin/head -1)"
echo "liveness: a check that times out is slow, not dead (needs the long streak)"
rm -f "$TMP/state"/fail-*
run_script DEVHOST_LIVENESS="liveness_stub_slow" DEVHOST_TEST_LIB="$TMP/liveness-lib.sh" DEVHOST_COMPONENTS="check_agents_md_flag" \
  DEVHOST_LIVENESS_STEP_TIMEOUT=1
first=$(/usr/bin/grep 'api/push/' "$TMP/curl.log" | /usr/bin/head -1)
assert_contains "timeout under the long streak: up" "status=up" "$first"
assert_contains "timeout is named as slow" "timed out after 1s" "$first"
rm -f "$TMP/state"/fail-*
run_script DEVHOST_LIVENESS="liveness_stub_slow" DEVHOST_TEST_LIB="$TMP/liveness-lib.sh" DEVHOST_COMPONENTS="check_agents_md_flag" \
  DEVHOST_LIVENESS_STEP_TIMEOUT=1 DEVHOST_LIVENESS_TIMEOUT_STREAK=1
assert_contains "timeout past the long streak: down" "status=down" "$(/usr/bin/grep 'api/push/' "$TMP/curl.log" | /usr/bin/head -1)"
rm -f "$TMP/state"/fail-*

echo "liveness: the real tailnet / sshd / core checks grade without blocking"
run_script DEVHOST_LIVENESS="liveness_tailnet" DEVHOST_COMPONENTS="check_agents_md_flag"
assert_contains "tailscale stub /usr/bin/false: dead tailnet pushes down" "status=down" "$(/usr/bin/grep 'api/push/' "$TMP/curl.log" | /usr/bin/head -1)"
assert_contains "...and says why" "tailscaled not Running" "$(/usr/bin/grep 'api/push/' "$TMP/curl.log" | /usr/bin/head -1)"

echo "snapshot: one compact JSON line per run, appended, with the fields a hang needs"
rm -f "$TMP/snapshots.jsonl" "$TMP/vm"/*; : > "$TMP/vm/swapfile0"; : > "$TMP/vm/swapfile1"
run_script DEVHOST_SNAPSHOT_START_LIMIT=100 DEVHOST_COMPONENTS="check_obsidian" DEVHOST_TEST_UPTIME_S=7200
assert_eq "one line after one run" 1 "$(wc -l < "$TMP/snapshots.jsonl" | tr -d ' ')"
snap=$(/usr/bin/head -1 "$TMP/snapshots.jsonl")
shape=$(/usr/bin/jq -c '{ts: (.ts|test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$")), up_s, load: (.load|length), pressure: (.pressure|type), swap: (.swap_used_mb|type),
  swapfiles, free: (.free_pages|type), disk: (.disk_free_gb|type), procs: (.procs > 0), claude: (.claude|type), node: (.node|type), virt: (.virtualization|type),
  rss: (.top_rss|length), cpu: (.top_cpu|length), rss0: (.top_rss[0]|keys), cpu0: (.top_cpu[0]|keys)}' <<<"$snap")
assert_eq "line shape" '{"ts":true,"up_s":7200,"load":3,"pressure":"number","swap":"number","swapfiles":2,"free":"number","disk":"number","procs":true,"claude":"number","node":"number","virt":"number","rss":8,"cpu":8,"rss0":["cmd","pid","rss_mb"],"cpu0":["cmd","cpu","pid"]}' "$shape"
assert_eq "valid single-line JSON" 1 "$(printf '%s\n' "$snap" | /usr/bin/jq -c . | wc -l | tr -d ' ')"
run_script DEVHOST_SNAPSHOT_START_LIMIT=100 DEVHOST_COMPONENTS="check_obsidian"
assert_eq "second run appends" 2 "$(wc -l < "$TMP/snapshots.jsonl" | tr -d ' ')"
# Stub ps: counts by command name, ranking by rss and by cpu, a path with a space, a hung ps costs only its own fields.
cat > "$TMP/ps" <<'STUB'
#!/bin/sh
if [ "${STUB_PS_HANG:-0}" = 1 ]; then sleep 30; fi
cat <<'EOT'
  101  900000  1.5 /Users/x/.local/share/claude/versions/2.1.0/claude
  102  800000  9.5 /Users/x/.local/share/claude/versions/2.1.0/claude
  103  100000 80.0 /opt/homebrew/bin/node
  104  700000  0.0 /opt/homebrew/Cellar/colima/com.apple.Virtualization.VirtualMachine
  105  300000  3.0 /Applications/Some App.app/Contents/MacOS/Some App
  106  200000 40.0 /usr/sbin/fseventsd
EOT
STUB
chmod +x "$TMP/ps"
rm -f "$TMP/snapshots.jsonl"
run_script DEVHOST_SNAPSHOT_START_LIMIT=100 DEVHOST_COMPONENTS="check_obsidian" PS_BIN="$TMP/ps"
snap=$(/usr/bin/head -1 "$TMP/snapshots.jsonl")
assert_eq "counts by command" '{"procs":6,"claude":2,"node":1,"virt":1}' "$(/usr/bin/jq -c '{procs, claude, node, virt: .virtualization}' <<<"$snap")"
assert_eq "top by rss, command names only" '["claude","claude","com.apple.Virtualization.VirtualMachine","Some App"]' "$(/usr/bin/jq -c '[.top_rss[:4][] | .cmd]' <<<"$snap")"
assert_eq "top by cpu leads with node" "node" "$(/usr/bin/jq -r '.top_cpu[0].cmd' <<<"$snap")"
rm -f "$TMP/snapshots.jsonl"
run_script DEVHOST_SNAPSHOT_START_LIMIT=100 DEVHOST_COMPONENTS="check_obsidian" PS_BIN="$TMP/ps" STUB_PS_HANG=1 DEVHOST_SNAPSHOT_TOOL_TIMEOUT=1
assert_eq "a hung ps still yields a line, no process data" '{"procs":0,"rss":0}' "$(/usr/bin/jq -c '{procs, rss: (.top_rss|length)}' "$TMP/snapshots.jsonl")"
assert_eq "...and the heartbeat still exits 0" 0 "$RC"

echo "boot record: one line per boot with the five timestamps, written when the load settles"
cat > "$TMP/ps-boot" <<'STUB'
#!/bin/sh
case "$*" in
  *uid=*) printf '    1     0 05:54 /sbin/launchd\n  177 %s 05:10 /System/CoreServices/loginwindow.app/Contents/MacOS/loginwindow\n  101     0 05:50 /usr/libexec/logd\n  105     0 05:49 /System/Frameworks/fseventsd\n  500 %s 05:00 /usr/sbin/cfprefsd\n  600 %s 01:00 /Applications/Some App.app/Contents/MacOS/Some App\n' "$STUB_UID" "$STUB_UID" "$STUB_UID" ;;
  *) : ;;
esac
STUB
cat > "$TMP/sysctl-boot" <<'STUB'
#!/bin/sh
case "$*" in *loadavg*) echo "{ ${STUB_LOAD:-3.00} 2.00 1.00 }" ;; esac
STUB
chmod +x "$TMP/ps-boot" "$TMP/sysctl-boot"
touch "$TMP/sock-boot"
boot_env=(DEVHOST_BOOT_RECORD=1 PS_BIN="$TMP/ps-boot" SYSCTL_BIN="$TMP/sysctl-boot" STUB_UID="$(id -u)" HC_SOCKET="$TMP/sock-boot")
boot_lines() { /usr/bin/jq -c 'select(.boot)' "$TMP/snapshots.jsonl" 2>/dev/null | wc -l | tr -d ' '; }
rm -f "$TMP/snapshots.jsonl" "$TMP/state/boot-record"
run_script DEVHOST_SNAPSHOT_START_LIMIT=100 DEVHOST_COMPONENTS="check_obsidian" DEVHOST_TEST_UPTIME_S=400 STUB_LOAD=180.5 "${boot_env[@]}"
assert_eq "load 180 after boot: no record yet" 0 "$(boot_lines)"
assert_contains "...the first sighting is remembered, pending" "pending" "$(cat "$TMP/state/boot-record")"
run_script DEVHOST_SNAPSHOT_START_LIMIT=100 DEVHOST_COMPONENTS="check_obsidian" DEVHOST_TEST_UPTIME_S=400 STUB_LOAD=3.25 "${boot_env[@]}"
assert_eq "load under 20: one boot record" 1 "$(boot_lines)"
rec=$(/usr/bin/jq -c 'select(.boot) | .boot' "$TMP/snapshots.jsonl")
assert_eq "the two halves, measured separately" '{"b2u":50,"u2s":350}' "$(/usr/bin/jq -c '{b2u: .boot_to_userspace_s, u2s: .userspace_to_settled_s}' <<<"$rec")"
assert_eq "userspace is the earliest non-kernel, non-launchd process" "logd" "$(/usr/bin/jq -r '.userspace_proc' <<<"$rec")"
assert_eq "the session is the user's earliest process after loginwindow (a name with a space survives later rows)" "cfprefsd" "$(/usr/bin/jq -r '.session_proc' <<<"$rec")"
assert_eq "all five timestamps are ISO UTC" "5" "$(/usr/bin/jq -r '[.boot_at, .userspace_at, .session_at, .core_ready_at, .settled_at] | map(select(. != null and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$"))) | length' <<<"$rec")"
assert_eq "settled load and the bound before it" '{"load":3.25,"prev":true,"first":400}' "$(/usr/bin/jq -c '{load: .settled_load, prev: (.settled_prev_at != null), first: .first_seen_up_s}' <<<"$rec")"
run_script DEVHOST_SNAPSHOT_START_LIMIT=100 DEVHOST_COMPONENTS="check_obsidian" DEVHOST_TEST_UPTIME_S=400 STUB_LOAD=2 "${boot_env[@]}"
assert_eq "once per boot: a later run adds none" 1 "$(boot_lines)"
rm -f "$TMP/snapshots.jsonl" "$TMP/state/boot-record"
run_script DEVHOST_SNAPSHOT_START_LIMIT=100 DEVHOST_COMPONENTS="check_obsidian" DEVHOST_TEST_UPTIME_S=1000 STUB_LOAD=3 "${boot_env[@]}"
assert_eq "first sighting 1000 s after boot (a mid-uptime deploy): no record, nothing guessed" 0 "$(boot_lines)"
run_script DEVHOST_SNAPSHOT_START_LIMIT=100 DEVHOST_COMPONENTS="check_obsidian" DEVHOST_TEST_UPTIME_S=1000 STUB_LOAD=3 "${boot_env[@]}"
assert_eq "...and it is not retried" 0 "$(boot_lines)"
rm -f "$TMP/snapshots.jsonl" "$TMP/state/boot-record"
run_script DEVHOST_SNAPSHOT_START_LIMIT=100 DEVHOST_COMPONENTS="check_obsidian" DEVHOST_TEST_UPTIME_S=7200 STUB_LOAD=3 "${boot_env[@]}"
assert_eq "an old boot: no record and no state" "0 0" "$(boot_lines) $([[ -f "$TMP/state/boot-record" ]] && echo 1 || echo 0)"
echo "$(( $(date +%s) - 2750 )) 330 $(( $(date +%s) - 300 )) pending" > "$TMP/state/boot-record"
run_script DEVHOST_SNAPSHOT_START_LIMIT=100 DEVHOST_COMPONENTS="check_obsidian" DEVHOST_TEST_UPTIME_S=2750 STUB_LOAD=95 "${boot_env[@]}"
assert_eq "never settled by the end of the window: a record with settled_at null" '{"n":1,"settled":null,"b2u":2400}' "$(/usr/bin/jq -sc '[.[] | select(.boot)] | {n: length, settled: .[0].boot.settled_at, b2u: .[0].boot.boot_to_userspace_s}' "$TMP/snapshots.jsonl")"
rm -f "$TMP/snapshots.jsonl" "$TMP/state/boot-record"
run_script DEVHOST_SNAPSHOT_START_LIMIT=100 DEVHOST_COMPONENTS="check_obsidian" DEVHOST_TEST_UPTIME_S=400 STUB_LOAD=3 DEVHOST_BOOT_RECORD=0 "${boot_env[@]:1}"
assert_eq "DEVHOST_BOOT_RECORD=0: nothing written" 0 "$(boot_lines)"
rm -f "$TMP/snapshots.jsonl" "$TMP/state/boot-record"
run_script DEVHOST_SNAPSHOT_START_LIMIT=100 DEVHOST_COMPONENTS="check_obsidian" DEVHOST_TEST_UPTIME_S=400 STUB_LOAD=3 "${boot_env[@]}" PS_BIN="$TMP/none-ps"
assert_eq "no ps: still a record, the process fields null, heartbeat exit 0" '{"n":1,"us":null,"ss":null,"rc":0}' "$(/usr/bin/jq -sc '[.[] | select(.boot)] | {n: length, us: .[0].boot.userspace_at, ss: .[0].boot.session_at, rc: 0}' "$TMP/snapshots.jsonl" | /usr/bin/sed "s/\"rc\":0/\"rc\":$RC/")"
rm -f "$TMP/snapshots.jsonl" "$TMP/state/boot-record"

echo "snapshot log is bounded by log-rotate (the declared EXTRA entry)"
assert_contains "log-rotate names the file" "devhost-snapshots.jsonl" "$(/usr/bin/grep -c 'devhost-snapshots.jsonl' "$HERE/log-rotate.sh") $(/usr/bin/grep 'devhost-snapshots.jsonl' "$HERE/log-rotate.sh")"

echo "panic: the heartbeat message carries the headline, the reboot push goes out once per panic"
rm -f "$TMP/state/panic-notified"; rm -f "$TMP/diag"/*
printf '{"panicString":"decoy"}\n' > "$TMP/diag/.contents.panic"
panic="$TMP/diag/panic-base+socd-2026-11-13-190826.000.panic"
printf '%s\n%s\n' '{"bug_type":"210","os_version":"macOS"}' \
  '{"panicString":"panic(cpu 3 caller 0xfffffe0011223344): watchdog timeout: no checkins from watchdogd in 94 seconds (104645 total checkins)\nDebugger message: panic\nmore","build":"x"}' > "$panic"
run_script DEVHOST_COMPONENTS="check_kernel_panics" DEVHOST_TEST_UPTIME_S=120
detail=$(/usr/bin/grep 'push/detail' "$TMP/curl.log")
assert_contains "heartbeat: headline, not a count" "watchdog timeout: no checkins from watchdogd in 94 seconds (104645 total checkins)" "$detail"
assert_eq "heartbeat: no prefix noise, no second line" 0 "$(printf '%s' "$detail" | /usr/bin/grep -c 'caller 0x\|Debugger message')"
assert_contains "heartbeat: still a WARN, push is up" "status=up" "$detail"
ntfy=$(cat "$TMP/curl.log")
assert_eq "one ntfy push on the first run" 1 "$(printf '%s\n' "$ntfy" | /usr/bin/grep -c 'ntfy.invalid/alerts')"
assert_contains "push is high priority" "Priority: high" "$ntfy"
assert_contains "push names the panic" "Title: Mini panicked and rebooted" "$ntfy"
assert_contains "push carries the headline" "watchdog timeout: no checkins from watchdogd in 94 seconds" "$ntfy"
assert_contains "push carries the time to ready" "ready 120s after boot" "$ntfy"
assert_contains "push carries the boot time" "boot 20" "$ntfy"
assert_contains "state records the report" "${panic##*/}" "$(cat "$TMP/state/panic-notified")"
run_script DEVHOST_COMPONENTS="check_kernel_panics" DEVHOST_TEST_UPTIME_S=420
assert_eq "second run, same panic: no push" 0 "$(/usr/bin/grep -c 'ntfy.invalid' "$TMP/curl.log")"
cp "$panic" "$TMP/diag/panic-full-2026-11-13-190500.0003.panic"
touch -t "$(date -v+10S '+%Y%m%d%H%M.%S')" "$TMP/diag/panic-full-2026-11-13-190500.0003.panic"
run_script DEVHOST_COMPONENTS="check_kernel_panics" DEVHOST_TEST_UPTIME_S=420
assert_eq "a NEW report pushes again" 1 "$(/usr/bin/grep -c 'ntfy.invalid' "$TMP/curl.log")"
echo "panic: a failed push is retried, a report past the age window is never pushed"
rm -f "$TMP/state/panic-notified"
run_script DEVHOST_COMPONENTS="check_kernel_panics" DEVHOST_TEST_UPTIME_S=120 STUB_NTFY_FAIL=1
assert_eq "failed push: nothing stored" 0 "$([[ -f "$TMP/state/panic-notified" ]] && echo 1 || echo 0)"
assert_eq "failed push: heartbeat still exits 0" 0 "$RC"
run_script DEVHOST_COMPONENTS="check_kernel_panics" DEVHOST_TEST_UPTIME_S=120
assert_eq "next run retries and succeeds" 1 "$(/usr/bin/grep -c 'ntfy.invalid' "$TMP/curl.log")"
rm -f "$TMP/state/panic-notified"
touch -t "$(date -v-4d '+%Y%m%d%H%M.%S')" "$TMP/diag"/*
run_script DEVHOST_COMPONENTS="check_kernel_panics" DEVHOST_TEST_UPTIME_S=120
assert_eq "outside the age window: no push" 0 "$(/usr/bin/grep -c 'ntfy.invalid' "$TMP/curl.log")"
touch "$TMP/diag"/*
run_script DEVHOST_COMPONENTS="check_kernel_panics" DEVHOST_TEST_UPTIME_S=120 SECRETS_RUN_BIN="$TMP/none-secrets-run"
assert_eq "no ntfy token: no push, heartbeat unharmed" 0 "$(/usr/bin/grep -c 'ntfy.invalid' "$TMP/curl.log")"
rm -f "$TMP/diag"/* "$TMP/diag"/.contents.panic "$TMP/state/panic-notified"
run_script DEVHOST_COMPONENTS="check_kernel_panics" DEVHOST_TEST_UPTIME_S=120
assert_eq "no report: no push" 0 "$(/usr/bin/grep -c 'ntfy.invalid' "$TMP/curl.log")"
assert_contains "no report: says so" "no kernel panic on record" "$(/usr/bin/grep 'push/detail' "$TMP/curl.log")"

echo "recovery: the core component carries the measured line, a WARN (never a FAIL) and the snapshot counts"
mkdir -p "$TMP/config"
printf '#!/bin/sh\n[ -z "${STUB_SOCK_DOWN:-}" ]\n' > "$TMP/bin/nc"
printf '#!/bin/sh\nprintf "    0 /sbin/launchd\\n    1 /x/Herdr Core.app/Contents/MacOS/herdr-core --hc-launchd /tmp/ready\\n"\n' > "$TMP/ps-core"
printf '#!/bin/sh\nexit 0\n' > "$TMP/resp"
cat > "$TMP/hc" <<'STUB'
#!/bin/sh
echo "$*" >> "$HC_CALLED"
case "$1 $2" in
  "server status") echo '{"version":"0.1.18","uptime_ms":5000}'; exit 0 ;;
  "machine ls") echo '{"machines":[{"version":"0.1.18"}]}'; exit 0 ;;
esac
[ "$1" = connect ] || exit 1
cat > /dev/null
printf '{"jsonrpc":"2.0","id":1,"result":{"terminals":[{"address":"t1","state":"live","keep":true,"labels":{"jk.claude.session":"aaaaaaaa-1"},"foreground":{"argv":["/x/claude"]}},{"address":"t2","state":"live","keep":true,"labels":{"jk.claude.session":"aaaaaaaa-2"},"foreground":{"argv":["/bin/zsh","-l"]}},{"address":"t3","state":"live","keep":false,"labels":{},"foreground":{"argv":["/bin/zsh","-l"]}}]}}\n'
STUB
chmod +x "$TMP/bin/nc" "$TMP/ps-core" "$TMP/resp" "$TMP/hc"
core_env=(NC_BIN="$TMP/bin/nc" PS_BIN="$TMP/ps-core" HC_BIN="$TMP/hc" HC_RESPONSIBLE_BIN="$TMP/resp" HC_SOCKET="$TMP/sock" HC_CALLED="$TMP/hc-called"
  CORE_PEER_SSH_HOST= XDG_CONFIG_HOME="$TMP/config" RECOVERY_RESUME_LOG="$TMP/none-resume.log")
detail_line() { /usr/bin/grep 'push/detail' "$TMP/curl.log"; }
rm -f "$TMP/snapshots.jsonl" "$TMP/state/tailnet-up-at" "$TMP/hc-called"
run_script DEVHOST_COMPONENTS="check_core" DEVHOST_TEST_UPTIME_S=1500 "${core_env[@]}"
assert_contains "booted 25 min ago: the line is in the core detail" "recovery: 2 resumable, 1 running claude, 1 waiting, 0 skipped" "$(detail_line)"
assert_eq "tailnet stub down, no stamp: not a WARN" 0 "$(detail_line | /usr/bin/grep -c 'WARN: ')"
assert_eq "snapshot carries the counts" '{"resumable":2,"running":1,"waiting":1,"skipped":0,"sent":0}' "$(/usr/bin/jq -c 'select(.recovery) | .recovery' "$TMP/snapshots.jsonl")"
echo $(( $(date +%s) - 700 )) > "$TMP/state/tailnet-up-at"
run_script DEVHOST_COMPONENTS="check_core" DEVHOST_TEST_UPTIME_S=1500 "${core_env[@]}"
assert_contains "11 min after tailnet-up: WARN" "WARN: core 0.1.18, up 5s" "$(detail_line)"
assert_contains "...naming the shortfall" "WARN: fewer running than resumable" "$(detail_line)"
assert_eq "a WARN is no FAIL: exit 0" 0 "$RC"
assert_contains "a WARN keeps the monitor up" "status=up" "$(detail_line)"
rm -f "$TMP/hc-called"
run_script DEVHOST_COMPONENTS="check_core" DEVHOST_TEST_UPTIME_S=2800 "${core_env[@]}"
assert_eq "booted 46 min ago: no recovery line" 0 "$(detail_line | /usr/bin/grep -c 'recovery:')"
run_script DEVHOST_COMPONENTS="check_core" DEVHOST_TEST_UPTIME_S=1500 DEVHOST_RECOVERY=0 "${core_env[@]}"
assert_eq "DEVHOST_RECOVERY=0: no recovery line" 0 "$(detail_line | /usr/bin/grep -c 'recovery:')"
assert_eq "...and no terminal.list" 0 "$(/usr/bin/grep -c '^connect' "$TMP/hc-called")"
rm -f "$TMP/hc-called"
run_script DEVHOST_COMPONENTS="check_core" DEVHOST_TEST_UPTIME_S=1500 STUB_SOCK_DOWN=1 "${core_env[@]}"
assert_contains "no core: the core check FAILs as before" "FAIL: no core answers" "$(detail_line)"
assert_eq "...and no hc call, no recovery line" "0 0" "$([[ -e "$TMP/hc-called" ]] && echo 1 || echo 0) $(detail_line | /usr/bin/grep -c 'recovery:')"
rm -f "$TMP/state/tailnet-up-at" "$TMP/snapshots.jsonl"

echo "external volume: silent while attached=false, a WARN (never a FAIL or a DOWN) when attached and gone"
printf '{"name":"EXT","sentinel":".volume-gate","attached":false}\n' > "$TMP/ev-off.json"
printf '{"name":"EXT","sentinel":".volume-gate","attached":true}\n' > "$TMP/ev-on.json"
run_script DEVHOST_COMPONENTS="check_obsidian check_external_volume" VOLUME_GATE_CONFIG="$TMP/ev-off.json" VOLUME_GATE_DISKUTIL=/usr/bin/false
assert_eq "attached=false: the composite says nothing about the volume" 0 "$(/usr/bin/grep 'push/detail' "$TMP/curl.log" | /usr/bin/grep -c -i 'external volume')"
assert_contains "attached=false: the other component still reports" "obsidian cli ok" "$(/usr/bin/grep 'push/detail' "$TMP/curl.log")"
assert_eq "attached=false: no stray separator" 0 "$(/usr/bin/grep 'push/detail' "$TMP/curl.log" | /usr/bin/grep -c ';;\|; $')"
run_script DEVHOST_COMPONENTS="check_external_volume" VOLUME_GATE_CONFIG="$TMP/ev-on.json" VOLUME_GATE_DISKUTIL=/usr/bin/false
assert_contains "attached and absent: a WARN line" "WARN: external volume absent" "$(/usr/bin/grep 'push/detail' "$TMP/curl.log")"
assert_contains "attached and absent: the monitor stays up" "status=up" "$(/usr/bin/grep 'push/detail' "$TMP/curl.log")"
assert_eq "attached and absent: exit 0" 0 "$RC"
echo "every component silent: the composite is still pushed, with an empty summary"
run_script DEVHOST_COMPONENTS="check_external_volume" VOLUME_GATE_CONFIG="$TMP/ev-off.json" VOLUME_GATE_DISKUTIL=/usr/bin/false
assert_eq "silent components: exit 0" 0 "$RC"
assert_contains "silent components: the composite is pushed up" "status=up" "$(/usr/bin/grep 'push/detail' "$TMP/curl.log")"

echo "ext mirror: silent while attached=false, a FAIL (the detail monitor goes down) when a share has not synced clean for 36 h"
now=$(/bin/date +%s)
iso() { /bin/date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ; }
mkdir -p "$TMP/em"
printf '{"ssd":"%s","fuji":"%s","videos":"%s"}\n' "$(iso "$now")" "$(iso "$now")" "$(iso "$now")" > "$TMP/em/last-ok.json"
run_script DEVHOST_COMPONENTS="check_obsidian check_ext_mirror" VOLUME_GATE_CONFIG="$TMP/ev-off.json" EXT_MIRROR_STATE_DIR="$TMP/em"
assert_eq "attached=false: the composite says nothing about the mirror" 0 "$(/usr/bin/grep 'push/detail' "$TMP/curl.log" | /usr/bin/grep -c -i 'ext mirror')"
run_script DEVHOST_COMPONENTS="check_ext_mirror" VOLUME_GATE_CONFIG="$TMP/ev-on.json" EXT_MIRROR_STATE_DIR="$TMP/em"
assert_contains "fresh stamps: ok" "ext mirror ok" "$(/usr/bin/grep 'push/detail' "$TMP/curl.log")"
printf '{"ssd":"%s","fuji":"%s","videos":"%s"}\n' "$(iso "$now")" "$(iso $((now - 40 * 3600)))" "$(iso "$now")" > "$TMP/em/last-ok.json"
run_script DEVHOST_COMPONENTS="check_ext_mirror" VOLUME_GATE_CONFIG="$TMP/ev-on.json" EXT_MIRROR_STATE_DIR="$TMP/em"
assert_contains "one share 40 h old: a FAIL naming it" "FAIL: ext mirror stale (limit 36 h): fuji 40 h" "$(/usr/bin/grep 'push/detail' "$TMP/curl.log")"
assert_contains "...and the detail monitor is the one that goes down" "status=down" "$(/usr/bin/grep 'push/detail' "$TMP/curl.log")"
assert_eq "...and the liveness monitor is never down for it" 0 "$(/usr/bin/grep 'push/composite' "$TMP/curl.log" | /usr/bin/grep -c 'status=down')"

echo "colima probe: a name must resolve inside the default VM (seeded stale resolver)"
mkdir -p "$TMP/home"
printf '#!/bin/sh\ncat "%s/ondemand-line"\ncat "%s/ondemand-rc" | { read -r rc; exit "$rc"; }\n' "$TMP" "$TMP" > "$TMP/ondemand-stub"
ln -sfn "$TMP/public.sock" "$TMP/docker.sock"
echo "docker VM up, 0 container(s)" > "$TMP/ondemand-line"
echo 0 > "$TMP/ondemand-rc"
cat > "$TMP/colima-stub" <<STUB
#!/bin/sh
shift 4
case "\$1" in
  getent) ! /usr/bin/grep -q 192.168.5.1 "$TMP/guest-resolv.conf" ;;
  awk) /usr/bin/awk '\$1=="nameserver"{printf "%s ", \$2}' "$TMP/guest-resolv.conf" ;;
  sh) echo 192.168.5.2 ;;
esac
STUB
chmod +x "$TMP/ondemand-stub" "$TMP/colima-stub"
: > "$TMP/ondemand.plist"
printf '#!/bin/sh\nexit 0\n' > "$TMP/mounts-check-stub"
chmod +x "$TMP/mounts-check-stub"
colima_probe() {
  run_script DEVHOST_COMPONENTS="check_services" HOME="$TMP/home" DOCKER_ONDEMAND_PLIST="$TMP/ondemand.plist" \
    DOCKER_ONDEMAND="$TMP/ondemand-stub" DOCKER_SOCK="$TMP/docker.sock" DOCKER_PUBLIC_SOCK="$TMP/public.sock" \
    COLIMA_VM_DNS="$HERE/../colima/vm-dns.sh" COLIMA_BIN="$TMP/colima-stub" COLIMA_MOUNTS_CHECK="$TMP/mounts-check-stub"
}
printf 'nameserver 192.168.5.2\n' > "$TMP/guest-resolv.conf"
colima_probe
case "$(/usr/bin/grep 'push/detail' "$TMP/curl.log")" in *"no name resolves inside"*) bad "a resolving VM does not fail the probe" ;; *) ok "a resolving VM does not fail the probe" ;; esac
ln -sfn "$TMP/home/.colima/docker-front.sock" "$TMP/docker.sock"
colima_probe
case "$(/usr/bin/grep 'push/detail' "$TMP/curl.log")" in *"points at"*) bad "a link to the front socket passes the probe" ;; *) ok "a link to the front socket passes the probe" ;; esac
ln -sfn "$TMP/public.sock" "$TMP/docker.sock"
printf 'nameserver 192.168.5.1\n' > "$TMP/guest-resolv.conf"
colima_probe
detail=$(/usr/bin/grep 'push/detail' "$TMP/curl.log")
assert_contains "a seeded stale resolver fails the probe" "no name resolves inside the 'default' VM" "$detail"
assert_contains "the failure names the resolver in the file" "names '192.168.5.1'" "$detail"
assert_contains "the failure names the gateway" "default gateway is '192.168.5.2'" "$detail"

echo "check_services: a probe that reads stdin does not hide the services after it"
mkdir -p "$TMP/home/Library/LaunchAgents" "$TMP/home/SourceRoot/vps/scripts" "$TMP/sysd"
: > "$TMP/home/Library/LaunchAgents/com.jkrumm.kuma-door.plist"
: > "$TMP/home/Library/LaunchAgents/com.jkrumm.vps-pg-backup.plist"
printf '#!/bin/sh\nexit 0\n' > "$TMP/home/SourceRoot/vps/scripts/health-pg-dev.sh"
chmod +x "$TMP/home/SourceRoot/vps/scripts/health-pg-dev.sh"
# colima ssh reads its stdin, as the real one does: this wrapper eats the rest of check_services' list.
printf '#!/bin/sh\ncat >/dev/null\nexec "%s/colima-stub" "$@"\n' "$TMP" > "$TMP/colima-eat"
chmod +x "$TMP/colima-eat"
printf 'nameserver 192.168.5.2\n' > "$TMP/guest-resolv.conf"
run_script DEVHOST_COMPONENTS="check_services" HOME="$TMP/home" DOCKER_ONDEMAND_PLIST="$TMP/ondemand.plist" \
  DOCKER_ONDEMAND="$TMP/ondemand-stub" DOCKER_SOCK="$TMP/docker.sock" DOCKER_PUBLIC_SOCK="$TMP/public.sock" \
  COLIMA_VM_DNS="$HERE/../colima/vm-dns.sh" COLIMA_BIN="$TMP/colima-eat" COLIMA_MOUNTS_CHECK="$TMP/mounts-check-stub" \
  BREW_SERVICE_SYSTEM_DIR="$TMP/sysd" KUMA_DOOR_URL="http://kuma-door.stub"
detail=$(/usr/bin/grep 'push/detail' "$TMP/curl.log")
assert_contains "VM up: every service after colima is still checked" "services up (3, 3 not installed)" "$detail"

echo "check_research_chrome: skipped without its plist, up when DevTools answers, WARN (never DOWN) when it does not"
: > "$TMP/research-chrome.plist"
run_script DEVHOST_COMPONENTS="check_research_chrome" RESEARCH_CHROME_PLIST="$TMP/none-chrome.plist" STUB_CHROME_DOWN=1
detail=$(/usr/bin/grep 'push/detail' "$TMP/curl.log")
assert_contains "no plist: skipped, up" "status=up" "$detail"
assert_contains "no plist: says so" "research chrome not installed" "$detail"
run_script DEVHOST_COMPONENTS="check_research_chrome" RESEARCH_CHROME_PLIST="$TMP/research-chrome.plist"
detail=$(/usr/bin/grep 'push/detail' "$TMP/curl.log")
assert_contains "DevTools answers: up" "status=up" "$detail"
assert_contains "DevTools answers: named up" "research chrome up" "$detail"
run_script DEVHOST_COMPONENTS="check_research_chrome" RESEARCH_CHROME_PLIST="$TMP/research-chrome.plist" STUB_CHROME_DOWN=1
detail=$(/usr/bin/grep 'push/detail' "$TMP/curl.log")
assert_contains "DevTools refuses: still up, not DOWN" "status=up" "$detail"
assert_contains "DevTools refuses: WARN names the browser leg" "WARN: research chrome not answering" "$detail"

echo "the default component list only names functions the script or its libs define"
list=$(/usr/bin/awk '/^components="\$\{DEVHOST_COMPONENTS:-/{f=1} f{print} f&&/\}"$/{exit}' "$HERE/devhost-health-check.sh" | /usr/bin/sed -e 's/^components="${DEVHOST_COMPONENTS:-//' -e 's/}"$//' -e 's/\\$//')
[[ -n "$list" ]] && ok "default list found" || bad "default list found"
for name in $list; do
  if /usr/bin/grep -q "^${name}()" "$HERE/devhost-health-check.sh" "$HERE"/lib/*.sh; then ok "$name is defined"; else bad "$name is defined" "no ^${name}() in the script or lib/*.sh"; fi
done

echo
echo "colima probe: a VM whose mounts differ from the list fails the probe (the empty-bind-mount gap)"
printf 'nameserver 192.168.5.2\n' > "$TMP/guest-resolv.conf"
printf '#!/bin/sh\necho "colima VM mounts differ from colima/mounts.mini.txt: /x is not mounted"\nexit 1\n' > "$TMP/mounts-check-stub"
colima_probe
assert_contains "a mount the VM has not applied fails the probe" "colima VM mounts differ" "$(/usr/bin/grep 'push/detail' "$TMP/curl.log")"

echo "colima probe: a stopped VM is healthy, a failed start is not"
echo "docker VM stopped, 0 container(s)" > "$TMP/ondemand-line"
colima_probe
case "$(/usr/bin/grep 'push/detail' "$TMP/curl.log")" in *"colima VM mounts"*) bad "a stopped VM is not inspected" ;; *) ok "a stopped VM is not inspected" ;; esac
echo "docker VM failed to start (1 times): disk image is dirty" > "$TMP/ondemand-line"
echo 1 > "$TMP/ondemand-rc"
colima_probe
assert_contains "a failed start fails the probe" "docker VM failed to start" "$(/usr/bin/grep 'push/detail' "$TMP/curl.log")"

echo "registry: an OK or WARN verdict is replayed for an hour; a FAIL or an unfinished grade is checked again"
REG_RUNS="$TMP/registry.runs"
cat > "$TMP/registry-stub.ts" <<STUB
import { appendFileSync, readFileSync } from "node:fs";
appendFileSync("$TMP/registry.runs", "run\n");
process.stdout.write(readFileSync("$TMP/registry-out", "utf8"));
process.exit(Number(readFileSync("$TMP/registry-rc", "utf8").trim()));
STUB
regs() { if [[ -f "$REG_RUNS" ]]; then /usr/bin/wc -l < "$REG_RUNS" | /usr/bin/tr -d ' '; else echo 0; fi; }
reg_run() { # $1 the stub output, $2 its exit code
  printf '%s' "$1" > "$TMP/registry-out"; printf '%s' "$2" > "$TMP/registry-rc"
  run_script DEVHOST_COMPONENTS="check_obsidian check_registry" MINI_REGISTRY_TS="$TMP/registry-stub.ts"
  reg_detail=$(/usr/bin/grep 'push/detail' "$TMP/curl.log")
}
rm -f "$REG_RUNS" "$TMP/state/registry-verdict"
reg_run "" 0; reg_run "" 0
assert_eq "OK: a second heartbeat within the hour starts no registry process" 1 "$(regs)"
assert_contains "OK: the composite stays up" "status=up" "$reg_detail"
rm -f "$REG_RUNS" "$TMP/state/registry-verdict"
reg_run $'WARN over budget: x 60 MiB of 50\nregistry: 1 finding(s) over 40 services (make mini-ps)' 2; reg_run $'WARN over budget: y 61 MiB of 50\nregistry: 1 finding(s) over 40 services (make mini-ps)' 2
assert_eq "WARN: checked once, then repeated" 1 "$(regs)"
assert_contains "WARN: the stored finding is repeated" "over budget: x" "$reg_detail"
rm -f "$REG_RUNS" "$TMP/state/registry-verdict"
reg_run $'FAIL loaded job not in the registry: com.x\nregistry: 1 finding(s) over 40 services (make mini-ps)' 1; reg_run $'FAIL loaded job not in the registry: com.x\nregistry: 1 finding(s) over 40 services (make mini-ps)' 1
assert_eq "FAIL: never stored, the next heartbeat checks again" 2 "$(regs)"
assert_contains "FAIL: the composite is down" "status=down" "$reg_detail"
assert_eq "a FAIL with a finding summary: no verdict file" 0 "$([[ -f "$TMP/state/registry-verdict" ]] && echo 1 || echo 0)"
rm -f "$REG_RUNS" "$TMP/state/registry-verdict"
reg_run "registry: 0 finding(s) over 40 services, probes failed: launchctl list (what depends on them is not graded) (make mini-ps)" 2; reg_run "registry: 0 finding(s) over 40 services, probes failed: launchctl list (what depends on them is not graded) (make mini-ps)" 2
assert_eq "a named failed probe: never stored" 2 "$(regs)"
rm -f "$REG_RUNS" "$TMP/state/registry-verdict"
reg_run "registry: probes did not finish in 40 s, not graded" 2; reg_run "registry: probes did not finish in 40 s, not graded" 2
assert_eq "not graded: never stored" 2 "$(regs)"
rm -f "$REG_RUNS" "$TMP/state/registry-verdict"
reg_run "registry: the registry describes the Mac mini (secrets backend 'cache'); this machine reports 'unset'. Run it on the mini" 2; reg_run "registry: the registry describes the Mac mini (secrets backend 'cache'); this machine reports 'unset'. Run it on the mini" 2
assert_eq "a refusal (exit 2, no finding line): never stored" 2 "$(regs)"
rm -f "$REG_RUNS" "$TMP/state/registry-verdict"
echo "$(( $(date +%s) - 3700 )) 2 WARN over budget: x 60 MiB of 50" > "$TMP/state/registry-verdict"
reg_run "WARN over budget: y 61 MiB of 50" 2
assert_eq "a stored verdict older than an hour is checked again" 1 "$(regs)"
assert_contains "...and its new answer is reported" "over budget: y" "$reg_detail"
echo "run_bounded: a component's own stderr still reaches the log"
run_script DEVHOST_LIVENESS="liveness_stub_err" DEVHOST_TEST_LIB="$TMP/liveness-lib.sh" DEVHOST_COMPONENTS="check_obsidian"
assert_contains "a bounded run keeps its stderr on the log" "stub-stderr-line" "$(/bin/cat "$TMP/out.log")"

# tailnet keys: ts_status writes a status --json whose peers are the given 'OS|id|KeyExpiry' specs (no KeyExpiry: no key end).
ts_status() {
  local spec os pid ke body="" sep="" k=""
  for spec in "$@"; do
    IFS='|' read -r os pid ke <<<"$spec"
    k=""
    if [ -n "$ke" ]; then k=", \"KeyExpiry\": \"$ke\""; fi
    body="$body$sep\"nodekey:$pid\": {\"ID\": \"$pid\", \"OS\": \"$os\"$k}"
    sep=", "
  done
  printf '{"BackendState": "Running", "Self": {"OS": "macOS", "TailscaleIPs": ["100.64.0.1"]}, "Peer": {%s}}\n' "$body" > "$TMP/ts-status.json"
}
# future_iso <days>: an RFC 3339 UTC time that many days from now, with nanosecond digits as tailscale prints them.
future_iso() {
  /usr/bin/python3 -c 'import datetime, sys; print((datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(days=float(sys.argv[1]))).strftime("%Y-%m-%dT%H:%M:%S.123456789Z"))' "$1"
}
pushed_detail() { /usr/bin/grep 'push/detail' "$TMP/curl.log"; }
asks() { /usr/bin/wc -l < "$TMP/ask.log" | /usr/bin/tr -d ' '; }
tailnet_run() { run_script DEVHOST_COMPONENTS="check_tailnet_keys" TAILSCALE_BIN="$TMP/tailscale-stub" "$@"; }

echo "tailnet keys: a peer with 31 days left is silent and asks nothing"
rm -f "$TMP/state"/tailnet-key-*; : > "$TMP/ask.log"
ts_status "iOS|n-far|$(future_iso 31.5)"
tailnet_run
assert_contains "31 days: the detail push is up" "status=up" "$(pushed_detail)"
assert_eq "31 days: no WARN" 0 "$(pushed_detail | /usr/bin/grep -c WARN)"
assert_eq "31 days: no Errand" 0 "$(asks)"

echo "tailnet keys: 29 days is one WARN and one Errand; the next run raises no second one"
ts_status "iOS|n-soon|$(future_iso 29.5)"
tailnet_run
assert_contains "29 days: the WARN names the label and the days" "iOS 1 key ends in 29d" "$(pushed_detail)"
assert_contains "29 days: the detail push stays up" "status=up" "$(pushed_detail)"
assert_eq "29 days: one Errand" 1 "$(asks)"
assert_contains "29 days: the Errand is hands, no push, keyed per device and end date" "--need hands --no-push --key tailnet-key-" "$(/bin/cat "$TMP/ask.log")"
assert_contains "29 days: --expires is the days left" "--expires 29d" "$(/bin/cat "$TMP/ask.log")"
tailnet_run
assert_eq "next run: still one Errand" 1 "$(asks)"
assert_contains "next run: the WARN is repeated" "iOS 1 key ends in 29d" "$(pushed_detail)"

echo "tailnet keys: labels count each OS; a key renewed past the threshold is silent"
ts_status "iOS|n-far2|$(future_iso 45.5)" "iOS|n-third|$(future_iso 20.5)"
tailnet_run
assert_contains "the second iPhone is iOS 2" "iOS 2 key ends in 20d" "$(pushed_detail)"
assert_eq "the 45-day key is silent" 0 "$(pushed_detail | /usr/bin/grep -c 'iOS 1 key')"
assert_eq "only the 20-day key asks" 2 "$(asks)"

echo "tailnet keys: no key end is silent; an unreadable date says so and asks nothing"
ts_status "iOS|n-bad|not-a-date" "iOS|n-nokey|" "android|n-srv|"
tailnet_run
assert_contains "an unreadable date says so" "iOS 1 key expiry unreadable" "$(pushed_detail)"
assert_eq "no key end: no android line" 0 "$(pushed_detail | /usr/bin/grep -cE 'android|iOS 2')"
assert_eq "unreadable asks nothing" 2 "$(asks)"

echo "tailnet keys: a hung ask-human fails only its own line, pushes first, and is tried again after an hour"
rm -f "$TMP/state"/tailnet-key-*; : > "$TMP/ask.log"
ts_status "iOS|n-hang|$(future_iso 20.5)"
tailnet_run STUB_ASK_HANG=1 DEVHOST_TAILNET_KEY_ASK_TIMEOUT=1
assert_contains "a hung ask: the WARN stays and the Errand is named as not raised" "renewal Errand not raised" "$(pushed_detail)"
assert_contains "a hung ask: the detail push is up" "status=up" "$(pushed_detail)"
(( ELAPSED < 20 )) && ok "a hung ask is bounded (${ELAPSED}s)" || bad "a hung ask is bounded" "took ${ELAPSED}s"
live=$(/usr/bin/grep -n 'push/composite' "$TMP/curl.log" | /usr/bin/head -1 | /usr/bin/cut -d: -f1)
askl=$(/usr/bin/grep -n 'ask-human called' "$TMP/curl.log" | /usr/bin/head -1 | /usr/bin/cut -d: -f1)
(( live < askl )) && ok "the liveness push goes before the ask" || bad "the liveness push goes before the ask" "push line $live, ask line $askl"
assert_eq "one attempt" 1 "$(asks)"
tailnet_run STUB_ASK_HANG=1 DEVHOST_TAILNET_KEY_ASK_TIMEOUT=1
assert_eq "a failed ask is not tried again within the hour" 1 "$(asks)"
for m in "$TMP/state"/tailnet-key-ask-failed-*; do
  /usr/bin/python3 -c 'import os, sys, time; t = time.time() - 7200; os.utime(sys.argv[1], (t, t))' "$m"
done
tailnet_run
assert_eq "after an hour it is tried again" 2 "$(asks)"
assert_contains "...and the Errand is raised" "renewal Errand raised" "$(pushed_detail)"
tailnet_run
assert_eq "a raised Errand is not raised again" 2 "$(asks)"

echo "tailnet keys: one hung ask ends the asks of that run, so the component stays inside its bound"
rm -f "${TMP}/state"/tailnet-key-*; : > "${TMP}/ask.log"
ts_status "iOS|n-h1|$(future_iso 20.5)" "iOS|n-h2|$(future_iso 21.5)"
tailnet_run STUB_ASK_HANG=1 DEVHOST_TAILNET_KEY_ASK_TIMEOUT=1
assert_eq "two hung peers: one ask attempted" 1 "$(asks)"
assert_contains "two hung peers: the second waits for the next run" "waits for the next run" "$(pushed_detail)"
assert_contains "two hung peers: the detail push is up" "status=up" "$(pushed_detail)"
tailnet_run
assert_eq "next run: the waiting peer is asked, the failed one is not" 2 "$(asks)"

echo "tailnet keys: a peer whose Errand is already raised is not reported as waiting"
rm -f "${TMP}/state"/tailnet-key-*; : > "${TMP}/ask.log"
ts_status "iOS|n-h2|$(future_iso 21.5)"
tailnet_run
assert_eq "the second peer is raised first" 1 "$(asks)"
ts_status "iOS|n-h1|$(future_iso 20.5)" "iOS|n-h2|$(future_iso 21.5)"
tailnet_run STUB_ASK_HANG=1 DEVHOST_TAILNET_KEY_ASK_TIMEOUT=1
assert_eq "the hung peer is asked, the raised one is not asked again" 2 "$(asks)"
assert_eq "the raised Errand is not reported as waiting" 0 "$(pushed_detail | /usr/bin/grep -c 'waits for the next run')"

echo "passed: $pass, failed: $fail"
(( fail == 0 ))
