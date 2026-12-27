#!/usr/bin/env bash
# claude-launcher.test.sh — regression harness for the `claude` shell function and the account
# marker contract (config/zsh/claude-auth.zsh + claude.zsh, remote-dev.sh pick_account + the hc spawn env).
#
# Hermetic: HOME/XDG_CONFIG_HOME are scratch dirs, `claude`, `claude-account`, `secrets-run`,
# `ps`, `nc` and (for rd) a fake `hc` are stubs. The stub `claude-account pick` appends one line per call to a pick
# log, so "one pick-log line per spawn" is counted, not argued. Never starts a real agent.
#
# Usage: scripts/claude-launcher.test.sh   (exit 0 = all pass)

set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ZDIR="$HERE/../config/zsh"
AUTH="$ZDIR/claude-auth.zsh"
LAUNCH="$ZDIR/claude.zsh"
RD="$HERE/remote-dev.sh"
MCPDIR="$(cd "$HERE/../config/mcp" && pwd -P)"

pass=0
fail=0
ok()   { printf '  \033[32mok\033[0m   %s\n' "$1"; pass=$((pass + 1)); }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$1"; [[ -n "${2:-}" ]] && printf '         %s\n' "$2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1" "expected [$2] got [$3]"; fi; }
assert_contains() { case "$3" in *"$2"*) ok "$1" ;; *) bad "$1" "[$3] does not contain [$2]" ;; esac; }
assert_not_contains() { case "$3" in *"$2"*) bad "$1" "[$3] contains [$2]" ;; *) ok "$1" ;; esac; }

command -v zsh >/dev/null || { echo "✗ zsh not found"; exit 2; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/claude-launcher-test.XXXXXX")" || exit 2
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/home" "$TMP/xdg/secrets" "$TMP/work"
ME="$TMP/home/.claude-me" # the registry's `me` dir, relative to the scratch HOME
PICKS="$TMP/picks"; CALLS="$TMP/calls"

cat > "$TMP/bin/claude" <<'EOF'
#!/usr/bin/env bash
if [[ ${1-} == auth ]]; then
  if [[ ${STUB_LOGGED_IN:-1} == 1 ]]; then echo '{"loggedIn": true}'; else echo '{"loggedIn": false}'; fi
  exit 0
fi
echo "RAN cfg=${CLAUDE_CONFIG_DIR-unset} picked=${CLAUDE_ACCOUNT_PICKED-unset} tok=${CLAUDE_CODE_OAUTH_TOKEN:+set} reason=${CLAUDE_ACCOUNT_REASON-unset} mcpallow=${CLAUDE_MCP_ALLOW-unset} ftok=${FACTORY_TOKEN-unset} args=$*"
EOF
cat > "$TMP/bin/claude-account" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$STUB_CALLS"
case ${1-} in
  pick)
    lane=""; why=0
    while (( $# )); do [[ $1 == --lane ]] && lane=$2; [[ $1 == --why ]] && why=1; shift; done
    echo "$lane" >> "$STUB_PICKS"
    [[ -n ${STUB_PICK_ERR-} ]] && echo "$STUB_PICK_ERR" >&2
    [[ -n ${STUB_PICK_SILENT-} ]] && exit "${STUB_PICK_RC:-1}"
    echo "${STUB_PICK_LINE:-unset CLAUDE_CONFIG_DIR}"
    (( why )) && echo "# picked=${STUB_PICK_ID:-iu} reason=${STUB_PICK_REASON:-test} stale=false"
    exit "${STUB_PICK_RC:-0}" ;;
  latest) [[ -n ${STUB_LATEST-} ]] && { echo "$STUB_LATEST"; exit 0; }; exit 1 ;;
  session) [[ -n ${STUB_SESSION-} ]] && { echo "$STUB_SESSION"; exit 0; }; exit 1 ;;
  fable) [[ -n ${STUB_FABLE_FAIL-} ]] && exit 1; echo "${STUB_FABLE:-me2}" ;;
  env) case $2 in me) echo "export CLAUDE_CONFIG_DIR='$HOME/.claude-me'" ;; me2) echo "export CLAUDE_CONFIG_DIR='$HOME/.claude-me2'" ;; iu) echo "unset CLAUDE_CONFIG_DIR" ;; *) exit 1 ;; esac ;;
