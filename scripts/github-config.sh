#!/usr/bin/env bash
# Apply consistent branch protection, merge settings, secret scanning and the
# default workflow token to all GitHub repos.
#
# Two ruleset tiers, chosen per repo so the GitHub layer matches the Claude hook
# (hooks/protect-branches.ts) instead of blanketing every repo with require-PR:
#
#   FULL (github-ruleset-full.json) — require PR to master.
#     Applied to: repos in config/pr-required-repos.json (the real apps) AND any
#     repo that has a collaborator (so others can't push to master).
#
#   LITE (github-ruleset-lite.json) — no PR rule, just no-force / no-deletion /
#     linear-history. Applied to every other PUBLIC repo (direct-to-master, solo).
#     A normal push violates no rule, so there is NO admin-bypass warning — clean
#     direct pushes, and the GitHub layer agrees with the hook.
#
# Both tiers cover main, master and `green`, the branch a repo's full test run
# moves to the last state that passed (software-factory's server pushes it with
# the owner's admin credential, never forced). A repo without it loses nothing.
#
# Both tiers share the ruleset name "protect-default-branch", so flipping a repo
# full<->lite updates it in place.
#
# WHY the split: a require-PR rule with admin bypass prints
# "Bypassed rule violations ... Changes must be made through a pull request" on
# every successful direct push. On direct-to-master repos that warning is noise
# that confuses tooling. LITE removes the PR rule there, so the warning is gone.
#
# SECURITY MODEL:
#   - Random people can never push to your repos at all (basic GitHub access
#     control) — the ruleset is irrelevant to them.
#   - Collaborators (write access you granted) are blocked from master only on
#     FULL-tier repos. That's why any repo with a collaborator auto-gets FULL.
#   - You (RepositoryRole/Admin, actor_id 5) bypass always — direct push + the
#     release-CI PAT keep working.
#
# PRIVATE REPOS — free-tier gap:
#   Rulesets and classic branch protection on PRIVATE repos require GitHub Pro.
#   Nothing can be applied via API on the free tier. While you are the sole
#   collaborator this is fine. If you ever add a collaborator to a private repo,
#   they could push to master with nothing stopping them server-side — upgrade to
#   Pro or keep private repos solo. The Claude hook only runs on your machine, so
#   it protects against nobody else.
#
# CI that pushes to master (e.g. semantic-release on FULL-tier repos):
#   Must authenticate as you via a PAT (RELEASE_TOKEN secret), not the default
#   GITHUB_TOKEN — github-actions[bot] has no bypass rights on personal repos.
#   Fine-grained PAT, contents:write on the target repo, owned by jkrumm.
#
# Enforced merge settings (all public repos): rebase-only, auto-delete branches.
# A repo named in `mergeMethod` of config/pr-required-repos.json gets squash-only
# instead (software-factory: its leads `gh pr merge --squash`, the PR number sits
# in every subject). The FULL ruleset needs no approval and bypasses for the
# owner's admin role, so a lead's merge of a green PR passes without --admin.
#
# ADDING A PR-REQUIRED REPO:
#   Add its name to config/pr-required-repos.json. That one file drives BOTH the
#   Claude hook (blocks your pushes) and this script (applies FULL). Re-run.
#
# Security settings (every repo not skipped), read first and written only on a
# difference: public repos get secret scanning and push protection; every repo
# that is not a fork gets a read-only default GITHUB_TOKEN that cannot approve
# pull requests (a workflow that needs more declares `permissions:` itself).
#
# TIGHTEN-ONLY MODE (--tighten-only, TIGHTEN_ONLY=1; always on when FACTORY_SESSION
# is set, i.e. in every factory session — `make github-config` there IS this mode):
#   Per repo, compare the wanted ruleset with the one GitHub holds and write only if
#   every difference adds or strengthens protection (ruleset created, rule added,
#   approvals raised, enforcement raised, bypass actor removed, refs added). A repo
#   where anything loosens — a rule or ref dropped, approvals lowered, enforcement
#   lowered, a bypass actor added — or that cannot be compared (read failure, a rule
#   parameter this script does not know) is SKIPPED, nothing written for it, and the
#   run exits 3: that is the owner's `make github-config` by hand (a factory lead
#   raises an Errand), because dotfiles is direct-to-master and a lead could
#   otherwise edit the list and remove its own review gate. Merge settings (the
#   merge method, never a merge commit) are not protection and apply to every repo
#   not skipped, as do the security settings (they only tighten). A ruleset already
#   as wanted is not written.
#
# FINDINGS MODE (--findings; the factory's weekly github-drift probe): reads only.
#   Any repo that differs from the files gives one FACTORY-FINDING line in all, and
#   one stderr line per repo with the whole difference (the factory cuts the
#   evidence at 240 characters). A repo that cannot be read is named on stderr and
#   counts for nothing. Exits non-zero, printing no finding, when the repo list or
#   every repo is unreadable.
#
# Usage:
#   ./scripts/github-config.sh              # all repos for jkrumm
#   GITHUB_OWNER=other ./scripts/github-config.sh
#   DRY_RUN=1 ./scripts/github-config.sh    # preview tiers without applying
#   ./scripts/github-config.sh --findings   # `make github-config-findings`, see below
#   ./scripts/github-config.sh --tighten-only   # `make github-config-tighten`
#   DRY_RUN=1 ./scripts/github-config.sh --tighten-only   # the verdict per repo, no writes
#
# Prerequisites: gh CLI authenticated (gh auth status); jq

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
RULESET_FULL="$SCRIPT_DIR/../config/github-ruleset-full.json"
RULESET_LITE="$SCRIPT_DIR/../config/github-ruleset-lite.json"
PR_REQUIRED_FILE="$SCRIPT_DIR/../config/pr-required-repos.json"
OWNER="${GITHUB_OWNER:-jkrumm}"
DRY_RUN="${DRY_RUN:-0}"
TIGHTEN_ONLY="${TIGHTEN_ONLY:-0}"
FINDINGS=0
for arg in "$@"; do
  [ "$arg" = --tighten-only ] && TIGHTEN_ONLY=1
  [ "$arg" = --findings ] && FINDINGS=1
