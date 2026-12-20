#!/usr/bin/env bash
# oc-lead.test.sh — hermetic harness for scripts/oc-lead.
#
# HOME, XDG_* and PATH are scratch; `opencode` is a stub that records its argv and the environment oc-lead handed
# it, then exits. Never starts a real OpenCode and never reaches the gateway.
#
# Usage: scripts/oc-lead.test.sh   (exit 0 = all pass)

set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LEAD="$HERE/oc-lead"
TIERS="$HERE/../config/opencode/lead-tiers.json"
OPENCODE_JSON="$HERE/../config/opencode/opencode.json"

pass=0
fail=0
ok()   { printf '  \033[32mok\033[0m   %s\n' "$1"; pass=$((pass + 1)); }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$1"; [[ -n "${2:-}" ]] && printf '         %s\n' "$2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1" "expected [$2] got [$3]"; fi; }
assert_contains() { case "$3" in *"$2"*) ok "$1" ;; *) bad "$1" "[$3] does not contain [$2]" ;; esac; }
assert_not_contains() { case "$3" in *"$2"*) bad "$1" "[$3] contains [$2]" ;; *) ok "$1" ;; esac; }

command -v jq >/dev/null || { echo "✗ jq not found"; exit 2; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/oc-lead-test.XXXXXX")" || exit 2
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/home/.agent-workflows/data" "$TMP/home/.config/secrets" "$TMP/work" "$TMP/plug1" "$TMP/plug2"
TOKEN="tok-secret-4257"
printf 'other=nope\noc=%s\n' "$TOKEN" >"$TMP/home/.agent-workflows/data/door-tokens"
printf 'cache' >"$TMP/home/.config/secrets/backend"

cat >"$TMP/bin/opencode" <<'EOF'
#!/usr/bin/env bash
: >"$STUB_OUT.argv"
for a in "$@"; do printf '%s\n' "$a" >>"$STUB_OUT.argv"; done
{
  echo "IU_KEY_IS_TOKEN=$([[ ${IU_KEY-} == "$STUB_TOKEN" ]] && echo yes || echo no)"
  echo "IU_ANTHROPIC_BASE=${IU_ANTHROPIC_BASE-}"
  echo "IU_OPENAI_BASE=${IU_OPENAI_BASE-}"
  echo "OTEL_RESOURCE_ATTRIBUTES=${OTEL_RESOURCE_ATTRIBUTES-}"
  echo "OPENCODE_DB=${OPENCODE_DB-}"
  echo "FACTORY_SESSION=${FACTORY_SESSION-}"
  echo "PWD=$PWD"
  echo "OPENCODE_DISABLE_PROJECT_CONFIG=${OPENCODE_DISABLE_PROJECT_CONFIG-}"
} >"$STUB_OUT.env"
printf '%s' "${OPENCODE_CONFIG_CONTENT-}" >"$STUB_OUT.config"
echo start >>"$STUB_OUT.starts"
# STUB_FAIL=<session id>: the first start (STUB_ALWAYS: every start) logs that session's ModelUnavailableError, as the
# build does, and then sits there with a server child, like an idle TUI.
if [[ -n "${STUB_FAIL-}" && ( -n "${STUB_ALWAYS-}" || $(grep -c . "$STUB_OUT.starts") -eq 1 ) ]]; then
  mkdir -p "$XDG_DATA_HOME/opencode/log"
  printf 'poisoned' >"$OPENCODE_DB"
  printf 'level=ERROR message="Failed to drain Session" cause="SessionRunnerModel.ModelUnavailableError: Model unavailable: opencode/big-pickle" role=server sessionID=%s\n' \
    "$STUB_FAIL" >>"$XDG_DATA_HOME/opencode/log/opencode.log"
  [[ -z "${STUB_ALWAYS-}" || $(grep -c . "$STUB_OUT.starts") -eq 1 ]] || exit 0
  sleep "${STUB_IDLE:-20}" &
  echo "$! $$" >"$STUB_OUT.pids"
  wait
  exit 0
fi
[[ -z "${STUB_IDLE-}" ]] || sleep "$STUB_IDLE"
exit "${STUB_EXIT:-0}"
EOF
chmod +x "$TMP/bin/opencode"

run() { # run oc-lead hermetically; stdout+stderr in $out, exit code in $rc
  out=$(cd "$TMP/work" && env -i PATH="$TMP/bin:/usr/bin:/bin:/opt/homebrew/bin" HOME="$TMP/home" XDG_DATA_HOME="$TMP/data" \
    XDG_CONFIG_HOME="$TMP/home/.config" STUB_OUT="$TMP/out" STUB_TOKEN="$TOKEN" "$@" 2>&1)
  rc=$?
}
argv() { cat "$TMP/out.argv"; }
cfg() { jq -r "$1" "$TMP/out.config"; }
cfgc() { jq -c "$1" "$TMP/out.config"; }

echo "usage errors"
run "$LEAD" --tier nope --effort high --session s x
assert_eq "unknown tier exits 64" 64 "$rc"
assert_contains "unknown tier names open" open "$out"
run "$LEAD" --tier open --effort bogus --session ses_a x
assert_eq "unknown effort exits 64" 64 "$rc"
assert_contains "unknown effort names the words" "max" "$out"
run "$LEAD" --tier open --effort high --session s x
assert_eq "session id without ses prefix exits 64" 64 "$rc"
run "$LEAD" --tier open --effort high --session ses_a
assert_eq "no prompt exits 64" 64 "$rc"
run "$LEAD" --tier open --effort high x
assert_eq "no session exits 64" 64 "$rc"
run "$LEAD" --tier open --effort high --session ses_a --bogus x
assert_eq "unknown flag exits 64" 64 "$rc"

echo "start line"
rm -f "$TMP"/out.*
run env FACTORY_SESSION=probe "$LEAD" --tier open --effort max --session ses_probe1 "Say hi -- now"
assert_eq "exec succeeds" 0 "$rc"
assert_eq "argv is the fixed line" $'--standalone\n--auto\n--session\nses_probe1\n--prompt\nSay hi -- now' "$(argv)"
assert_not_contains "no token on argv" "$TOKEN" "$(argv)"
env_dump=$(cat "$TMP/out.env")
assert_contains "IU_KEY is the door token" "IU_KEY_IS_TOKEN=yes" "$env_dump"
assert_contains "anthropic base is the local gateway" "IU_ANTHROPIC_BASE=http://127.0.0.1:7794/anthropic" "$env_dump"
assert_contains "openai base derived" "IU_OPENAI_BASE=http://127.0.0.1:7794/openai/v1" "$env_dump"
assert_contains "telemetry attributes name the host" "host.name=mini" "$env_dump"
assert_contains "database is per session, named by its id" "OPENCODE_DB=$TMP/data/opencode/lead/ses_probe1.db" "$env_dump"
assert_contains "session environment is kept" "FACTORY_SESSION=probe" "$env_dump"
assert_not_contains "token not in the config" "$TOKEN" "$(cat "$TMP/out.config")"
assert_contains "project discovery is off" "OPENCODE_DISABLE_PROJECT_CONFIG=1" "$env_dump"
assert_eq "the data directory is private" 700 "$(stat -f %Lp "$TMP/data/opencode/lead" 2>/dev/null || stat -c %a "$TMP/data/opencode/lead")"

echo "config content"
assert_eq "model from the tier" "$(jq -r .open.model "$TIERS")" "$(cfg .model)"
OPEN=$(jq -r .open.model "$TIERS"); OP=${OPEN%%/*}; OM=${OPEN#*/}
eff() { cfg ".providers[\"$OP\"].models[\"$OM\"].settings.reasoningEffort"; }
assert_eq "effort word max" "$(jq -r .open.efforts.max "$TIERS")" "$(eff)"
assert_eq "the opencode provider is disabled" '["opencode"]' "$(cfgc .disabled_providers)"
assert_eq "session header" probe "$(cfg '.providers.iu.headers["x-agw-session"]')"
assert_eq "project header is the directory without a repo" work "$(cfg '.providers.iu.headers["x-agw-project"]')"
assert_eq "the other iu providers carry the headers" probe "$(cfg '.providers["iu-responses"].headers["x-agw-session"]')"
REAL_WT="$(cd "$TMP/work" && pwd -P)"
assert_eq "instructions name the worktree's AGENTS.md" "$REAL_WT/AGENTS.md" "$(cfg '.instructions[0]')"
assert_eq "instructions name the worktree's rules" "$REAL_WT/.claude/rules/*.md" "$(cfg '.instructions[1]')"
assert_eq "skills are the worktree's .claude/skills" "$REAL_WT/.claude/skills" "$(cfg '.skills.paths[0]')"
assert_eq "no plugins by default" '[]' "$(cfgc .plugins)"
run env FACTORY_SESSION=probe "$LEAD" --tier open --effort high --session ses_probe2 p
assert_eq "effort word high" "$(jq -r .open.efforts.high "$TIERS")" "$(eff)"
run "$LEAD" --tier open --effort none --session ses_probe3 p
assert_eq "no FACTORY_SESSION: no session header" null "$(cfg '.providers.iu.headers["x-agw-session"]')"
assert_eq "effort word none" "$(jq -r .open.efforts.none "$TIERS")" "$(eff)"

echo "repo header from a worktree"
git init -q "$TMP/some-repo" && git -C "$TMP/some-repo" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
git -C "$TMP/some-repo" worktree add -q "$TMP/some-repo-wt" -b wt >/dev/null 2>&1
out=$(cd "$TMP/some-repo-wt" && env -i PATH="$TMP/bin:/usr/bin:/bin:/opt/homebrew/bin" HOME="$TMP/home" STUB_OUT="$TMP/out" STUB_TOKEN="$TOKEN" "$LEAD" --tier open --effort high --session ses_wt p 2>&1)
assert_eq "worktree names its repo" some-repo "$(cfg '.providers.iu.headers["x-agw-project"]')"

echo "root from a subdirectory"
git init -q "$TMP/deep-repo" && git -C "$TMP/deep-repo" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
mkdir -p "$TMP/deep-repo/scripts"
(cd "$TMP/deep-repo/scripts" && env -i PATH="$TMP/bin:/usr/bin:/bin:/opt/homebrew/bin" HOME="$TMP/home" STUB_OUT="$TMP/out" STUB_TOKEN="$TOKEN" "$LEAD" --tier open --effort high --session ses_deep p >/dev/null 2>&1)
assert_eq "instructions name the repo root, not the directory" "$(cd "$TMP/deep-repo" && pwd -P)/AGENTS.md" "$(cfg '.instructions[0]')"
assert_eq "skills name the repo root too" "$(cd "$TMP/deep-repo" && pwd -P)/.claude/skills" "$(cfg '.skills.paths[0]')"

echo "a start on an unavailable model"
starts() { grep -c . "$TMP/out.starts"; }
lead() { run env "$@" "$LEAD" --tier open --effort high --session "$SES" p; }
DB="$TMP/data/opencode/lead"
SES=ses_slow
rm -f "$TMP"/out.*
lead STUB_FAIL=$SES FACTORY_SESSION=probe
assert_eq "it recovers and exits with the second start's code" 0 "$rc"
assert_eq "the second start is made exactly once" 2 "$(starts)"
assert_contains "the launcher names the error" "ModelUnavailableError at the start of $SES" "$out"
assert_contains "the retry keeps the session environment" "FACTORY_SESSION=probe" "$(cat "$TMP/out.env")"
assert_contains "the retry uses the same database path" "OPENCODE_DB=$DB/$SES.db" "$(cat "$TMP/out.env")"
assert_eq "the failed database is set aside" poisoned "$(cat "$DB/$SES.db.failed" 2>/dev/null)"
assert_eq "the retry starts without it" no "$([[ -e "$DB/$SES.db" ]] && echo yes || echo no)"
read -r server tui <"$TMP/out.pids"
assert_eq "the first TUI and its server are gone" no "$(kill -0 "$server" 2>/dev/null || kill -0 "$tui" 2>/dev/null && echo yes || echo no)"

SES=ses_twice
rm -f "$TMP"/out.*
lead STUB_FAIL=$SES STUB_ALWAYS=1
assert_eq "a retry that fails too is not retried" 2 "$(starts)"

SES=ses_resumed
rm -f "$TMP"/out.*
printf 'history' >"$DB/$SES.db"
lead STUB_FAIL=$SES STUB_IDLE=2
assert_eq "a resumed session is never restarted" 1 "$(starts)"
assert_eq "and its database is never set aside" no "$([[ -e "$DB/$SES.db.failed" ]] && echo yes || echo no)"

SES=ses_mine
rm -f "$TMP"/out.*
lead STUB_FAIL=ses_mine2 STUB_IDLE=2
assert_eq "another session's error restarts nothing" 1 "$(starts)"

SES=ses_old
rm -f "$TMP"/out.*
printf 'level=ERROR cause="ModelUnavailableError" sessionID=%s\n' "$SES" >>"$TMP/data/opencode/log/opencode.log"
lead STUB_IDLE=2 STUB_EXIT=3
assert_eq "an old error line in the log restarts nothing" 1 "$(starts)"
assert_eq "the lead's exit code is passed on" 3 "$rc"

# The first attempt's parent shell hands its own environment to the inner shell it starts, so a stub bash sees it.
cat >"$TMP/bin/bash" <<'EOF'
#!/bin/bash
[[ ${1-} != -c ]] || echo "${FACTORY_SESSION-unset}" >"$STUB_OUT.parent"
exec /bin/bash "$@"
EOF
chmod +x "$TMP/bin/bash"
SES=ses_parent
rm -f "$TMP"/out.*
lead FACTORY_SESSION=probe
assert_eq "the parent of a first attempt carries no FACTORY_SESSION" unset "$(cat "$TMP/out.parent")"
assert_contains "while OpenCode does" "FACTORY_SESSION=probe" "$(cat "$TMP/out.env")"
rm "$TMP/bin/bash"

echo "plugins"
run env OC_LEAD_PLUGINS="$TMP/plug1:$TMP/plug2" "$LEAD" --tier open --effort high --session ses_pl p
assert_eq "each directory is a plugin" "[\"$TMP/plug1\",\"$TMP/plug2\"]" "$(cfgc .plugins)"
run env OC_LEAD_PLUGINS="$TMP/missing" "$LEAD" --tier open --effort high --session ses_pl p
assert_eq "a missing plugin directory exits 66" 66 "$rc"

echo "no door token"
rm "$TMP/home/.agent-workflows/data/door-tokens"
run "$LEAD" --tier open --effort high --session ses_nt p
assert_eq "no token exits 69" 69 "$rc"
assert_not_contains "message carries no secret" "$TOKEN" "$out"

echo "tier map"
for word in $(jq -r 'del(._) | keys[]' "$TIERS"); do
  model=$(jq -r --arg w "$word" '.[$w].model' "$TIERS")
  assert_eq "tier $word: its model is a row of opencode.json" true \
    "$(jq --arg p "${model%%/*}" --arg m "${model#*/}" '.providers[$p].models | has($m)' "$OPENCODE_JSON")"
done

echo
echo "passed $pass, failed $fail"
((fail == 0))
