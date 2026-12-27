#!/usr/bin/env bash
# remote-dev-agents.test — `rd agents` on a busy host (fake `hc`, remote-dev-fake-hc.sh, and a fake `claude`). Property
# under test: listings far over the argv/env limit (about 1 MB) print every agent; and an app document that large still
# goes through `hc_rpc`.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/rd-agents-test.XXXXXX") || exit 1
trap 'rm -rf "$TMP"' EXIT
fails=0
ok()  { echo "  ✓ $1"; }
bad() { echo "  ✗ $1"; fails=$((fails + 1)); }

mkdir -p "$TMP/bin" "$TMP/state" "$TMP/home/.local/bin" "$TMP/xdg/secrets"
echo cache >"$TMP/xdg/secrets/backend"
cp "$HERE/remote-dev-fake-hc.sh" "$TMP/home/.local/bin/hc"
chmod +x "$TMP/home/.local/bin/hc"
# a launchd-born core exists (lib/core-up.sh's first half) unless $STATE/no_core exists; PS_BIN keeps the real ps out
printf '#!/usr/bin/env bash\n[ -f "${STATE:-/nonexistent}/no_core" ] || echo "    1 /x/Herdr Core.app/Contents/MacOS/herdr-core --hc-launchd /tmp/hc-launchd-1/ready"\n' >"$TMP/bin/ps"; chmod +x "$TMP/bin/ps"; export PS_BIN="$TMP/bin/ps"
# the core's socket answers (lib/core-up.sh's second half; no real nc may probe a socket)
printf '#!/usr/bin/env bash\n[ ! -f "${STATE:-/nonexistent}/sock_down" ] && [ ! -f "${STATE:-/nonexistent}/no_core" ]\n' >"$TMP/bin/nc"; chmod +x "$TMP/bin/nc"
# No real `factory` may answer (the mini has one in ~/.local/bin): drop every PATH dir that holds one.
clean_path=""; IFS=: read -ra dirs <<<"$PATH"
for d in "${dirs[@]}"; do [ -x "$d/factory" ] || clean_path+="${clean_path:+:}$d"; done
export PATH="$TMP/bin:$clean_path" STATE="$TMP/state" HOME="$TMP/home" XDG_CONFIG_HOME="$TMP/xdg"
unset RD_DRY_RUN


pad=$(printf '%4000s' '' | tr ' ' x)
jq -nc --arg p "$pad" '[range(600) | {address:"t\(.)",name:"hc-agent-\(.)",cwd:"/x",argv:["claude"],status:{state:"idle"},labels:{pad:$p}}]' >"$STATE/terminals.json"
jq -nc --arg p "$pad" '[range(600) | {kind:"background",sessionId:"\(10000000+.)-0000",name:"bg-\(.)",status:"idle",cwd:"/x",startedAt:0,pad:$p}]' >"$STATE/claude.json"
printf '#!/usr/bin/env bash\ncat "$STATE/claude.json"\n' >"$TMP/bin/claude"; chmod +x "$TMP/bin/claude"

echo "agents: listings over 2 MB print every agent"
for f in terminals claude; do
  (( $(wc -c <"$STATE/$f.json") > 2097152 )) && ok "$f listing is over 2 MB" || bad "$f listing is too small to prove anything"
done
out=$(bash "$HERE/remote-dev.sh" agents 2>"$TMP/err"); rc=$?
[ "$rc" -eq 0 ] && ok "exit 0" || bad "exit $rc: $(head -c 300 "$TMP/err")"
n=$(grep -c '^  hc  ' <<<"$out"); [ "$n" -eq 600 ] && ok "all 600 terminals" || bad "$n of 600 terminals"
n=$(grep -c '^  bg  ' <<<"$out"); [ "$n" -eq 600 ] && ok "all 600 background sessions" || bad "$n of 600 background sessions"

echo "doc: an app document over 2 MB is written whole"
jq -nc --arg p "$pad" '{value:{spaces:[range(600) | {id:"sp-\(.)",pad:$p,tabs:[]}]},version:1}' >"$STATE/doc.json"
# shellcheck disable=SC1091
( . "$HERE/remote-dev.sh"; hc_seed_space sp-new "$TMP" ) 2>"$TMP/err"
n=$(jq '.value.spaces | length' "$STATE/doc.json")
[ "$n" -eq 601 ] && ok "space added, the others kept" || bad "$n spaces, want 601: $(head -c 300 "$TMP/err")"

echo; [ "$fails" -eq 0 ] && echo "remote-dev-agents: all passed" || { echo "remote-dev-agents: $fails failed"; exit 1; }