done
# A factory session never runs the loosening sync: no flag turns this off.
[ -n "${FACTORY_SESSION:-}" ] && TIGHTEN_ONLY=1

for f in "$RULESET_FULL" "$RULESET_LITE" "$PR_REQUIRED_FILE"; do
  if [ ! -f "$f" ]; then
    echo "Error: required config not found at $f" >&2
    exit 1
  fi
done

if ! command -v jq >/dev/null 2>&1; then
  echo "Error: jq is required (ruleset processing + denylist lookup)." >&2
  exit 1
fi

if ! gh auth status &>/dev/null; then
  echo "Error: not authenticated with gh CLI. Run: gh auth login" >&2
  exit 1
fi

# Repo is in the PR-required denylist (config/pr-required-repos.json).
is_pr_required() {
  jq -e --arg r "$1" '.repos | index($r)' "$PR_REQUIRED_FILE" >/dev/null 2>&1
}

# The one merge method left allowed on a repo: `mergeMethod` in the same file
# (squash|rebase), default rebase. Anything else falls back to rebase.
merge_method() {
  local m
  m=$(jq -r --arg r "$1" '.mergeMethod[$r] // "rebase"' "$PR_REQUIRED_FILE" 2>/dev/null || echo rebase)
  [ "$m" = squash ] && echo squash || echo rebase
}

# Collaborators other than the owner; non-zero when they cannot be read.
collaborator_count() {
  gh api "repos/$OWNER/$1/collaborators" \
    --jq "[.[] | select(.login != \"$OWNER\")] | length" 2>/dev/null
}

# Repo has at least one collaborator other than the owner.
has_collaborator() {
  local count
  count=$(collaborator_count "$1" || echo 0)
  [ "${count:-0}" -gt 0 ]
}

# Decide tier for a public repo. Echoes "tier|reason" (parsed by the caller —
# can't use a global because callers invoke this in a command substitution).
choose_tier() {
  if is_pr_required "$1"; then echo "full|PR-required (denylist)"; return; fi
  if has_collaborator "$1"; then echo "full|has collaborator"; return; fi
  echo "lite|direct-to-master"
}

# The ruleset file of a tier.
tier_file() {
  [ "$1" = full ] && echo "$RULESET_FULL" || echo "$RULESET_LITE"
}

# The merge settings a repo is to hold: "merge_commit squash rebase delete_branch".
wanted_merge() {
  if [ "$(merge_method "$1")" = squash ]; then echo "false true false true"; else echo "false false true true"; fi
}

