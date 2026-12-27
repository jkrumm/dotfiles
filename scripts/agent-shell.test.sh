#!/bin/bash
# Hermetic suite for what an agent's shell gets: the agent-shells block of
# ~/.zshenv (make _setup-zshenv) and the gh() wrapper of config/zsh/secrets.zsh.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/home/.config/gh-iu" "$TMP/home/.config/secrets" "$TMP/work"
: >"$TMP/home/.config/secrets/backend"
printf '#!/bin/sh\necho "dir=${GH_CONFIG_DIR:-} ai=${AI_AGENT:-} cc=${CLAUDECODE:-} oc=${OPENCODE:-} args=$*"\nexit 3\n' >"$TMP/bin/gh"
chmod +x "$TMP/bin/gh"
: >"$TMP/home/.config/gh-iu/hosts.yml"
fails=0

check() { # name, wanted, got
  if [[ "$3" == "$2" ]]; then echo "  ok: $1"; else
    echo "  FAIL: $1"; echo "    wanted: $2"; echo "    got:    $3"; fails=1
  fi
}

# A copy: the real Makefile refuses a host write from a linked worktree.
mkdir -p "$TMP/repo/scripts" && cp "$ROOT/Makefile" "$TMP/repo/" && cp "$ROOT/scripts/deploy-guard.sh" "$TMP/repo/scripts/" && git init -q "$TMP/repo"
make -s -C "$TMP/repo" _setup-zshenv HOME="$TMP/home" >/dev/null
make -s -C "$TMP/repo" _setup-zshenv HOME="$TMP/home" >/dev/null
check "setup writes the agent block once" 1 "$(grep -cF '>>> dotfiles: agent shells >>>' "$TMP/home/.zshenv")"

shell() { env -i HOME="$TMP/home" ZDOTDIR="$TMP/home" PATH=/usr/bin:/bin "$@"; }
check "agent shell passes an unmatched pattern on" "$TMP/no*such" "$(shell CLAUDECODE=1 zsh -c "echo $TMP/no*such" 2>&1)"
check "owner's shell still refuses it" "zsh:1: no matches found: $TMP/no*such" "$(shell zsh -c "echo $TMP/no*such" 2>&1)"
shell zsh -c exit
check "the block leaves a zero status" 0 "$?"

# gh(): agent variables as given, the stub gh reports what reached it.
run() { # env assignments..., --, gh arguments...
  local -a envs=()
  while [[ "$1" != -- ]]; do envs+=("$1"); shift; done
  shift
  env -i HOME="$TMP/home" PATH="$TMP/bin:/usr/bin:/bin" ${envs[@]+"${envs[@]}"} zsh -f -c \
    'cd "$1" && . "$2" && shift 2 && gh "$@"' zsh "$TMP/work" "$ROOT/config/zsh/secrets.zsh" "$@" 2>&1
}
A=(CLAUDECODE=1 AI_AGENT=a OPENCODE=1)
check "a plain call keeps the agent variables" "dir= ai=a cc=1 oc=1 args=pr view 1" "$(run "${A[@]}" -- pr view 1)"
check "--json blanks them" "dir= ai= cc= oc= args=pr view 1 --json number" "$(run "${A[@]}" -- pr view 1 --json number)"
check "--jq= blanks them" "dir= ai= cc= oc= args=run list --jq=.x" "$(run "${A[@]}" -- run list --jq=.x)"
check "gh api blanks them" "dir= ai= cc= oc= args=api repos/o/r/pulls/1" "$(run "${A[@]}" -- api repos/o/r/pulls/1)"
check "an agent's job log may hold colour codes" \
  "dir= ai= cc= oc= args=api repos/o/r/actions/jobs/1/logs --allow-escape-sequences" \
  "$(run "${A[@]}" -- api repos/o/r/actions/jobs/1/logs)"
check "the owner's job log call is unchanged" \
  "dir= ai= cc= oc= args=api repos/o/r/actions/jobs/1/logs" "$(run -- api repos/o/r/actions/jobs/1/logs)"
check "an IU argument picks the IU login" "dir=$TMP/home/.config/gh-iu ai= cc= oc= args=api repos/IU-Group-Engineering/x" \
  "$(run "${A[@]}" -- api repos/IU-Group-Engineering/x)"
check "an explicit GH_TOKEN wins" "dir= ai= cc= oc= args=repo view IU-Group-Engineering/x" \
  "$(run GH_TOKEN=t -- repo view IU-Group-Engineering/x)"
run -- pr list >/dev/null
check "gh's exit status comes through" 3 "$?"

exit "$fails"
