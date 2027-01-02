#!/usr/bin/env bash
# github-config.test — hermetic regression suite for scripts/github-config.sh.
#
# `gh` is a stub that records every call (and the request body) and answers from
# scratch fixtures; the stub runs the script's own --jq filters through real jq,
# so those filters are exercised too. The script runs from a SANDBOX COPY with a
# fixture config/ (pr-required list) plus the REAL ruleset JSON,
# so the payload-shape assertions guard config/github-ruleset-{full,lite}.json.
# Nothing touches GitHub, 1Password or the network.
#
# Asserted: the denylist / collaborator / solo tier decision and its precedence,
# the dry-run preview mutates nothing, private repos get no ruleset, FULL vs LITE
# payload shape ($comment stripped, PR rule only on FULL, bypass kept), create
# (POST) vs update-in-place (PUT) of the one ruleset name, the merge-settings
# PATCH, secret scanning and the workflow token (written on a difference only,
# never for a skipped repo or a dry run), and the Done summary counting failures.
#
# Tighten-only mode (always on under FACTORY_SESSION; Issue 1886): a repo joining the
# PR-required list or a missing ruleset is applied, an equal ruleset is not written,
# and every loosening (repo leaves the list, approvals lowered, rule or ref dropped,
# enforcement lowered, bypass actor added) or unreadable state is skipped with exit 3
# and a message naming the Errand, writing nothing for that repo.
#
# Findings mode (--findings): nothing when all match, one FACTORY-FINDING line naming
# every differing repo, no write call, and an unreadable repo is no difference.
set -u
# This suite may itself run in a factory session; the plain-mode tests need it off.
unset FACTORY_SESSION TIGHTEN_ONLY

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$HERE/github-config.sh"
CONF="$HERE/../config"
[ -f "$SRC" ] || { echo "✗ $SRC not found"; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "✗ jq required"; exit 1; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/github-config-test.XXXXXX") || exit 1
trap 'rm -rf "$TMP"' EXIT

fails=0
ok()  { echo "  ✓ $1"; }
bad() { echo "  ✗ $1"; fails=$((fails + 1)); }
assert_eq() {
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — got '$2', want '$3'"; fi
}
assert_contains() {
  if [[ "$2" == *"$3"* ]]; then ok "$1"; else bad "$1 — missing '$3' in: $2"; fi
}
assert_not_contains() {
  if [[ "$2" != *"$3"* ]]; then ok "$1"; else bad "$1 — unexpected '$3' in: $2"; fi
}

ST="$TMP/st"; BIN="$TMP/bin"; SB="$TMP/sandbox"
export ST
mkdir -p "$BIN" "$SB/scripts" "$SB/config"
ln -s "$(command -v jq)" "$BIN/jq"
cp "$SRC" "$SB/scripts/github-config.sh"
cp "$CONF/github-ruleset-full.json" "$CONF/github-ruleset-lite.json" "$SB/config/"
printf '{"repos":["basalt-ui","rollhook","squashy"],"mergeMethod":{"squashy":"squash","odd":"merge"},"directToMain":["solo"]}\n' > "$SB/config/pr-required-repos.json"

cat > "$BIN/gh" <<'EOF'
#!/bin/sh
echo "gh $*" >> "$ST/gh.log"
filter=""; prev=""; method=GET
for a in "$@"; do
  [ "$prev" = --jq ] && filter=$a
  [ "$prev" = -X ] && method=$a
  prev=$a
done
if [ "$1 $2" = "auth status" ]; then [ -f "$ST/auth_fail" ] && exit 1; exit 0; fi
if [ "$1 $2" = "repo list" ]; then jq -r "$filter" < "$ST/repos.json"; exit 0; fi
[ "$1" = api ] || exit 0
path=$2
repo=$(echo "$path" | cut -d/ -f3)
case "$method:$path" in
  GET:*/collaborators)
    [ -f "$ST/collab_fail" ] && exit 1
    f="$ST/collab/$repo"; [ -f "$f" ] || f="$ST/empty.json"
    jq -r "$filter" < "$f" ;;
  GET:*/rulesets)
    [ -f "$ST/list_fail_$repo" ] && exit 1
    f="$ST/rulesets/$repo"; [ -f "$f" ] || f="$ST/empty.json"
    jq -r "$filter" < "$f" ;;
  GET:*/rulesets/*)
    f="$ST/detail/$repo"; [ -f "$f" ] || exit 1
    cat "$f" ;;
  GET:*/actions/permissions/workflow)
    [ -f "$ST/read_fail_token_$repo" ] && exit 1
    f="$ST/token/$repo"; [ -f "$f" ] || f="$ST/token.default"
    jq -r "$filter" < "$f" ;;
  GET:repos/*/*)
    [ -f "$ST/read_fail_scan_$repo" ] && exit 1
    f="$ST/repo/$repo"; [ -f "$f" ] || f="$ST/repo.default"
    jq -r "$filter" < "$f" ;;
  *)
    kind=patch
    case "$path:$*" in
      */rulesets*) kind=ruleset ;;
      */actions/permissions/workflow:*) kind=token ;;
      *"--input -"*) kind=scan ;;
    esac
    [ "$kind" = patch ] || cat > "$ST/body.$method.$repo"
    [ "$kind" = scan ] && path="$path#security"
    echo "$method $path" >> "$ST/writes.log"
    [ -f "$ST/fail_${kind}_$repo" ] && exit 1
    exit 0 ;;