esac
EOF
cat > "$TMP/bin/secrets-run" <<'EOF'
#!/usr/bin/env bash
case ${2-} in
  *FACTORY_ORCHESTRATOR_TOKEN) [[ -n ${STUB_NO_ORCH-} ]] && exit 1; echo "orch-token" ;;
  *) echo "stub-token" ;;
esac
EOF
chmod +x "$TMP/bin/"*

# The harness may itself run inside a picked session: scrub everything the contract reads.
unset FACTORY_TOKEN FACTORY_SESSION FACTORY_ROLE CLAUDE_CONFIG_DIR CLAUDE_ACCOUNT_PICKED CLAUDE_ACCOUNT_REASON USAGE_LANE USAGE_PURPOSE CLAUDE_CODE_OAUTH_TOKEN ANTHROPIC_AUTH_TOKEN ANTHROPIC_API_KEY
export STUB_PICKS="$PICKS" STUB_CALLS="$CALLS"

reset() { : > "$PICKS"; : > "$CALLS"; }
picks() { wc -l < "$PICKS" | tr -d ' '; }
# Run a snippet in a scratch zsh. $1 = interactive|plain, $2 = snippet; extra env via the caller's `env`-style prefix.
zrun() {
  local mode=$1 snippet=$2 flags=-fc
  [[ $mode == interactive ]] && flags=-fic
  ( cd "${ZCWD:-$TMP/work}" && HOME="$TMP/home" XDG_CONFIG_HOME="$TMP/xdg" PATH="$TMP/bin:$PATH" \
      zsh $flags "source '$AUTH'; source '$LAUNCH'; $snippet" 2>&1 )
}
echo "not-cache" > "$TMP/xdg/secrets/backend"

echo "bare claude, marker unset"
reset; out=$(STUB_PICK_LINE="export CLAUDE_CONFIG_DIR='$ME'" STUB_PICK_ID=me zrun interactive 'claude --dangerously-skip-permissions --model sonnet')
assert_contains "interactive claude runs on the picked account" "cfg=$ME picked=me" "$out"
assert_eq "exactly one pick" 1 "$(picks)"
assert_eq "default lane is interactive" interactive "$(head -1 "$PICKS")"

reset; out=$(USAGE_LANE=wave zrun interactive 'claude')
assert_eq "USAGE_LANE becomes the pick lane" wave "$(head -1 "$PICKS")"
assert_contains "iu pick is marked as chosen" "cfg=unset picked=iu" "$out"

echo "marker set -> no pick"
reset; out=$(CLAUDE_ACCOUNT_PICKED=iu zrun interactive 'claude --foo')
assert_eq "marker iu (CLAUDE_CONFIG_DIR unset): no pick" 0 "$(picks)"
assert_contains "marker survives into the binary" "cfg=unset picked=iu" "$out"
reset; out=$(CLAUDE_ACCOUNT_PICKED=me CLAUDE_CONFIG_DIR=$ME zrun interactive 'claude --foo')
assert_eq "marker me: no pick" 0 "$(picks)"
assert_contains "pane dir untouched" "cfg=$ME picked=me" "$out"

echo "stale marker (inconsistent with CLAUDE_CONFIG_DIR) is ignored"
reset; out=$(CLAUDE_ACCOUNT_PICKED=me zrun interactive 'claude --foo')
assert_eq "marker me + CLAUDE_CONFIG_DIR unset: picks" 1 "$(picks)"
reset; out=$(CLAUDE_ACCOUNT_PICKED=iu CLAUDE_CONFIG_DIR=$ME zrun interactive 'claude --foo')
assert_eq "marker iu + a me dir: picks" 1 "$(picks)"
reset; out=$(CLAUDE_ACCOUNT_PICKED=nobody zrun interactive 'claude --foo')
assert_eq "marker for an unregistered id: picks" 1 "$(picks)"
reset; out=$(CLAUDE_ACCOUNT_PICKED=me CLAUDE_CONFIG_DIR=$ME/ zrun interactive 'claude --foo')
assert_eq "marker me + trailing-slash dir: still consistent, no pick" 0 "$(picks)"

echo "resume pins the session's account"
for form in '--resume 1234-abcd' '-r 1234-abcd' '--resume=1234-abcd'; do
  reset; out=$(STUB_SESSION=me zrun interactive "claude $form")
  assert_contains "claude $form -> session account" "cfg=$ME picked=me" "$out"
  assert_eq "claude $form: no pick" 0 "$(picks)"
