# Aliases and one-liners

# Shell
alias sz="source ~/.zshrc"                                # reload config
alias zh="awk '/OPENSPEC:END/{f=1;next} f&&/^for /{exit} f&&/^#/{sub(/^# ?/,\"\");print}' ~/.zshrc"  # print this help

# Git
alias gback="git reset --soft HEAD~1"                     # undo last commit, keep changes staged

# SSH
alias homelab="ssh homelab"
alias vps="ssh vps"

# Local dev proxy
alias caddy-reload='caddy reload --config "$(brew --prefix)/etc/Caddyfile"'

# Apps
# Tailscale: the App Store build (MacBook) keeps its CLI inside the app bundle; the
# mini runs the brew tailscaled whose CLI is already on PATH. Same resolution as
# scripts/lib/tailscale-cli.sh, so a machine without the bundle gets no alias.
[[ -x /Applications/Tailscale.app/Contents/MacOS/Tailscale ]] && alias tailscale="/Applications/Tailscale.app/Contents/MacOS/Tailscale"
# zed [path | repo | repo/branch | host:/abs/path]: a local path opens locally; anything
# else is looked up on the mini (repos under ~/SourceRoot and ~/IuRoot, worktrees under
# their worktrees/ dir) and opened over Zed's SSH remoting.
zed() {
  local arg="${1:-.}" host="${REMOTE_DEV_HOST:-mini}" dir
  if [[ -e "$arg" ]]; then /opt/homebrew/bin/zed "$arg"; return; fi
  if [[ "$arg" == *:/* ]]; then /opt/homebrew/bin/zed "ssh://${arg%%:*}${arg#*:}"; return; fi
  dir=$(ssh "$host" "for d in ~/SourceRoot/${(q)arg} ~/IuRoot/${(q)arg} ~/SourceRoot/worktrees/${(q)arg} ~/IuRoot/worktrees/${(q)arg} ~/.herdr/worktrees/${(q)arg}; do [ -d \"\$d\" ] && { echo \"\$d\"; exit 0; }; done; exit 1") \
    || { echo "zed: no '$arg' here or on $host (rd repos lists them)" >&2; return 1; }
  /opt/homebrew/bin/zed "ssh://$host$dir"
}

# y: yazi, and the shell follows the directory it quits in (q; Q quits without moving)
y() {
  local tmp cwd
  tmp="$(mktemp -t yazi-cwd.XXXXXX)"
  command yazi "$@" --cwd-file="$tmp"
  IFS= read -r -d '' cwd < "$tmp"
  [[ "$cwd" != "$PWD" && -d "$cwd" ]] && builtin cd -- "$cwd"
  command rm -f -- "$tmp"
}

# 1Password backup
alias opbackup="~/SourceRoot/dotfiles/scripts/backup-1password.py"

# IU (work)
alias start-iu-fe="~/IuRoot/epos-tool-athena/bash/start-frontends.sh"
alias sync-iu-db="~/IuRoot/epos-tool-athena/bash/sync-dev-db.sh"

# AWS SSO (IU IDSS) — aws-login [Dev|Non-Prod|Prod|Shared], default Non-Prod; exports AWS_PROFILE
aws-login() {
  local env="${1:-Non-Prod}"
  local profile="aws.CP.IDSS.${env}"
  aws sso login --profile "$profile" || return 1
  export AWS_PROFILE="$profile"
  echo "AWS_PROFILE=$AWS_PROFILE"
}

# Node
alias npmplease="rm -rf node_modules/ && rm -f package-lock.json && npm install"