esac
EOF
chmod +x "$BIN/gh"
export PATH="$BIN:/usr/bin:/bin:/usr/sbin:/sbin"
export HOME="$TMP/home"; mkdir -p "$HOME"

reset() {
  rm -rf "$ST"; mkdir -p "$ST/collab" "$ST/rulesets" "$ST/detail" "$ST/token" "$ST/repo"
  # Defaults: scanning on and the token read-only, so only the tests that set a difference see a write.
  echo '{"security_and_analysis":{"secret_scanning":{"status":"enabled"},"secret_scanning_push_protection":{"status":"enabled"}}}' > "$ST/repo.default"
  echo '{"default_workflow_permissions":"read","can_approve_pull_request_reviews":false}' > "$ST/token.default"
  echo '[]' > "$ST/empty.json"; : > "$ST/gh.log"; : > "$ST/writes.log"
  cat > "$ST/repos.json" <<'JSON'
[{"name":"basalt-ui","isPrivate":false,"isFork":false},
 {"name":"solo","isPrivate":false,"isFork":false},
 {"name":"shared","isPrivate":false,"isFork":false},
 {"name":"squashy","isPrivate":false,"isFork":false},
 {"name":"hidden","isPrivate":true,"isFork":false}]
JSON
  echo '[{"login":"jkrumm"},{"login":"friend"}]' > "$ST/collab/shared"
  echo '[{"login":"jkrumm"}]' > "$ST/collab/solo"
}
OUT=""; RC=0
run() { RC=0; OUT=$(/bin/bash "$SB/scripts/github-config.sh" 2>&1) || RC=$?; }