done
reset; out=$(zrun interactive 'claude --resume 1234-abcd')
assert_eq "unknown session falls through to the pick" 1 "$(picks)"

echo "--continue pins to the account of the newest session in the cwd"
for form in '--continue' '-c'; do
  reset; out=$(STUB_LATEST=1234-abcd STUB_SESSION=me zrun interactive "claude $form")
  assert_contains "claude $form -> newest session's account" "cfg=$ME picked=me" "$out"
  assert_eq "claude $form: no pick" 0 "$(picks)"
  assert_contains "claude $form looked up the cwd's session" "/work" "$(grep '^latest' "$CALLS")"
done
reset; out=$(STUB_LATEST=1234-abcd STUB_SESSION=me zrun interactive 'c -c')
assert_contains "c -c pins too" "cfg=$ME picked=me" "$out"
assert_eq "c -c: no pick" 0 "$(picks)"
reset; out=$(STUB_SESSION=me zrun interactive 'claude --continue')
assert_eq "--continue without a known session falls through to the pick" 1 "$(picks)"

echo "--continue looks the session up by the physical cwd, not a symlinked \$PWD"
ln -s "$TMP/work" "$TMP/link"
phys=$(cd -P "$TMP/work" && pwd)
reset; out=$(ZCWD="$TMP/link" STUB_LATEST=1234-abcd STUB_SESSION=me zrun interactive 'claude --continue')
assert_contains "symlinked cwd: still pinned to the session's account" "cfg=$ME picked=me" "$out"
assert_eq "symlinked cwd: latest got the resolved path" "latest $phys" "$(grep '^latest' "$CALLS")"

echo "untouched invocations"
reset; out=$(zrun plain 'claude --foo')
assert_contains "non-interactive shell runs the binary as-is" "cfg=unset picked=unset" "$out"
assert_eq "non-interactive shell: no pick" 0 "$(picks)"
for args in '-p "reply ok"' '--version' 'mcp list' 'auth status' '--bg'; do
  reset; zrun interactive "claude $args" >/dev/null
  assert_eq "interactive claude $args: no pick" 0 "$(picks)"
done

echo "routing reason (CLAUDE_ACCOUNT_REASON, read by the statusline)"
reset; out=$(STUB_PICK_LINE="export CLAUDE_CONFIG_DIR='$ME'" STUB_PICK_ID=me STUB_PICK_REASON=pace zrun interactive 'claude --foo')
assert_contains "bare claude exports the picker's reason" "picked=me tok= reason=pace" "$out"
reset; out=$(STUB_PICK_LINE="export CLAUDE_CONFIG_DIR='$ME'" STUB_PICK_ID=me STUB_PICK_REASON=home zrun interactive 'c --foo')
assert_contains "c exports the picker's reason" "picked=me tok= reason=home" "$out"
echo "no repo MCP server: every launcher passes --strict-mcp-config"
for l in c ch cs cf; do
  reset; out=$(zrun interactive "$l")
  assert_contains "$l passes --strict-mcp-config" "--dangerously-skip-permissions --strict-mcp-config" "$out"
done
echo "--mcp admits a named server from config/mcp/, nothing else"
for l in c ch cs cf; do
  reset; out=$(zrun interactive "$l")
  assert_not_contains "$l without --mcp: no --mcp-config" "--mcp-config" "$out"
  assert_contains "$l without --mcp: no CLAUDE_MCP_ALLOW" "mcpallow=unset" "$out"
