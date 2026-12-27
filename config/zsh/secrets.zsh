# Secrets — 1Password personal account (biometric / session token via op signin)

# 1Password SSH agent — required for op-ssh-sign (git commit signing) and SSH key auth.
# Skip inside an SSH session ($SSH_CONNECTION set) so a forwarded agent (ForwardAgent)
# wins — lets the always-on Mac mini do git/ssh with approval on the connecting
# machine's 1Password. Local + Screen Sharing sessions still use the local agent.
if [[ -z "$SSH_CONNECTION" ]]; then
  export SSH_AUTH_SOCK=~/Library/Group\ Containers/2BUA8C4S2C.com.1password/t/agent.sock
fi

# ANTHROPIC_* intentionally not exported — Claude Code would prefer API credits over subscription if set
# ──────────────────────────────────────────────────────────────────────────────
# 1Password account routing (workspace-aware, worktree-safe)
#
#   SourceRoot/  → tkrumm        (personal)
#   IuRoot/      → careerpartner (work)
#   elsewhere    → tkrumm        (default)
#
# Worktrees resolve to their main repo via `git rev-parse --git-common-dir`
# before matching, so a worktree placed outside the workspace still picks the
# right account.
# ──────────────────────────────────────────────────────────────────────────────

op_account_for_cwd() {
  local check repo_dir
  if check=$(git rev-parse --git-common-dir 2>/dev/null); then
    repo_dir=$(cd "$check/.." 2>/dev/null && pwd -P)
  fi
  : ${repo_dir:=$PWD}
  case "$repo_dir" in
    "$HOME/IuRoot"/*|"$HOME/IuRoot")         echo "careerpartner" ;;
    "$HOME/SourceRoot"/*|"$HOME/SourceRoot") echo "tkrumm" ;;
    *)                                       echo "tkrumm" ;;
  esac
}

# Convenience wrapper — invokes `op` with the workspace-appropriate account.
# Examples:
#   op_run vault list
#   op_run read "op://Private/foo/password"
#   op_run run --env-file=.env.tpl -- bun test
op_run() {
  command op --account "$(op_account_for_cwd)" "$@"
}

# GitHub CLI with the workspace's account: IuRoot (or any IU-Group-Engineering
# repo argument) uses the IU GitHub account logged in under ~/.config/gh-iu,
# everything else the personal default. An explicit GH_CONFIG_DIR or GH_TOKEN
# wins, and a machine without the IU login falls through to the default.
# For an agent, gh output must stay parseable: `--json`, `--jq` and `gh api` run
# with gh's agent variables blank (no `gh event listen` hint on stderr; a plain
# call keeps it), and a job log gets --allow-escape-sequences, which gh otherwise
# refuses for its colour codes.
# One-time login per machine:
#   GH_CONFIG_DIR=~/.config/gh-iu gh auth login --hostname github.com \
#     --git-protocol ssh --skip-ssh-key --web --insecure-storage --scopes read:org,workflow
gh() {
  local arg parsed=""
  local -a vars=() extra=()
  if [[ -z "${GH_CONFIG_DIR:-}${GH_TOKEN:-}" && -f "$HOME/.config/gh-iu/hosts.yml" ]] &&
     [[ "$(op_account_for_cwd)" == careerpartner || "$*" == *IU-Group-Engineering* ]]; then
    vars+=("GH_CONFIG_DIR=$HOME/.config/gh-iu")
  fi
  [[ "${1:-}" == api ]] && parsed=1
  for arg in "$@"; do
    case "$arg" in
      --json|--json=*|--jq|--jq=*) parsed=1 ;;
      */actions/jobs/*/logs|*/actions/jobs/*/logs\?*)
        [[ "$1" == api && -n "${CLAUDECODE:-}${AI_AGENT:-}${OPENCODE:-}" ]] && extra=(--allow-escape-sequences) ;;
    esac
  done
  # gh reads an empty variable as unset.
  [[ -n "$parsed" ]] && vars+=(AI_AGENT= CLAUDECODE= OPENCODE=)
  command env "${vars[@]}" gh "$@" "${extra[@]}"
}