echo "unit: is_pr_required / has_collaborator / choose_tier (extracted verbatim)"
OWNER=jkrumm; PR_REQUIRED_FILE="$SB/config/pr-required-repos.json"; export OWNER PR_REQUIRED_FILE   # read by the extracted functions
for fn in is_pr_required merge_method tier_file wanted_merge collaborator_count has_collaborator choose_tier apply_ruleset; do
  eval "$(awk -v f="$fn() {" 'index($0, f) == 1 { p = 1 } p { print } p && /^}/ { exit }' "$SRC")"
done
reset
is_pr_required basalt-ui && ok "denylisted repo is PR-required" || bad "denylisted repo is PR-required"
is_pr_required solo && bad "unlisted repo is not PR-required" || ok "unlisted repo is not PR-required"
is_pr_required "basalt" && bad "denylist match is exact, not a prefix" || ok "denylist match is exact, not a prefix"
is_pr_required "" && bad "empty name is not PR-required" || ok "empty name is not PR-required"
assert_eq "merge_method: listed repo is squash" "$(merge_method squashy)" squash
assert_eq "merge_method: unlisted repo is rebase" "$(merge_method basalt-ui)" rebase
assert_eq "merge_method: an unknown value falls back to rebase" "$(merge_method odd)" rebase
has_collaborator shared && ok "a second login is a collaborator" || bad "a second login is a collaborator"
has_collaborator solo && bad "the owner alone is not a collaborator" || ok "the owner alone is not a collaborator"
has_collaborator nobody && bad "no collaborators -> false" || ok "no collaborators -> false"
touch "$ST/collab_fail"
has_collaborator shared && bad "gh failure counts as none (fail-open to LITE)" || ok "gh failure counts as none"
rm "$ST/collab_fail"
assert_eq "choose_tier: denylist" "$(choose_tier basalt-ui)" "full|PR-required (denylist)"
assert_eq "choose_tier: collaborator" "$(choose_tier shared)" "full|has collaborator"
assert_eq "choose_tier: solo" "$(choose_tier solo)" "lite|direct-to-master"
echo '[{"login":"friend"}]' > "$ST/collab/basalt-ui"
assert_eq "choose_tier: denylist wins over collaborator" "$(choose_tier basalt-ui)" "full|PR-required (denylist)"
: > "$ST/gh.log"; choose_tier basalt-ui >/dev/null
assert_eq "denylist hit makes no API call" "$(cat "$ST/gh.log")" ""

echo "unit: apply_ruleset payload and create-vs-update"
reset
apply_ruleset solo "$SB/config/github-ruleset-lite.json"
assert_eq "no existing ruleset -> POST to the collection" "$(cat "$ST/writes.log")" "POST repos/jkrumm/solo/rulesets"
body="$ST/body.POST.solo"
assert_eq "\$comment is stripped" "$(jq 'has("$comment")' "$body")" false
assert_eq "payload is the file minus \$comment" "$(jq -S . "$body")" "$(jq -S 'del(.["$comment"])' "$SB/config/github-ruleset-lite.json")"
assert_eq "ruleset name is the shared one" "$(jq -r .name "$body")" protect-default-branch
reset
echo '[{"id":11,"name":"other"},{"id":77,"name":"protect-default-branch"}]' > "$ST/rulesets/solo"
apply_ruleset solo "$SB/config/github-ruleset-full.json"
assert_eq "existing ruleset -> PUT in place by id" "$(cat "$ST/writes.log")" "PUT repos/jkrumm/solo/rulesets/77"
assert_eq "update carries the FULL payload" "$(jq -r '[.rules[].type] | join(",")' "$ST/body.PUT.solo")" "pull_request,non_fast_forward,deletion,required_linear_history"
reset; touch "$ST/fail_ruleset_solo"
apply_ruleset solo "$SB/config/github-ruleset-lite.json" && bad "apply_ruleset propagates a failed write" || ok "apply_ruleset propagates a failed write"

echo "ruleset tiers (real config)"
for t in full lite; do
  f="$CONF/github-ruleset-$t.json"
  assert_eq "$t: admin bypass kept (actor 5, always)" "$(jq -c '.bypass_actors' "$f")" '[{"actor_id":5,"actor_type":"RepositoryRole","bypass_mode":"always"}]'
  assert_eq "$t: protects green, master and main" "$(jq -c '.conditions.ref_name.include' "$f")" '["refs/heads/green","refs/heads/main","refs/heads/master"]'
  for r in non_fast_forward deletion required_linear_history; do
    assert_eq "$t: $r rule" "$(jq --arg r "$r" '[.rules[].type] | index($r) != null' "$f")" true
  done
done
assert_eq "FULL requires a PR" "$(jq '[.rules[].type] | index("pull_request") != null' "$CONF/github-ruleset-full.json")" true
assert_eq "LITE has no PR rule" "$(jq '[.rules[].type] | index("pull_request") != null' "$CONF/github-ruleset-lite.json")" false

echo "preconditions"
reset; touch "$ST/auth_fail"; run
assert_eq "unauthenticated gh exits 1" "$RC" 1
assert_contains "unauthenticated message" "$OUT" "not authenticated with gh CLI"
reset; mv "$SB/config/github-ruleset-lite.json" "$TMP/lite.bak"; run
assert_eq "missing ruleset config exits 1" "$RC" 1
assert_contains "names the missing file" "$OUT" "required config not found"
mv "$TMP/lite.bak" "$SB/config/github-ruleset-lite.json"

echo "dry run"
reset; DRY_RUN=1 run
assert_eq "dry run exits 0" "$RC" 0
assert_contains "denylist -> FULL" "$OUT" "[dry] jkrumm/basalt-ui — FULL (PR-required (denylist))"
assert_contains "collaborator -> FULL" "$OUT" "[dry] jkrumm/shared — FULL (has collaborator)"
assert_contains "solo public -> LITE" "$OUT" "[dry] jkrumm/solo — LITE (direct-to-master)"
assert_contains "private -> no ruleset" "$OUT" "[dry] jkrumm/hidden — PRIVATE (no ruleset"
assert_eq "dry run writes nothing" "$(cat "$ST/writes.log")" ""

echo "apply"
reset; run
assert_eq "exits 0" "$RC" 0
assert_contains "all five counted" "$OUT" "Done: 5 configured, 0 failed"
assert_contains "denylisted repo gets FULL" "$OUT" "✓ full ruleset (PR-required (denylist))"
assert_contains "collaborator repo gets FULL" "$OUT" "✓ full ruleset (has collaborator)"
assert_contains "solo repo gets LITE" "$OUT" "✓ lite ruleset (direct-to-master)"
assert_contains "private repo explains the gap" "$OUT" "private repo — server-side protection needs GitHub Pro"
assert_eq "basalt-ui payload has the PR rule" "$(jq '[.rules[].type] | index("pull_request") != null' "$ST/body.POST.basalt-ui")" true
assert_eq "shared payload has the PR rule" "$(jq '[.rules[].type] | index("pull_request") != null' "$ST/body.POST.shared")" true
assert_eq "solo payload has no PR rule" "$(jq '[.rules[].type] | index("pull_request") != null' "$ST/body.POST.solo")" false
assert_eq "private repo: no ruleset written" "$([ -e "$ST/body.POST.hidden" ] && echo yes || echo no)" no
assert_eq "every repo (private too) gets the merge settings" "$(grep -c '^PATCH repos/jkrumm/[a-z-]*$' "$ST/writes.log")" 5
assert_contains "merge settings are rebase-only + auto-delete" "$(grep 'api repos/jkrumm/solo -X PATCH' "$ST/gh.log")" "allow_merge_commit=false --field allow_squash_merge=false --field allow_rebase_merge=true --field delete_branch_on_merge=true"
assert_contains "a mergeMethod repo is squash-only" "$(grep 'api repos/jkrumm/squashy -X PATCH' "$ST/gh.log" || true)" "allow_squash_merge=true --field allow_rebase_merge=false"
reset; echo '[{"id":5,"name":"protect-default-branch"}]' > "$ST/rulesets/solo"; run
assert_contains "existing ruleset updated, not duplicated" "$(cat "$ST/writes.log")" "PUT repos/jkrumm/solo/rulesets/5"
assert_not_contains "no POST for the existing one" "$(cat "$ST/writes.log")" "POST repos/jkrumm/solo/rulesets"
reset; touch "$ST/fail_ruleset_solo"; run
assert_contains "a failed ruleset is reported" "$OUT" "✗ lite ruleset failed"
assert_contains "failure is counted, the rest continue" "$OUT" "Done: 4 configured, 1 failed"
reset; touch "$ST/fail_patch_solo"; run
assert_contains "failed merge-settings update is reported" "$OUT" "✗ merge settings update failed"

echo "security settings"
# loose <repo>: GitHub holds scanning off and a write token for the repo.
loose() {
  echo '{"security_and_analysis":{"secret_scanning":{"status":"disabled"},"secret_scanning_push_protection":{"status":"disabled"}}}' > "$ST/repo/$1"
  echo '{"default_workflow_permissions":"write","can_approve_pull_request_reviews":true}' > "$ST/token/$1"
}
security_writes() { grep -E '#security$|/actions/permissions/workflow$' "$ST/writes.log" || true; }
reset; run
assert_eq "equal settings are not written" "$(security_writes)" ""
reset; loose solo; run
assert_eq "a different setting is written" "$(security_writes | sort | tr '\n' ' ')" "PATCH repos/jkrumm/solo#security PUT repos/jkrumm/solo/actions/permissions/workflow "
assert_eq "scanning and push protection enabled" "$(jq -c '[.security_and_analysis[].status]' "$ST/body.PATCH.solo")" '["enabled","enabled"]'
assert_eq "token read, without approval" "$(jq -c . "$ST/body.PUT.solo")" '{"default_workflow_permissions":"read","can_approve_pull_request_reviews":false}'
reset; loose solo; echo '{"default_workflow_permissions":"read","can_approve_pull_request_reviews":true}' > "$ST/token/solo"; rm "$ST/repo/solo"; run
assert_eq "approval alone is a difference" "$(security_writes)" "PUT repos/jkrumm/solo/actions/permissions/workflow"
reset; loose hidden; jq '. += [{"name":"forked","isPrivate":false,"isFork":true}]' "$ST/repos.json" > "$ST/repos.new" && mv "$ST/repos.new" "$ST/repos.json"; loose forked; run
assert_eq "private: token only; fork: scanning only" "$(security_writes | sort | tr '\n' ' ')" "PATCH repos/jkrumm/forked#security PUT repos/jkrumm/hidden/actions/permissions/workflow "
reset; loose solo; DRY_RUN=1 run
assert_contains "dry run names the scanning write" "$OUT" "would enable secret scanning"
assert_contains "dry run names the token write" "$OUT" "would set the workflow token"
assert_eq "dry run writes no setting" "$(cat "$ST/writes.log")" ""
reset; loose squashy; echo '[{"id":9,"name":"protect-default-branch"}]' > "$ST/rulesets/squashy"; FACTORY_SESSION=1 run
assert_eq "a skipped repo gets no setting written" "$(grep -c squashy "$ST/writes.log" || true)" 0
reset; loose solo; FACTORY_SESSION=1 run
assert_eq "tighten-only applies them" "$(security_writes | grep -c solo)" 2
reset; loose solo; touch "$ST/fail_scan_solo" "$ST/fail_token_solo"; run
assert_contains "a failed scanning write is printed" "$OUT" "✗ secret scanning + push protection: write failed"
assert_contains "a failed token write is printed" "$OUT" "✗ workflow token: write failed"
assert_contains "both counted" "$OUT" "Done: 5 configured, 2 failed"
reset; touch "$ST/read_fail_scan_solo" "$ST/read_fail_token_solo"; run
assert_contains "a failed read is printed" "$OUT" "✗ workflow token: read failed"
assert_contains "failed reads counted" "$OUT" "Done: 5 configured, 2 failed"
assert_eq "and nothing written on a failed read" "$(security_writes)" ""

echo "tighten-only: the verdict per repo"
# live <repo> <ruleset file> [jq edit]: GitHub holds that ruleset (id 9) for the repo.
live() {
  echo '[{"id":9,"name":"protect-default-branch"}]' > "$ST/rulesets/$1"
  jq --argjson id 9 "${3:-.} | .id = \$id" "$2" > "$ST/detail/$1"
}
FULL="$SB/config/github-ruleset-full.json"; LITE="$SB/config/github-ruleset-lite.json"
tighten_verdict() { # <repo> <wanted file> -> "verdict|reasons"
  classify_ruleset "$1" "$2"
}
eval "$(awk -v f='classify_ruleset() {' 'index($0, f) == 1 { p = 1 } p { print } p && /^}/ { exit }' "$SRC")"
RULESET_VERDICT=$(awk '/^RULESET_VERDICT=/ { p = 1; next } p && /^'"'"'$/ { exit } p' "$SRC"); export RULESET_VERDICT
reset
assert_eq "no ruleset yet -> tighten (create)" "$(tighten_verdict solo "$LITE")" "tighten|create the ruleset"
reset; live solo "$FULL"
assert_eq "live equals wanted -> same" "$(tighten_verdict solo "$FULL")" "same|"
reset; live solo "$LITE"
assert_eq "lite -> full adds the PR rule -> tighten" "$(tighten_verdict solo "$FULL")" "tighten|adds or strengthens protection"
reset; live solo "$FULL"
assert_contains "full -> lite drops the PR rule -> loosen" "$(tighten_verdict solo "$LITE")" "loosen|rule pull_request removed"
reset; live solo "$FULL" '.rules[0].parameters.required_approving_review_count = 1'
assert_contains "approvals 1 -> 0 -> loosen" "$(tighten_verdict solo "$FULL")" "loosen|required approvals drop"
reset; live solo "$FULL" '.rules[0].parameters.required_review_thread_resolution = true'
assert_contains "a PR option turned off -> loosen" "$(tighten_verdict solo "$FULL")" "pull_request.required_review_thread_resolution turned off"
reset; live solo "$FULL" '.enforcement = "evaluate"'
assert_eq "enforcement evaluate -> active -> tighten" "$(tighten_verdict solo "$FULL")" "tighten|adds or strengthens protection"
reset; jq '.enforcement = "evaluate"' "$FULL" > "$TMP/eval.json"; live solo "$FULL"
assert_contains "enforcement active -> evaluate -> loosen" "$(tighten_verdict solo "$TMP/eval.json")" "loosen|enforcement active -> evaluate"
reset; live solo "$FULL" '.rules += [{"type":"required_signatures"}]'
assert_contains "a live rule the file lacks -> loosen" "$(tighten_verdict solo "$FULL")" "rule required_signatures removed"
reset; live solo "$FULL" '.conditions.ref_name.include -= ["refs/heads/green"]'
assert_eq "a ref the file adds (green) -> tighten" "$(tighten_verdict solo "$FULL")" "tighten|adds or strengthens protection"
reset; live solo "$FULL" '.conditions.ref_name.include += ["refs/heads/dev"]'
assert_contains "a live ref the file stops protecting -> loosen" "$(tighten_verdict solo "$FULL")" "stops protecting refs/heads/dev"
reset; jq '.bypass_actors += [{"actor_id":7,"actor_type":"Team","bypass_mode":"always"}]' "$FULL" > "$TMP/bypass.json"; live solo "$FULL"
assert_contains "a new bypass actor -> loosen" "$(tighten_verdict solo "$TMP/bypass.json")" "adds bypass actor Team 7"
reset; live solo "$FULL" '.bypass_actors += [{"actor_id":7,"actor_type":"Team","bypass_mode":"always"}]'
assert_eq "a bypass actor removed -> tighten" "$(tighten_verdict solo "$FULL")" "tighten|adds or strengthens protection"
NOPUT='.rules |= map(select(.type != "deletion"))'   # a real difference, so a PUT would follow
reset; live solo "$FULL" "$NOPUT | .rules[0].parameters.required_reviewers = [{\"id\":1}]"
assert_contains "a live reviewer list the file would reset -> loosen" "$(tighten_verdict solo "$FULL")" "pull_request.required_reviewers would be reset"
reset; live solo "$FULL" '.rules[0].parameters += {"required_reviewers":[],"allowed_merge_methods":["merge","squash","rebase"],"require_extra_approval_for_unattributed_changes":true}'
assert_eq "GitHub's own defaults beyond the file are not a difference" "$(tighten_verdict solo "$FULL")" "same|"
reset; live solo "$FULL" '.rules[0].parameters.allowed_merge_methods = ["squash"]'
assert_eq "…but when nothing else differs there is no PUT to reset it -> same" "$(tighten_verdict solo "$FULL")" "same|"
reset; live solo "$FULL" "$NOPUT | .rules[0].parameters.allowed_merge_methods = [\"squash\"]"
assert_contains "a narrowed merge-method list the file would widen -> loosen" "$(tighten_verdict solo "$FULL")" "pull_request.allowed_merge_methods would be reset"
reset; live solo "$FULL" '.rules |= map(if .type == "non_fast_forward" then . + {"parameters":{"x":1}} else . end) | .conditions.ref_name.include = ["refs/heads/master"]'
assert_contains "an unknown parameter difference is undecidable-as-loosen" "$(tighten_verdict solo "$FULL")" "rule non_fast_forward parameters differ (cannot compare)"
reset; touch "$ST/list_fail_solo"
assert_contains "unreadable list -> undecidable" "$(tighten_verdict solo "$FULL")" "undecidable|could not list"
reset; echo '[{"id":9,"name":"protect-default-branch"}]' > "$ST/rulesets/solo"
assert_contains "unreadable ruleset -> undecidable" "$(tighten_verdict solo "$FULL")" "undecidable|could not read ruleset 9"

echo "tighten-only: a factory session"
# Fixture list: basalt-ui, rollhook, squashy are PR-required; shared has a collaborator; solo and hidden are not.
reset; FACTORY_SESSION=1 run
assert_eq "fresh repos: every ruleset is a creation -> exit 0" "$RC" 0
assert_contains "announces the mode" "$OUT" "TIGHTEN-ONLY"
assert_contains "creates the FULL ruleset" "$(cat "$ST/writes.log")" "POST repos/jkrumm/basalt-ui/rulesets"
assert_contains "summary counts skipped" "$OUT" "Done: 5 configured, 0 failed, 0 skipped"

reset; live solo "$LITE"
printf '{"repos":["basalt-ui","rollhook","squashy","solo"],"directToMain":[]}\n' > "$SB/config/pr-required-repos.json.new"
cp "$SB/config/pr-required-repos.json" "$TMP/list.orig"; mv "$SB/config/pr-required-repos.json.new" "$SB/config/pr-required-repos.json"
FACTORY_SESSION=1 run
assert_eq "a repo joins the PR-required list: applied, exit 0" "$RC" 0
assert_contains "the existing lite ruleset is updated in place" "$(cat "$ST/writes.log")" "PUT repos/jkrumm/solo/rulesets/9"
assert_eq "it now carries the PR rule" "$(jq '[.rules[].type] | index("pull_request") != null' "$ST/body.PUT.solo")" true
cp "$TMP/list.orig" "$SB/config/pr-required-repos.json"

reset; live basalt-ui "$FULL"; live solo "$LITE"
FACTORY_SESSION=1 run
assert_eq "an unchanged ruleset is not written" "$(grep -c 'rulesets/9' "$ST/writes.log" || true)" 0
assert_contains "and says so" "$OUT" "full ruleset already as wanted"
assert_eq "same run: exit 0" "$RC" 0

reset; live basalt-ui "$FULL"; jq '.repos -= ["basalt-ui"]' "$SB/config/pr-required-repos.json" > "$TMP/list.json"; mv "$TMP/list.json" "$SB/config/pr-required-repos.json"
FACTORY_SESSION=1 run
assert_eq "a repo leaves the list: exit 3" "$RC" 3
assert_contains "names the repo's loosening" "$OUT" "SKIPPED — loosen: rule pull_request removed"
assert_contains "names the Errand path" "$OUT" "raises an Errand"
assert_not_contains "no ruleset write for it" "$(cat "$ST/writes.log")" "repos/jkrumm/basalt-ui/rulesets"
assert_not_contains "no merge-settings write for it" "$(cat "$ST/writes.log")" "PATCH repos/jkrumm/basalt-ui"
assert_contains "the other repos still apply" "$(cat "$ST/writes.log")" "POST repos/jkrumm/squashy/rulesets"
assert_contains "summary counts it skipped" "$OUT" "1 skipped"
cp "$TMP/list.orig" "$SB/config/pr-required-repos.json"

reset; live squashy "$FULL" '.rules[0].parameters.required_approving_review_count = 2'
FACTORY_SESSION=1 run
assert_eq "lowered approvals: exit 3" "$RC" 3
assert_not_contains "not written" "$(cat "$ST/writes.log")" "repos/jkrumm/squashy"

reset
echo '[{"id":9,"name":"protect-default-branch"}]' > "$ST/rulesets/squashy"
FACTORY_SESSION=1 run
assert_eq "an unreadable live ruleset is never overwritten: exit 3" "$RC" 3
assert_contains "says undecidable" "$OUT" "SKIPPED — undecidable"

reset; live basalt-ui "$FULL"; TIGHTEN_ONLY=0 FACTORY_SESSION=1 run
assert_contains "no variable turns the factory mode off" "$OUT" "TIGHTEN-ONLY"

reset; live basalt-ui "$FULL" '.rules[0].parameters.required_approving_review_count = 3'; FACTORY_SESSION=1 DRY_RUN=1 run
assert_contains "dry run shows the verdict" "$OUT" "loosen: required approvals drop"
assert_eq "dry run in tighten mode writes nothing" "$(cat "$ST/writes.log")" ""
assert_eq "dry run in tighten mode still exits 3 on a loosening" "$RC" 3

echo "tighten-only: outside a factory session"
reset; live basalt-ui "$FULL" '.rules[0].parameters.required_approving_review_count = 3'; run
assert_eq "plain mode is the owner's full sync: applies the loosening" "$(grep -c 'PUT repos/jkrumm/basalt-ui/rulesets/9' "$ST/writes.log")" 1
reset; live basalt-ui "$FULL" '.rules[0].parameters.required_approving_review_count = 3'; RC=0; OUT=$(/bin/bash "$SB/scripts/github-config.sh" --tighten-only 2>&1) || RC=$?
assert_eq "--tighten-only gives the same mode without a factory session" "$RC" 3

echo "findings"
# matching: every fixture repo holds what the files want.
matching() {
  live basalt-ui "$FULL"; live shared "$FULL"; live squashy "$FULL"; live solo "$LITE"
  for r in basalt-ui shared solo hidden; do merged "$r" false true; done
  merged squashy true false
}
# merged <repo> <squash> <rebase> [delete branch]: the repo's merge settings and scanning state.
merged() {
  jq --argjson s "$2" --argjson r "$3" --argjson d "${4:-true}" \
    '. + {allow_merge_commit:false, allow_squash_merge:$s, allow_rebase_merge:$r, delete_branch_on_merge:$d}' \
    "$ST/repo.default" > "$ST/repo/$1"
}
ERR=""
findings() {
  RC=0; OUT=$(/bin/bash "$SB/scripts/github-config.sh" --findings 2>"$TMP/err") || RC=$?
  ERR=$(cat "$TMP/err")
}
evidence() { printf '%s' "${OUT#FACTORY-FINDING }" | jq -r .evidence; }

reset; matching; findings
assert_eq "all same: exit 0" "$RC" 0
assert_eq "all same: prints nothing" "$OUT$ERR" ""

reset; matching
live basalt-ui "$FULL" '.rules |= map(select(.type != "deletion"))'
rm "$ST/rulesets/solo"; merged squashy false true; findings
assert_eq "differences: exit 0" "$RC" 0
assert_eq "one finding line in all" "$(printf '%s\n' "$OUT" | grep -c .)" 1
assert_eq "it is a finding line with the repo count" "$(printf '%s' "${OUT#FACTORY-FINDING }" | jq -c '[.key,.repo,.figure,.fixed]')" \
  '["github-settings","dotfiles",{"value":3,"unit":"repos"},{"op":"<=","value":0}]'
assert_contains "says what the lead does" "$(evidence)" "make github-config applies what tightens; what would loosen is one Errand"
assert_contains "names a changed rule" "$(evidence)" "basalt-ui (ruleset weaker than full)"
assert_contains "names a repo without a ruleset" "$(evidence)" "solo (no ruleset)"
assert_contains "names a wrong merge method" "$(evidence)" "squashy (merge method not squash-only)"
assert_contains "stderr names each repo too" "$ERR" "solo: no ruleset"
assert_eq "no write call in this mode" "$(cat "$ST/writes.log")" ""
assert_not_contains "no write method is sent" "$(cat "$ST/gh.log")" " -X "

reset; matching; live basalt-ui "$FULL" '.rules[0].parameters.required_approving_review_count = 2'
merged solo false true false; echo '{"default_workflow_permissions":"write","can_approve_pull_request_reviews":false}' > "$ST/token/hidden"; findings
assert_contains "names what would loosen" "$(evidence)" "basalt-ui (ruleset (full would loosen: required approvals drop))"
assert_contains "names kept branches" "$(evidence)" "solo (branches kept after merge)"
assert_contains "names a private repo's token" "$(evidence)" "hidden (workflow token not read-only)"
reset; matching; jq '.security_and_analysis.secret_scanning.status = "disabled"' "$ST/repo/solo" > "$TMP/r" && mv "$TMP/r" "$ST/repo/solo"; findings
assert_contains "names scanning off" "$(evidence)" "solo (secret scanning off)"
assert_eq "a differing security setting is not written" "$(cat "$ST/writes.log")" ""
assert_not_contains "nor sent" "$(cat "$ST/gh.log")" " -X "
reset; matching; echo '{"default_workflow_permissions":"write","can_approve_pull_request_reviews":true}' > "$ST/token/solo"; findings
assert_eq "a write token is not written either" "$(cat "$ST/writes.log")" ""
reset; matching; jq 'del(.security_and_analysis)' "$ST/repo/solo" > "$TMP/r" && mv "$TMP/r" "$ST/repo/solo"; echo '{}' > "$ST/token/shared"; findings
assert_eq "absent security fields are no difference" "$OUT" ""
assert_contains "absent scanning is unreadable" "$ERR" "solo: cannot read secret scanning"
assert_contains "absent token setting is unreadable" "$ERR" "shared: cannot read workflow token"

reset; matching; touch "$ST/list_fail_solo"; findings
assert_eq "an unreadable repo: exit 0" "$RC" 0
assert_eq "and no finding" "$OUT" ""
assert_contains "named on stderr" "$ERR" "solo: cannot read ruleset"
reset; matching; touch "$ST/collab_fail"; findings
assert_eq "unreadable collaborators never read as the lite tier" "$OUT" ""
assert_contains "named as unreadable" "$ERR" "shared: cannot read collaborators"
reset; matching; rm "$ST/repo/solo"; findings
assert_eq "absent merge fields are no difference" "$OUT" ""
assert_contains "they are unreadable" "$ERR" "solo: cannot read merge settings"
reset; matching; for r in basalt-ui solo shared squashy hidden; do rm "$ST/repo/$r"; echo x > "$ST/read_fail_token_$r"; echo x > "$ST/read_fail_scan_$r"; touch "$ST/list_fail_$r"; done; findings
assert_eq "nothing readable: non-zero" "$RC" 1
assert_eq "and no finding" "$OUT" ""
reset; echo '[]' > "$ST/repos.json"; findings
assert_eq "no repos listed: non-zero" "$RC" 1

echo
if [ "$fails" -eq 0 ]; then echo "github-config: all passed"; else echo "github-config: $fails failed"; exit 1; fi