done
reset; out=$(zrun interactive 'c --mcp onepagelove')
assert_contains "--mcp onepagelove: --mcp-config beside --strict-mcp-config" "--strict-mcp-config --mcp-config $MCPDIR/onepagelove.json" "$out"
assert_eq "--mcp onepagelove: one --mcp-config" 1 "$(grep -o -e '--mcp-config' <<<"$out" | wc -l | tr -d ' ')"
assert_contains "--mcp onepagelove: CLAUDE_MCP_ALLOW reaches the child" "mcpallow=onepagelove" "$out"
reset; out=$(zrun interactive 'cf --mcp onepagelove,paper')
assert_contains "--mcp a,b: one --mcp-config per name" "--mcp-config $MCPDIR/onepagelove.json --mcp-config $MCPDIR/paper.json" "$out"
assert_contains "--mcp a,b: CLAUDE_MCP_ALLOW lists both" "mcpallow=onepagelove,paper" "$out"
reset; out=$(zrun interactive 'cs --mcp=paper'); assert_contains "--mcp=name works" "--mcp-config $MCPDIR/paper.json" "$out"
reset; out=$(CLAUDE_MCP_ALLOW=stale zrun interactive 'c'); assert_contains "a parent's CLAUDE_MCP_ALLOW never leaks" "mcpallow=unset" "$out"
reset; out=$(zrun interactive 'c --mcp nope; echo rc=$?')
assert_contains "--mcp nope exits 2" "rc=2" "$out"
assert_contains "--mcp nope lists onepagelove" "onepagelove" "$out"
assert_contains "--mcp nope lists paper" "paper" "$out"
assert_not_contains "--mcp nope starts nothing" "RAN" "$out"
assert_eq "--mcp nope: no pick" 0 "$(picks)"
reset; out=$(zrun interactive 'c --mcp onepagelove --mcp paper')
assert_contains "a repeated --mcp adds, never replaces" "mcpallow=onepagelove,paper" "$out"
reset; out=$(zrun interactive "c --mcp ''; echo rc=\$?")
assert_contains "an empty --mcp exits 2" "rc=2" "$out"
assert_not_contains "an empty --mcp starts nothing" "RAN" "$out"
reset; out=$(zrun interactive 'c --mcp ../mcp/paper; echo rc=$?')
assert_contains "a path is no name" "rc=2" "$out"
echo "per-model default effort (config/claude-effort.json)"
reset; out=$(zrun interactive 'cs')
assert_contains "cs: Sonnet runs at medium" "--effort medium" "$out"
reset; out=$(zrun interactive 'cf')
assert_contains "cf: Fable runs at medium" "--effort medium" "$out"
reset; out=$(zrun interactive 'c')
assert_contains "c: the default model (Opus/Fable) runs at medium" "--effort medium" "$out"
reset; out=$(zrun interactive 'cs --effort low')
assert_not_contains "an explicit --effort wins" "--effort medium" "$out"
reset; out=$(zrun interactive 'claude --model sonnet')
assert_contains "bare claude --model sonnet: medium" "--effort medium" "$out"
reset; out=$(zrun interactive 'claude --model haiku')
assert_not_contains "an unlisted family gets no flag" "--effort" "$out"
reset; out=$(zrun interactive 'c --account me')
assert_contains "forced account: reason forced" "reason=forced" "$out"
reset; out=$(STUB_SESSION=me zrun interactive 'c --resume 1234-abcd')
assert_contains "session-pinned account: reason resume" "reason=resume" "$out"
reset; out=$(STUB_PICK_RC=4 zrun interactive 'c')
assert_contains "registry error: the picker's reason (registry-error in production) passes through" "reason=test" "$out"
reset; out=$(CLAUDE_ACCOUNT_REASON=stale zrun interactive 'c --account iu')
assert_contains "a reason from a parent never leaks into a new choice" "reason=forced" "$out"
reset; out=$(CLAUDE_ACCOUNT_PICKED=me CLAUDE_CONFIG_DIR=$ME CLAUDE_ACCOUNT_REASON=pace zrun interactive 'claude --foo')
assert_contains "valid marker: no re-pick, reason inherited" "picked=me tok= reason=pace" "$out"