# Apply a ruleset file to a repo, creating or updating the "protect-default-branch"
# ruleset in place. $comment is stripped before sending (GitHub rejects it).
apply_ruleset() {
  local repo="$1" file="$2" body existing_id
  body=$(jq 'del(.["$comment"])' "$file")
  existing_id=$(gh api "repos/$OWNER/$repo/rulesets" \
    --jq '.[] | select(.name=="protect-default-branch") | .id' 2>/dev/null | head -1 || echo "")
  if [ -n "$existing_id" ]; then
    printf '%s' "$body" | gh api "repos/$OWNER/$repo/rulesets/$existing_id" \
      -X PUT --input - --silent 2>/dev/null
  else
    printf '%s' "$body" | gh api "repos/$OWNER/$repo/rulesets" \
      -X POST --input - --silent 2>/dev/null
  fi
}

# Is applying the wanted ruleset ($2, a file) to a repo ($1) a tightening? Reads
# GitHub's current "protect-default-branch" ruleset and echoes "verdict|reasons":
#   same        nothing to write
#   tighten     every difference adds or strengthens protection (or no ruleset yet)
#   loosen      something drops or weakens
#   undecidable GitHub could not be read, or a difference this does not know how to rank
# Only `same` and `tighten` may be applied in tighten-only mode; the rest fail closed.
# A rule parameter GitHub returns beyond the file's (its own defaults) counts as
# unchanged when it holds that default, since the PUT would reset it to exactly that.
RULESET_VERDICT='
def rk: {"active":2,"evaluate":1,"disabled":0}[.] // -1;
def dflt: {"required_reviewers":[],"allowed_merge_methods":["merge","squash","rebase"],"require_extra_approval_for_unattributed_changes":true};
def prbool: ["dismiss_stale_reviews_on_push","require_code_owner_review","require_last_push_approval","required_review_thread_resolution"];
def prknown: prbool + ["required_approving_review_count"];
def prloose($l; $w):
  [ if ($w.required_approving_review_count // 0) < ($l.required_approving_review_count // 0) then "required approvals drop" else empty end ]
  + [ prbool[] as $k | select(($l[$k] // false) and (($w[$k] // false) | not)) | "pull_request.\($k) turned off" ]
  + [ ($l | keys[]) as $k | select($k | IN(prknown[]) | not) | select($w | has($k) | not)
      | select($l[$k] != (dflt[$k] // "unknown")) | "pull_request.\($k) would be reset" ]
  + [ ($l | keys[]) as $k | select($k | IN(prknown[]) | not) | select($w | has($k))
      | select($l[$k] != $w[$k]) | "pull_request.\($k) differs (cannot compare)" ];
def proj($x; $w):
  { enforcement: $x.enforcement, target: $x.target,
    include: (($x.conditions.ref_name.include // []) | sort),
    exclude: (($x.conditions.ref_name.exclude // []) | sort),
    bypass: (($x.bypass_actors // []) | map({actor_id, actor_type, bypass_mode}) | sort_by([.actor_type, .actor_id])),
    rules: (($x.rules // []) | map(. as $r
      | {type: $r.type, parameters: (($r.parameters // {}) | with_entries(select(.key as $k
          | (($w.rules // []) | map(select(.type == $r.type)) | first | .parameters // {} | has($k)))))})
      | sort_by(.type)) };
def loosen($l; $w):
  [ if ($w.enforcement | rk) < ($l.enforcement | rk) then "enforcement \($l.enforcement) -> \($w.enforcement)" else empty end ]
  + [ if $w.target != $l.target then "target \($l.target) -> \($w.target)" else empty end ]
  + [ if (($l.conditions // {}) | keys) != ["ref_name"] then "conditions beyond ref_name (cannot compare)" else empty end ]
  + [ (($l.conditions.ref_name.include // []) - ($w.conditions.ref_name.include // []))[] | "stops protecting \(.)" ]
  + [ (($w.conditions.ref_name.exclude // []) - ($l.conditions.ref_name.exclude // []))[] | "newly excludes \(.)" ]
  + [ ($w.bypass_actors // [])[] as $b
      | (($l.bypass_actors // []) | map(select(.actor_id == $b.actor_id and .actor_type == $b.actor_type)) | first) as $lb
      | if $lb == null then "adds bypass actor \($b.actor_type) \($b.actor_id)"
        elif $b.bypass_mode == $lb.bypass_mode or ($b.bypass_mode == "pull_request" and $lb.bypass_mode == "always") then empty
        else "bypass mode of \($b.actor_type) \($b.actor_id): \($lb.bypass_mode) -> \($b.bypass_mode)" end ]
  + [ ($l.rules // [])[] as $lr
      | (($w.rules // []) | map(select(.type == $lr.type)) | first) as $wr
      | if $wr == null then "rule \($lr.type) removed"
        elif $lr.type == "pull_request" then prloose($lr.parameters // {}; $wr.parameters // {})[]
        elif ($lr.parameters // null) != ($wr.parameters // null) then "rule \($lr.type) parameters differ (cannot compare)"
        else empty end ];
. as $live | $want[0] as $w
| if proj($live; $w) == proj($w; $w) then {verdict: "same", reasons: []}
  else loosen($live; $w) as $loose
  | if ($loose | length) > 0 then {verdict: "loosen", reasons: $loose}
    else {verdict: "tighten", reasons: ["adds or strengthens protection"]} end end
| "\(.verdict)|\(.reasons | join("; "))"
'

classify_ruleset() {
  local repo="$1" file="$2" id live
  if ! id=$(gh api "repos/$OWNER/$repo/rulesets" \
      --jq '[.[] | select(.name=="protect-default-branch") | .id] | first // empty' 2>/dev/null); then
    echo "undecidable|could not list the rulesets"; return
  fi
  if [ -z "$id" ]; then echo "tighten|create the ruleset"; return; fi
  if ! live=$(gh api "repos/$OWNER/$repo/rulesets/$id" 2>/dev/null); then
    echo "undecidable|could not read ruleset $id"; return
  fi
  printf '%s' "$live" | jq -r --slurpfile want "$file" "$RULESET_VERDICT" 2>/dev/null \
    || echo "undecidable|could not compare ruleset $id"
}

# Secret scanning and push protection on a public repo. Reads first, writes only
# on a difference, prints and returns 1 on a failure.
secret_scanning() {
  local repo="$1" state
  if ! state=$(gh api "repos/$OWNER/$repo" \
      --jq '"\(.security_and_analysis.secret_scanning.status) \(.security_and_analysis.secret_scanning_push_protection.status)"' 2>/dev/null); then
    echo "    ✗ secret scanning: read failed" >&2; return 1
  fi
  # A reply without the field was not read: findings mode calls it no difference.
  [ "$FINDINGS" = 1 ] && [[ "$state" == *null* ]] && return 1
  [ "$state" = "enabled enabled" ] && return 0
  if [ "$DRY_RUN" = "1" ]; then echo "         would enable secret scanning + push protection"; return 0; fi
  if ! printf '%s' '{"security_and_analysis":{"secret_scanning":{"status":"enabled"},"secret_scanning_push_protection":{"status":"enabled"}}}' \
      | gh api "repos/$OWNER/$repo" -X PATCH --input - --silent 2>/dev/null; then
    echo "    ✗ secret scanning + push protection: write failed" >&2; return 1
  fi
  echo "    ✓ secret scanning + push protection"
}

# Default GITHUB_TOKEN read-only and unable to approve pull requests. Same shape.
workflow_token() {
  local repo="$1" state path="repos/$OWNER/$1/actions/permissions/workflow"
  if ! state=$(gh api "$path" \
      --jq '"\(.default_workflow_permissions) \(.can_approve_pull_request_reviews)"' 2>/dev/null); then
    echo "    ✗ workflow token: read failed" >&2; return 1
  fi
  [ "$FINDINGS" = 1 ] && [[ "$state" == *null* ]] && return 1
  [ "$state" = "read false" ] && return 0
  if [ "$DRY_RUN" = "1" ]; then echo "         would set the workflow token to read, without approval"; return 0; fi
  if ! printf '%s' '{"default_workflow_permissions":"read","can_approve_pull_request_reviews":false}' \
      | gh api "$path" -X PUT --input - --silent 2>/dev/null; then
    echo "    ✗ workflow token: write failed" >&2; return 1
  fi
  echo "    ✓ workflow token: read, without approval"
}

# Each failure is counted; neither setting stops the other or the run.
security_settings() {
  local repo="$1" is_private="$2" is_fork="$3"
  if [ "$is_private" != "true" ]; then secret_scanning "$repo" || { ((failed++)) || true; }; fi
  if [ "$is_fork" != "true" ]; then workflow_token "$repo" || { ((failed++)) || true; }; fi
}

# What one repo holds that differs from the files. Reads only. Sets REPO_DIFF and
# REPO_UNREAD, each "; "-joined and empty when there is nothing to say.
repo_differences() {
  local repo="$1" is_private="$2" is_fork="$3"
  local sel tier file verdict_line held wanted out
  REPO_DIFF=""; REPO_UNREAD=""
  add_diff() { REPO_DIFF="${REPO_DIFF:+$REPO_DIFF; }$1"; }
  add_unread() { REPO_UNREAD="${REPO_UNREAD:+$REPO_UNREAD; }$1"; }

  if [ "$is_private" != "true" ]; then
    # choose_tier reads a failed collaborator call as none, which would invent a difference.
    if ! is_pr_required "$repo" && ! collaborator_count "$repo" >/dev/null; then
      add_unread "collaborators"
    else
      sel=$(choose_tier "$repo"); tier="${sel%%|*}"
      file=$(tier_file "$tier")
      verdict_line=$(classify_ruleset "$repo" "$file")
      case "${verdict_line%%|*}" in
        same) ;;
        tighten)
          if [ "${verdict_line#*|}" = "create the ruleset" ]; then add_diff "no ruleset"
          else add_diff "ruleset weaker than $tier"; fi ;;
        loosen) add_diff "ruleset ($tier would loosen: ${verdict_line#*|})" ;;
        *) add_unread "ruleset" ;;
      esac
    fi
  fi

  wanted=$(wanted_merge "$repo")
  if ! held=$(gh api "repos/$OWNER/$repo" \
      --jq '"\(.allow_merge_commit) \(.allow_squash_merge) \(.allow_rebase_merge) \(.delete_branch_on_merge)"' 2>/dev/null) \
      || [[ "$held" == *null* ]]; then
    add_unread "merge settings"
  elif [ "$held" != "$wanted" ]; then
    [ "${held% *}" = "${wanted% *}" ] || add_diff "merge method not $(merge_method "$repo")-only"
    [ "${held##* }" = "${wanted##* }" ] || add_diff "branches kept after merge"
  fi

  if [ "$is_private" != "true" ]; then
    if ! out=$(DRY_RUN=1 secret_scanning "$repo" 2>/dev/null); then add_unread "secret scanning"
    elif [ -n "$out" ]; then add_diff "secret scanning off"; fi
  fi
  if [ "$is_fork" != "true" ]; then
    if ! out=$(DRY_RUN=1 workflow_token "$repo" 2>/dev/null); then add_unread "workflow token"
    elif [ -n "$out" ]; then add_diff "workflow token not read-only"; fi
  fi
}

report_findings() {
  local repos repo is_private is_fork total=0 unread=0 count=0 names=""
  # A failed list ends the run here (set -e): no verdict.
  repos=$(gh repo list "$OWNER" --limit 200 --no-archived --json name,isPrivate,isFork \
    --jq '.[] | "\(.name) \(.isPrivate) \(.isFork)"')
  if [ -z "$repos" ]; then echo "github-config-findings: no repos listed" >&2; return 1; fi

  while IFS=" " read -r repo is_private is_fork; do
    ((total++)) || true
    repo_differences "$repo" "$is_private" "$is_fork"
    if [ -n "$REPO_UNREAD" ]; then
      echo "github-config-findings: $repo: cannot read $REPO_UNREAD" >&2
      ((unread++)) || true
    fi
    [ -n "$REPO_DIFF" ] || continue
    echo "github-config-findings: $repo: $REPO_DIFF" >&2
    ((count++)) || true
    names="${names:+$names, }$repo ($REPO_DIFF)"
  done <<< "$repos"

  if [ "$count" -eq 0 ]; then
    [ "$unread" -lt "$total" ] || return 1
    return 0
  fi
  # What to do comes first: it must survive the factory's cut.
  jq -cn --argjson n "$count" \
    --arg e "make github-config applies what tightens; what would loosen is one Errand to the owner. All: make github-config-findings. $names" \
    '{key:"github-settings",repo:"dotfiles",figure:{value:$n,unit:"repos"},fixed:{op:"<=",value:0},evidence:$e}' \
    | sed 's/^/FACTORY-FINDING /'
}

if [ "$FINDINGS" = "1" ]; then
  report_findings
  exit
fi

echo ""
echo "  GitHub Config — $OWNER"
[ "$DRY_RUN" = "1" ] && echo "  DRY RUN — no changes will be made"
[ "$TIGHTEN_ONLY" = "1" ] && echo "  TIGHTEN-ONLY — writes only what adds or strengthens protection"
echo ""

repos=$(gh repo list "$OWNER" \
  --limit 200 \
  --no-archived \
  --json name,isPrivate,isFork \
  --jq '.[] | "\(.name) \(.isPrivate) \(.isFork)"')

total=$(echo "$repos" | wc -l | xargs)
echo "  Found $total non-archived repos"
echo ""

ok=0
failed=0
skipped=0

while IFS=" " read -r repo is_private is_fork; do
  if [ "$DRY_RUN" = "1" ]; then
    if [ "$is_private" = "true" ]; then
      echo "  [dry] $OWNER/$repo — PRIVATE (no ruleset; free-tier gap, hook only)"
      security_settings "$repo" "$is_private" "$is_fork"
    else
      sel=$(choose_tier "$repo"); tier="${sel%%|*}"; reason="${sel#*|}"
      echo "  [dry] $OWNER/$repo — $(printf '%s' "$tier" | tr '[:lower:]' '[:upper:]') ($reason)"
      if [ "$TIGHTEN_ONLY" = "1" ]; then
        file=$(tier_file "$tier")
        verdict_line=$(classify_ruleset "$repo" "$file")
        echo "         ${verdict_line%%|*}: ${verdict_line#*|}"
        case "${verdict_line%%|*}" in same|tighten) ;; *) ((skipped++)) || true; continue ;; esac
      fi
      security_settings "$repo" "$is_private" "$is_fork"
    fi
    continue
  fi

  echo "  → $OWNER/$repo"

  if [ "$is_private" = "true" ]; then
    echo "    ⚠ private repo — server-side protection needs GitHub Pro (free-tier gap)"
    echo "    · solo here, so OK; Claude hook still blocks your pushes if PR-required"
    ((ok++)) || true
  else
    sel=$(choose_tier "$repo"); tier="${sel%%|*}"; reason="${sel#*|}"
    file=$(tier_file "$tier")
    verdict="tighten"; verdict_reasons=""
    if [ "$TIGHTEN_ONLY" = "1" ]; then
      verdict_line=$(classify_ruleset "$repo" "$file")
      verdict="${verdict_line%%|*}"; verdict_reasons="${verdict_line#*|}"
    fi
    if [ "$verdict" = "same" ]; then
      echo "    · ${tier} ruleset already as wanted"
      ((ok++)) || true
    elif [ "$verdict" != "tighten" ]; then
      echo "    ✗ SKIPPED — ${verdict}: ${verdict_reasons}" >&2
      ((skipped++)) || true
      continue
    elif apply_ruleset "$repo" "$file"; then
      echo "    ✓ ${tier} ruleset ($reason)"
      ((ok++)) || true
    else
      echo "    ✗ ${tier} ruleset failed" >&2
      ((failed++)) || true
    fi
  fi

  # Apply merge strategy regardless of protection method
  method=$(merge_method "$repo")
  read -r allow_merge allow_squash allow_rebase delete_branch <<< "$(wanted_merge "$repo")"
  if gh api "repos/$OWNER/$repo" -X PATCH \
      --field allow_merge_commit="$allow_merge" \
      --field allow_squash_merge="$allow_squash" \
      --field allow_rebase_merge="$allow_rebase" \
      --field delete_branch_on_merge="$delete_branch" \
      --silent 2>/dev/null; then
    echo "    ✓ ${method}-only merge, auto-delete branches"
  else
    echo "    ✗ merge settings update failed" >&2
  fi

  security_settings "$repo" "$is_private" "$is_fork"

done <<< "$repos"

echo ""
if [ "$TIGHTEN_ONLY" = "1" ]; then
  echo "  Done: $ok configured, $failed failed, $skipped skipped"
else
  echo "  Done: $ok configured, $failed failed"
fi
echo ""
if [ "$skipped" -gt 0 ]; then
  echo "  $skipped repo(s) skipped: applying the wanted state would loosen protection or cannot be compared." >&2
  echo "  That is the owner's \`make github-config\` by hand. A factory lead raises an Errand" >&2
  echo "  (\`factory errand raise … --need hands\`) naming the repos above; it never edits around this." >&2
  echo "" >&2
  exit 3
fi
