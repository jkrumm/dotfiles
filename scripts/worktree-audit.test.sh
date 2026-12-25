#!/bin/bash
# Hermetic suite for worktree-audit.sh's verdicts: a temp root with one repo and one linked worktree per case.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$TMP"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com

pass=0; fail=0
assert_eq() { if [ "$2" = "$3" ]; then echo "  ok  $1"; pass=$((pass + 1)); else echo "  FAIL $1 (expected [$2], got [$3])"; fail=$((fail + 1)); fi; }

repo="$TMP/root/repo"
git init -q -b master "$repo"
# A tracked file: without one git has no index entry to refresh, so a plain status never rewrites the index.
echo x > "$repo/tracked"
git -C "$repo" add tracked
git -C "$repo" commit -q -m init
git -C "$repo" update-ref refs/remotes/origin/master HEAD

# add <dir> <branch>: a linked worktree outside the root
add() { git -C "$repo" worktree add -q -b "$2" "$TMP/wt/$1" master; }
# age <dir>: index and HEAD last touched long ago
age() { local g; g=$(git -C "$TMP/wt/$1" rev-parse --absolute-git-dir); touch -t 202001010000 "$g/index" "$g/HEAD"; }

add fresh fresh
add old old; touch -t 202001010000 "$TMP/wt/old/tracked"; age old
add dirty dirty; echo x > "$TMP/wt/dirty/untracked"; age dirty
add locked locked; git -C "$repo" worktree lock "$TMP/wt/locked"; age locked
add factory-1-1 lead; age factory-1-1
add bybranch factory/2-1; age bybranch
add noindex noindex; age noindex; rm "$(git -C "$TMP/wt/noindex" rev-parse --absolute-git-dir)/index"

out=$(WORKTREE_ROOTS="$TMP/root" bash "$HERE/worktree-audit.sh")
# row <dir>: verdict and reason
row() { printf '%s\n' "$out" | grep "/wt/$1 " | sed -E 's/.*(SAFE|KEEP) +/\1 /'; }

assert_eq "a fresh clean worktree stays" "KEEP touched < 2 days" "$(row fresh)"
assert_eq "an old merged one is safe" "SAFE clean, merged" "$(row old)"
assert_eq "a dirty one stays" "KEEP dirty" "$(row dirty)"
assert_eq "a locked one stays" "KEEP locked" "$(row locked)"
assert_eq "an old factory-1-1 directory stays" "KEEP factory" "$(row factory-1-1)"
assert_eq "an old factory/2-1 branch stays" "KEEP factory" "$(row bybranch)"
assert_eq "an unreadable age stays" "KEEP touched < 2 days" "$(row noindex)"
assert_eq "only the safe one is measured" 1 "$(printf '%s\n' "$out" | grep '/wt/' | grep -vcE ' - +[^ ]+ +[0-9?-]+ +KEEP')"

# the audit must not renew the age it reads: a second run agrees
WORKTREE_ROOTS="$TMP/root" bash "$HERE/worktree-audit.sh" --prune >/dev/null
assert_eq "--prune removes the old merged one" no "$([ -d "$TMP/wt/old" ] && echo yes || echo no)"
left=""
for d in fresh dirty locked factory-1-1 bybranch noindex; do [ -d "$TMP/wt/$d" ] && left="$left $d"; done
assert_eq "--prune keeps the rest" " fresh dirty locked factory-1-1 bybranch noindex" "$left"

echo
if [ "$fail" -ne 0 ]; then echo "$fail failed, $pass passed"; exit 1; fi
echo "all $pass passed"
