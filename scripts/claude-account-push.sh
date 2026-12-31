#!/usr/bin/env bash
# claude-account-push.sh — one ntfy message to the owner's phone from either machine: the registry's
# `host.push` command (docs/claude-accounts.md §Push). The mini posts on topic `factory`; the MacBook
# hands the message to the mini over ssh. A login notice ("Claude login <id> needs your approval (…")
# goes out once a day per machine, login and class; every other message every time. Every failure is soft: exit 0 and one line on stderr.
# The transport is the recipe of human-queue-notify-hook.sh. BASH 3.2.
#
# Usage: claude-account-push.sh <message>

set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/claude-login.sh
. "$HERE/lib/claude-login.sh"

# appended: a launchd or ssh caller has a bare PATH, and what is already on it wins
PATH="$PATH:/opt/homebrew/bin:$HOME/.local/bin"

soft() { echo "claude-account-push: $1" >&2; exit 0; }

# 300 characters, not bytes: a launchd or ssh caller has no locale of its own
cut_message() {
  local LC_ALL=en_US.UTF-8
  printf '%s' "${1:0:300}"
}

[[ -n "${1:-}" ]] || soft "no message"
message=$(cut_message "$1")

if [[ "$(login_local_machine)" != mini ]]; then
  # set by the hand-off below: a mini that does not know it is the mini must not call itself forever
  [[ -z "${CLAUDE_PUSH_RELAYED:-}" ]] || soft "relayed to a machine that is not the mini"
  registry="${CLAUDE_ACCOUNTS_REGISTRY:-$HERE/../config/claude-accounts.json}"
  peer=()
  while IFS= read -r word; do
    peer+=("$word")
  done < <(jq -r '.host.machines[] | select(.name == "macbook") | .peer.ssh[]' "$registry" 2>/dev/null)
  (( ${#peer[@]} )) || soft "no ssh peer for the mini in the registry"
  remote="CLAUDE_PUSH_RELAYED=1 bash \"\$HOME/SourceRoot/dotfiles/scripts/claude-account-push.sh\" $(login_shquote "$message")"
  out=$(ssh -o BatchMode=yes -o ConnectTimeout=8 "${peer[@]}" "$remote" 2>&1) || soft "ssh to the mini failed: ${out##*$'\n'}"
  [[ -z "$out" ]] || printf '%s\n' "${out##*$'\n'}" >&2
  exit 0
fi

# a login notice repeats every few hours until the login is renewed: once a day per machine, login and
# class (ends soon, or dead) is enough. The stamp holds the epoch seconds of the last sent one.
stamp=""
notice='^Claude login ([A-Za-z0-9_.@-]+) needs your approval \((.*)'
if [[ "$message" =~ $notice ]]; then
  origin=mini class=dead
  [[ -z "${CLAUDE_PUSH_RELAYED:-}" ]] || origin=macbook
  [[ "${BASH_REMATCH[2]}" != "login ends in"* ]] || class=soon
  stamp="${XDG_STATE_HOME:-$HOME/.local/state}/claude-account-push/$origin.${BASH_REMATCH[1]}.$class"
  last=$(cat "$stamp" 2>/dev/null) || last=""
  if [[ "$last" =~ ^[1-9][0-9]*$ ]]; then
    age=$(( $(date +%s) - last ))
    (( age < 0 || age >= 86400 )) || soft "already sent in the last day"
  fi
fi

token=$(secrets-run read op://common/ntfy/TOKEN 2>/dev/null) || token=""
[[ -n "$token" ]] || soft "no ntfy token"

# the server host is private and this repo is public: NTFY_URL, else the homelab repo's ntfy config
base="${NTFY_URL:-}"
config="${NTFY_CONFIG:-$HOME/SourceRoot/homelab/config/ntfy/server.yml}"
if [[ -z "$base" && -r "$config" ]]; then
  base=$(sed -n 's/^base-url:[[:space:]]*"\{0,1\}\([^"[:space:]]*\)"\{0,1\}[[:space:]]*$/\1/p' "$config" | head -1)
fi
[[ -n "$base" ]] || soft "no ntfy base URL"

# --data-raw: a message that starts with @ must not read a file
curl -fsS --max-time 10 -o /dev/null -X POST "${base%/}/factory" \
  -H "Authorization: Bearer $token" \
  -H "Title: Claude accounts" \
  -H "Priority: high" \
  --data-raw "$message" >/dev/null 2>&1 || soft "ntfy post failed"
if [[ -n "$stamp" ]]; then
  { mkdir -p "${stamp%/*}" && date +%s > "$stamp"; } 2>/dev/null || soft "sent, but no stamp written"
fi
exit 0