echo "c / cs / cf set the marker, never pick twice"
reset; out=$(STUB_PICK_LINE="export CLAUDE_CONFIG_DIR='$ME'" STUB_PICK_ID=me zrun interactive 'c --foo')
assert_eq "c: exactly one pick" 1 "$(picks)"
assert_contains "c: binary sees account and marker" "cfg=$ME picked=me" "$out"
assert_eq "c: lane interactive" interactive "$(head -1 "$PICKS")"
reset; out=$(zrun interactive 'cs')
assert_contains "cs pins the model" "--model sonnet" "$out"
assert_contains "cs on an iu pick: marker iu" "picked=iu" "$out"
assert_eq "cs: exactly one pick" 1 "$(picks)"
reset; out=$(zrun interactive 'cf')
assert_eq "cf: never picks" 0 "$(picks)"
assert_contains "cf: the registry's Fable account" "cfg=$TMP/home/.claude-me2 picked=me2" "$out"
reset; out=$(STUB_FABLE=iu zrun interactive 'cf')
assert_contains "cf: Fable mode off -> the default account" "cfg=unset picked=iu" "$out"
reset; out=$(STUB_FABLE_FAIL=1 zrun interactive 'cf')
assert_contains "cf: a failing CLI falls back to iu" "cfg=unset picked=iu" "$out"
assert_contains "cf pins the model" "--model fable" "$out"
reset; out=$(zrun interactive 'cf --account me')
assert_contains "cf --account me: an explicit account still wins" "cfg=$ME picked=me" "$out"
reset; out=$(zrun interactive 'c --account me')
assert_eq "c --account me: no pick" 0 "$(picks)"
assert_contains "c --account me: forced account + marker" "cfg=$ME picked=me" "$out"
reset; out=$(STUB_SESSION=me zrun interactive 'c --resume 1234-abcd')
assert_eq "c --resume pins: no pick" 0 "$(picks)"
assert_contains "c --resume pin" "cfg=$ME picked=me" "$out"
reset; out=$(STUB_PICK_RC=4 zrun interactive 'c')
assert_contains "registry error warns" "registry unreadable" "$out"
assert_contains "registry error still launches on iu" "cfg=unset picked=iu" "$out"
reset; out=$(STUB_PICK_SILENT=1 STUB_PICK_RC=2 zrun interactive 'c')
assert_contains "crashing picker (silent): says so" "account picker failed (rc=2) - launching on iu" "$out"
assert_contains "crashing picker still launches on iu" "cfg=unset picked=iu" "$out"
reset; out=$(STUB_PICK_LINE="garbage" STUB_PICK_RC=127 zrun interactive 'claude')
assert_contains "garbage answer from the picker: says so" "account picker failed (rc=127)" "$out"
assert_contains "bare claude stays non-blocking" "cfg=unset picked=iu" "$out"
reset; out=$(STUB_PICK_LINE=spill STUB_PICK_RC=3 zrun interactive 'claude')
case $out in *"picker failed"*) bad "spill is an answer, not a failure" "$out" ;; *) ok "spill is silent, launches on iu" ;; esac
reset; out=$(CLAUDE_CODE_OAUTH_TOKEN=leak STUB_PICK_LINE="export CLAUDE_CONFIG_DIR='$ME'" STUB_PICK_ID=me zrun interactive 'c')
case $out in *tok=set*) bad "me pick must not inherit the IU token" "$out" ;; *) ok "me pick strips CLAUDE_CODE_OAUTH_TOKEN" ;; esac

