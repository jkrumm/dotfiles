#!/usr/bin/env bash
# door-token.sh <caller> <op-ref>: keep the `<caller>=<token>` line of the inference gateway's door-token file equal to the
# value the secret store holds (agent-workflows docs/gateway.md, "Callers and attribution"). Other lines are never touched,
# no token is printed or passed on argv. The gateway reads the file at start: agent-workflows `make deploy` restarts it.
set -euo pipefail
umask 077

caller=$1
ref=$2
file=${AGW_DOOR_CALLERS_FILE:-$HOME/.agent-workflows/data/door-tokens}

# agent-workflows creates the file with its own callers, so it is never created here.
if [[ ! -f $file || -L $file ]]; then
  echo "    ! $file is missing (agent-workflows \`make deploy\` creates it): no door token for $caller yet"
  exit 0
fi
token=$(secrets-run read "$ref")
[[ $token =~ ^[A-Za-z0-9]{32,}$ ]] || { echo "    ✗ $ref is not a door token (32+ letters and digits)" >&2; exit 1; }
# Done only when the caller has exactly one line and it is this one: a leftover second line is rewritten away.
if [[ $(grep -c "^[[:space:]]*${caller}[[:space:]]*=" "$file" || true) == 1 ]] && grep -qxF -f <(printf '%s=%s\n' "$caller" "$token") "$file"; then
  exit 0
fi

tmp=$(mktemp "$file.XXXXXX")
trap 'rm -f "$tmp"' EXIT
# grep exits 1 when the caller's line was the only one; 2 is a read error and must not replace the file.
grep -v "^[[:space:]]*${caller}[[:space:]]*=" "$file" >"$tmp" || [[ $? == 1 ]]
printf '%s=%s\n' "$caller" "$token" >>"$tmp"
mv -f "$tmp" "$file"
echo "    ✓ $caller door token written; the gateway reads it at its next start: make -C ~/SourceRoot/agent-workflows deploy"