echo "rd spawn: one pick-log line (rd work -> pick_account -> hc terminal.run env -> the agent's claude)"
# The real `rd work` against a fake hc (remote-dev-fake-hc.sh: a fake core, never a real one). The core starts the argv's
# claude directly, with exactly the spawn's `env`, so the replay runs the stub binary with that env and nothing else.
S="$TMP/home/SourceRoot"; HCSTATE="$TMP/hcstate"
mkdir -p "$S/dotfiles/scripts" "$S/myrepo/.git" "$TMP/home/.local/bin" "$HCSTATE"
printf '#!/usr/bin/env bash\nexit 0\n' > "$S/dotfiles/scripts/claude-pretrust.sh"
cp "$HERE/remote-dev-fake-hc.sh" "$TMP/home/.local/bin/hc"
chmod +x "$S/dotfiles/scripts/claude-pretrust.sh" "$TMP/home/.local/bin/hc"
# a launchd-born core exists (lib/core-up.sh's first half) unless $STATE/no_core exists; PS_BIN keeps the real ps out
printf '#!/usr/bin/env bash\n[ -f "${STATE:-/nonexistent}/no_core" ] || echo "    1 /x/Herdr Core.app/Contents/MacOS/herdr-core --hc-launchd /tmp/hc-launchd-1/ready"\n' >"$TMP/bin/ps"; chmod +x "$TMP/bin/ps"; export PS_BIN="$TMP/bin/ps"
# the core's socket answers (lib/core-up.sh's second half; no real nc may probe a socket)
printf '#!/usr/bin/env bash\n[ ! -f "${STATE:-/nonexistent}/sock_down" ]\n' >"$TMP/bin/nc"; chmod +x "$TMP/bin/nc"
rd_spawn() { # $1 = pick line, $2 = id
  reset
  rm -rf "${HCSTATE:?}"/*; echo '[]' > "$HCSTATE/terminals.json"
  echo cache > "$TMP/xdg/secrets/backend"
  HOME="$TMP/home" XDG_CONFIG_HOME="$TMP/xdg" PATH="$TMP/bin:$PATH" STATE="$HCSTATE" RD_NO_FACTORY=1 \
    STUB_PICK_LINE="$1" STUB_PICK_ID="$2" bash "$RD" work myrepo "task" >/dev/null 2>&1
  echo "not-cache" > "$TMP/xdg/secrets/backend"
}
for case_ in "export CLAUDE_CONFIG_DIR='$ME':me" "unset CLAUDE_CONFIG_DIR:iu"; do
  line=${case_%:*}; id=${case_##*:}
  rd_spawn "$line" "$id"
  spawn_env=$(sed -n 1p "$HCSTATE/runs.jsonl" | jq -r '.env')
  assert_eq "the spawn env carries the marker ($id)" "$id" "$(jq -r '.CLAUDE_ACCOUNT_PICKED // "missing"' <<<"$spawn_env")"
  assert_eq "the spawn env carries the routing reason ($id)" test "$(jq -r '.CLAUDE_ACCOUNT_REASON // "missing"' <<<"$spawn_env")"
  assert_eq "the spawn env carries no lane tag: work is an owner's own tab ($id)" missing "$(jq -r '.USAGE_LANE // "missing"' <<<"$spawn_env")"
  if [[ $id == iu ]]; then
    assert_eq "iu: CLAUDE_CONFIG_DIR absent from the spawn env, not empty" false "$(jq -r 'has("CLAUDE_CONFIG_DIR")' <<<"$spawn_env")"
  else
    assert_eq "$id: CLAUDE_CONFIG_DIR is the account's dir" "$ME" "$(jq -r '.CLAUDE_CONFIG_DIR // "missing"' <<<"$spawn_env")"
  fi
  # the core's terminal: the argv's claude, the spawn's env, nothing inherited from a picked session
  # shellcheck disable=SC2046
  out=$(cd "$TMP/work" && env -i HOME="$TMP/home" XDG_CONFIG_HOME="$TMP/xdg" PATH="$TMP/bin:$PATH" \
    $(jq -r 'to_entries[] | "\(.key)=\(.value)"' <<<"$spawn_env") claude 2>&1)
  assert_contains "rd terminal ($id): agent runs on the rd account" "picked=$id" "$out"
  assert_contains "rd terminal ($id): agent sees the reason" "reason=test" "$out"
  if [[ $id == iu ]]; then assert_contains "rd terminal ($id): no config dir" "cfg=unset" "$out"
  else assert_contains "rd terminal ($id): the account's config dir" "cfg=$ME" "$out"; fi
  assert_eq "rd terminal ($id): exactly ONE pick-log line (rd's), none from a wrapper" 1 "$(picks)"
  assert_eq "rd pick lane" interactive "$(head -1 "$PICKS")"
done

echo "USAGE_PURPOSE: the pick carries it; a held research launch starts nothing"
HELD="claude-account: short week, research is stopped"
reset; zrun interactive 'c' >/dev/null
assert_not_contains "without USAGE_PURPOSE: no --purpose" "--purpose" "$(cat "$CALLS")"
for l in c claude; do
  reset; out=$(USAGE_PURPOSE=research zrun interactive "$l")
  assert_contains "research $l: the pick says research" "--purpose research" "$(cat "$CALLS")"
  assert_contains "research $l: starts when an account has room" "RAN " "$out"
  assert_eq "research $l: exactly one pick" 1 "$(picks)"
done
reset; out=$(USAGE_PURPOSE=research CLAUDE_ACCOUNT_PICKED=iu zrun interactive 'claude')
assert_eq "research ignores an inherited marker and picks" 1 "$(picks)"
reset; out=$(USAGE_PURPOSE=research STUB_PICK_ERR="jq: parse error" STUB_PICK_LINE="export CLAUDE_CONFIG_DIR='$ME'" STUB_PICK_ID=me zrun interactive 'c')
assert_contains "research: foreign stderr noise does not move the account" "cfg=$ME picked=me" "$out"
for l in c claude 'c --account me' 'c --resume 1234-abcd' cf; do
  reset; out=$(USAGE_PURPOSE=research STUB_SESSION=me STUB_PICK_LINE=spill STUB_PICK_RC=3 STUB_PICK_ERR="$HELD" zrun interactive "$l; echo rc=\$?")
  assert_not_contains "held research '$l' starts nothing" "RAN " "$out"
  assert_contains "held research '$l' prints the picker's reason" "$HELD" "$out"
  assert_contains "held research '$l' exits 3" "rc=3" "$out"
done
reset; out=$(USAGE_PURPOSE=building STUB_PICK_LINE=spill STUB_PICK_RC=3 zrun interactive 'c')
assert_contains "another purpose keeps the default-account fallback" "cfg=unset picked=iu" "$out"

rd_research() { # extra env for the stub as KEY=VALUE words
  reset
  rm -rf "${HCSTATE:?}"/*; echo '[]' > "$HCSTATE/terminals.json"
  echo cache > "$TMP/xdg/secrets/backend"
  out=$(env HOME="$TMP/home" XDG_CONFIG_HOME="$TMP/xdg" PATH="$TMP/bin:$PATH" STATE="$HCSTATE" RD_NO_FACTORY=1 \
    USAGE_PURPOSE=research "$@" bash "$RD" work myrepo "task" 2>&1)
  echo "not-cache" > "$TMP/xdg/secrets/backend"
}
rd_research STUB_PICK_ID=me STUB_PICK_LINE="export CLAUDE_CONFIG_DIR='$ME'"
assert_contains "rd research: the pick says research" "--purpose research" "$(cat "$CALLS")"
assert_eq "rd research: the spawn env carries the purpose" research "$(sed -n 1p "$HCSTATE/runs.jsonl" | jq -r '.env.USAGE_PURPOSE // "missing"')"
rd_research STUB_PICK_LINE=spill STUB_PICK_RC=3 STUB_PICK_ERR="$HELD"
assert_contains "rd held research prints the picker's reason" "short week, research is stopped" "$out"
if [[ -s $HCSTATE/runs.jsonl ]]; then bad "rd held research starts nothing" "$out"; else ok "rd held research starts nothing"; fi

echo "mini token fallback composes with the pick (backend=cache)"
echo cache > "$TMP/xdg/secrets/backend"
reset; out=$(STUB_LOGGED_IN=0 zrun interactive 'claude --foo')
assert_contains "iu pick + dead keychain login: token injected" "cfg=unset picked=iu tok=set" "$out"
reset; out=$(STUB_LOGGED_IN=0 CLAUDE_ACCOUNT_PICKED=iu zrun interactive 'claude --foo')
assert_contains "marker iu + dead login: token injected, still no pick" "tok=set" "$out"
assert_eq "no pick" 0 "$(picks)"
reset; out=$(STUB_LOGGED_IN=1 zrun interactive 'claude --foo')
assert_contains "iu + live login: no token" "tok= " "$out"
reset; out=$(STUB_LOGGED_IN=0 STUB_PICK_LINE="export CLAUDE_CONFIG_DIR='$ME'" STUB_PICK_ID=me zrun interactive 'claude --foo')
assert_contains "me pick + dead login: hint, never the IU token" "no token fallback for this account" "$out"
case $out in *tok=set*) bad "me must never get the IU token" "$out" ;; *) ok "me never gets the IU token" ;; esac
reset; out=$(STUB_LOGGED_IN=0 zrun plain 'claude --foo')
assert_contains "non-interactive mini shell keeps the token fallback" "tok=set" "$out"
assert_eq "non-interactive mini shell: no pick" 0 "$(picks)"

echo "orchestrator session writes to the factory with its own token (backend=cache)"
reset; out=$(zrun interactive 'claude --foo')
assert_contains "interactive session start gets the orchestrator token" "ftok=orch-token" "$out"
reset; out=$(zrun interactive 'c --foo')
assert_contains "c gets it too" "ftok=orch-token" "$out"
reset; out=$(zrun interactive 'claude --foo >/dev/null; print -r -- "shell:${FACTORY_TOKEN-unset}"')
assert_contains "the interactive shell's own environment stays clean" "shell:unset" "$out"
reset; out=$(FACTORY_TOKEN=lead-token zrun interactive 'claude --foo')
assert_contains "a set FACTORY_TOKEN (a lead, an explicit choice) wins" "ftok=lead-token" "$out"
reset; out=$(FACTORY_SESSION=w1 zrun interactive 'claude --foo')
assert_contains "a factory session (rd work pane) is not the orchestrator" "ftok=unset" "$out"
reset; out=$(FACTORY_ROLE=lead zrun interactive 'claude --foo')
assert_contains "a factory role is not the orchestrator" "ftok=unset" "$out"
reset; out=$(STUB_NO_ORCH=1 zrun interactive 'claude --foo')
assert_contains "ref absent from the cache: no token, the session still starts" "ftok=unset" "$out"
reset; out=$(zrun plain 'claude --foo')
assert_contains "non-interactive shell is not the orchestrator" "ftok=unset" "$out"
reset; out=$(zrun interactive 'claude mcp list')
assert_contains "a subcommand is not a session start" "ftok=unset" "$out"
echo "not-cache" > "$TMP/xdg/secrets/backend"
reset; out=$(zrun interactive 'claude --foo')
assert_contains "off the dev host (MacBook): nothing resolved" "ftok=unset" "$out"

echo "the line hc-resume types keeps the session's account and principal (backend=cache)"
echo cache > "$TMP/xdg/secrets/backend"
RESUME_ID=1234abcd-0000-0000-0000-000000000000
resume_line() { # $1 = the jk.claude.config label, $2 = the jk.claude.mcp label, empty = none
  HOME="$TMP/home" bun -e 'const [mod, id, dir, mcp] = process.argv.slice(1); const { resumeLine } = await import(mod); console.log(resumeLine({ "jk.claude.session": id, "jk.claude.config": dir, "jk.claude.mcp": mcp }))' \
    "$HERE/hc-resume.ts" "$RESUME_ID" "$1" "${2-}"
}
for case_ in ":unset:iu" "$ME:$ME:me"; do
  IFS=: read -r label cfg id <<<"$case_"
  line=$(resume_line "$label")
  # a shell that already carries another account's dir: the line must still land on the session's
  reset; out=$(CLAUDE_CONFIG_DIR="$TMP/home/.claude-me2" zrun interactive "$line")
  assert_contains "resume ($id): account and marker" "cfg=$cfg picked=$id" "$out"
  assert_contains "resume ($id): orchestrator token" "ftok=orch-token" "$out"
  assert_contains "resume ($id): resumes the session" "--resume $RESUME_ID" "$out"
  assert_eq "resume ($id): no pick" 0 "$(picks)"
done
# every launch form hands the MCP names on: the resumed session relabels its terminal from them
for label in "" "$ME" "$TMP/home/.claude-unregistered"; do
  line=$(resume_line "$label" onepagelove,paper)
  reset; out=$(zrun interactive "$line")
  assert_contains "resume (config [${label##*/}]): claude receives CLAUDE_MCP_ALLOW" "mcpallow=onepagelove,paper" "$out"
done
reset; out=$(zrun interactive "env -u CLAUDE_CONFIG_DIR claude --resume $RESUME_ID")
assert_contains "the env line passes the function by: no token" "ftok=unset" "$out"
echo "not-cache" > "$TMP/xdg/secrets/backend"

echo "oc telemetry resource attributes, per machine"
mkdir -p "$TMP/home/.agent-workflows/data"
echo "oc=oc-door-token" > "$TMP/home/.agent-workflows/data/door-tokens"
echo cache > "$TMP/xdg/secrets/backend"
out=$(zrun plain '_oc_env')
assert_contains "oc on the mini: prod, the opencode namespace, host.name=mini" "OTEL_RESOURCE_ATTRIBUTES=service.namespace=opencode,deployment.environment.name=prod,host.name=mini" "$out"
echo op > "$TMP/xdg/secrets/backend"
out=$(zrun plain '_oc_env')
assert_contains "oc on the MacBook: host.name=macbook" "OTEL_RESOURCE_ATTRIBUTES=service.namespace=opencode,deployment.environment.name=prod,host.name=macbook" "$out"
echo not-cache > "$TMP/xdg/secrets/backend"
out=$(zrun plain '_oc_env')
assert_contains "oc with no known machine: prod and the namespace stay" "OTEL_RESOURCE_ATTRIBUTES=service.namespace=opencode,deployment.environment.name=prod" "$out"
assert_not_contains "oc with no known machine: host.name is omitted" "host.name" "$out"

echo
if (( fail )); then printf '\033[31m%d failed\033[0m, %d passed\n' "$fail" "$pass"; exit 1; fi
printf '\033[32mall %d passed\033[0m\n' "$pass"
