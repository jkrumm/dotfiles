#!/usr/bin/env bash
# claude-relogin.test.sh — hermetic suite for claude-relogin.sh, claude-login-browser.sh and lib/claude-login.sh.
# ssh, open, hc, osascript, claude, claude-account, launchctl and lsof are PATH stubs that only record their
# argv: no real browser, dialog or login ever happens. A scratch HOME, registry and machine marker.
# Usage: scripts/claude-relogin.test.sh   (exit 0 = all pass)
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RELOGIN="$HERE/claude-relogin.sh"
BROWSER_SH="$HERE/claude-login-browser.sh"
pass=0; fail=0
ok()  { printf '  \033[32mok\033[0m   %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; [[ -n "${2:-}" ]] && printf '         %s\n' "$2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1" "expected [$2] got [$3]"; fi; }
assert_contains() { case "$3" in *"$2"*) ok "$1" ;; *) bad "$1" "[$3] does not contain [$2]" ;; esac; }
assert_not_contains() { case "$3" in *"$2"*) bad "$1" "[$3] unexpectedly contains [$2]" ;; *) ok "$1" ;; esac; }

command -v jq >/dev/null || { echo "✗ jq not found"; exit 2; }
TMP="$(mktemp -d "${TMPDIR:-/tmp}/claude-relogin-test.XXXXXX")" || exit 2
export TMPDIR="$TMP" # the script's result files land here and go with it
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT
mkdir -p "$TMP/bin" "$TMP/home" "$TMP/xdg/secrets"
export HOME="$TMP/home" XDG_CONFIG_HOME="$TMP/xdg" LOG="$TMP/calls"
unset CLAUDE_CONFIG_DIR ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN CLAUDE_CODE_OAUTH_TOKEN ANTHROPIC_BASE_URL BROWSER

cat > "$TMP/registry.json" <<JSON
{"accounts":{
 "iu":{"dir":null,"loginBrowser":"Google Chrome","enabled":true},
 "me":{"dir":"~/.claude-me","loginBrowser":"Helium","enabled":true},
 "nob":{"dir":"~/.claude-nob","enabled":true},
 "off":{"dir":"~/.claude-off","loginBrowser":"Helium","enabled":false}}}
JSON
export CLAUDE_ACCOUNTS_REGISTRY="$TMP/registry.json"

# ── stubs: record argv as `name[a][b]…`, behaviour by STUB_* env ───────────────────────────────
rec='l=${0##*/}; for a in "$@"; do l="$l[$a]"; done; printf "%s\n" "$l" >> "$LOG"'
mk() { printf '#!/bin/bash\n%s\n%s\n' "$rec" "$2" > "$TMP/bin/$1"; chmod +x "$TMP/bin/$1"; }
# The gate's verbs on the MacBook: login-forward (stdin app, port, URL; STUB_FWD ok|busy|down; "ok" answers "forwarded" and then
# holds until its stdin closes, like the real verb, and notes up/closed in fwd-state), in-use (STUB_INUSE, or the next line of
# STUB_INUSE_SEQ_FILE), login-code (stdin the account; STUB_CODE is what the dialog returns, empty = cancelled).
mk ssh 'case " $* " in
  *" open-url "*) cat >> "$TMP_DIR/ssh-open-stdin"; [ "${STUB_OPEN:-ok}" = fail ] && exit 1; exit 0 ;;
  *" notify "*) cat >> "$TMP_DIR/ssh-stdin"; exit 0 ;;
  *" login-forward "*) [ "${STUB_OPEN:-ok}" = fail ] && exit 1
    { IFS= read -r a; IFS= read -r p; IFS= read -r u; printf "%s\n%s\n%s\n" "$a" "$p" "$u" > "$TMP_DIR/ssh-fwd-stdin"; }
    case "${STUB_FWD:-ok}" in
      ok) echo forwarded; echo up > "$TMP_DIR/fwd-state"; cat > /dev/null; echo closed > "$TMP_DIR/fwd-state"; exit 0 ;;
      busy) echo "failed: port-busy"; exit 1 ;;
      *) exit 255 ;;
    esac ;;
  *" in-use "*) v="${STUB_INUSE:-active}"
    if [ -n "${STUB_INUSE_SEQ_FILE:-}" ] && [ -s "$STUB_INUSE_SEQ_FILE" ]; then v=$(head -1 "$STUB_INUSE_SEQ_FILE"); sed -i "" 1d "$STUB_INUSE_SEQ_FILE"; fi
    [ "$v" = fail ] && exit 255; echo "$v" ;;
  *" login-code "*) cat >> "$TMP_DIR/ssh-code-stdin"; if [ -n "${STUB_HOLD:-}" ]; then for _ in $(seq 1 300); do [ -e "$STUB_HOLD" ] && break; /bin/sleep 0.1; done; fi; [ "${STUB_OPEN:-ok}" = fail ] && exit 1; [ -n "${STUB_CODE:-}" ] || exit 1; echo "$STUB_CODE" ;;
  *) [ "${STUB_OPEN:-ok}" = fail ] && exit 1; exit 0 ;;
esac'
mk open '[ "${STUB_OPENBIN:-ok}" = fail ] && exit 1; exit 0'
# osascript reads its script on stdin: the kind (open/exists/close/notify) is what the case asserts on. "open" can play the
# interactive login that would run in that window (STUB_TERM_RESULT = the result file content it would write).
cat > "$TMP/bin/osascript" <<'STUB'
#!/bin/bash
body=$(cat); kind=other
case "$body" in
  *"do script"*) kind=open; echo "${STUB_WINID:-4242}"
    if [ -n "${STUB_TERM_SYMLINK:-}" ]; then f=$(printf '%s' "$2" | sed -nE "s/.*--result-file '([^']*)'.*/\1/p"); echo "ok 2027-01-01" > "$TMP_DIR/planted"; rm -f "$f"; ln -s "$TMP_DIR/planted" "$f"; fi
    if [ -n "${STUB_TERM_RESULT:-}" ]; then f=$(printf '%s' "$2" | sed -nE "s/.*--result-file '([^']*)'.*/\1/p"); [ -n "$f" ] && echo "$STUB_TERM_RESULT" > "$f"; fi ;;
  *"exists window"*) kind=exists; v="${STUB_WIN_EXISTS:-true}"
    if [ -n "${STUB_WIN_SEQ_FILE:-}" ] && [ -s "$STUB_WIN_SEQ_FILE" ]; then v=$(head -1 "$STUB_WIN_SEQ_FILE"); sed -i '' 1d "$STUB_WIN_SEQ_FILE"; fi
    case "$v" in error) printf 'osascript:exists-error\n' >> "$LOG"; exit 1 ;; garbage) echo "what?" ;; *) echo "$v" ;; esac ;;
  *"close (window"*) kind=close ;;
  *"display notification"*) kind=notify ;;
esac
printf 'osascript:%s' "$kind" >> "$LOG"; for a in "$@"; do printf "[%s]" "$a" >> "$LOG"; done; printf "\n" >> "$LOG"
STUB
chmod +x "$TMP/bin/osascript"
# The mini's core. connect: doc.get answers STUB_DOC_VALUE (JSON, default null), doc.set is recorded and accepted; run plays the
# login that would run in the terminal (STUB_PANE_RESULT -> its result file) and answers STUB_HC_ADDR; get answers by name:
# `relogin-*` is the pre-start check (STUB_HC_EXISTING: live|finished, default not found), anything else the watcher's probe
# (STUB_HC_GET: live default | finished | gone | fail | garbage).
cat > "$TMP/bin/hc" <<'STUB'
#!/bin/bash
# `send` carries the login's code: only its fact is recorded in the call log, the text goes to a file of its own
if [ "$1" = send ]; then printf '%s\n' "$*" > "$TMP_DIR/hc-send"; echo "hc[send]" >> "$LOG"; exit "${STUB_SEND_RC:-0}"; fi
printf 'hc' >> "$LOG"; for a in "$@"; do printf "[%s]" "$a" >> "$LOG"; done; printf "\n" >> "$LOG"
case "$1" in
  connect)
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      m=$(printf '%s' "$line" | jq -r .method); echo "rpc:$m" >> "$LOG"
      case "$m" in
        doc.get) [ "${STUB_DOC:-ok}" = fail ] && exit 1
                 # a document too large for the environment comes from a file
                 [ -n "${STUB_DOC_FILE:-}" ] && { printf '{"jsonrpc":"2.0","id":1,"result":{"value":'; cat "$STUB_DOC_FILE"; printf ',"version":7}}\n'; continue; }
                 printf '{"jsonrpc":"2.0","id":1,"result":{"value":%s,"version":7}}\n' "${STUB_DOC_VALUE:-null}" ;;
        doc.set) printf '%s' "$line" | jq -c .params >> "$TMP_DIR/doc-sets.jsonl"; echo '{"jsonrpc":"2.0","id":1,"result":{"version":8}}' ;;
      esac
    done ;;
  run)
    [ -e "$TMP_DIR/state/me.relogin-url" ] && echo marker-present >> "$LOG"
    [ "${STUB_HC_RUN:-ok}" = fail ] && { echo "boom" >&2; exit 1; }
    if [ -n "${STUB_PANE_RESULT:-}" ]; then f=$(printf '%s' "${!#}" | sed -nE "s/.*--result-file '([^']*)'.*/\1/p"); [ -z "$f" ] || echo "$STUB_PANE_RESULT" > "$f"; fi
    echo "{\"address\":\"${STUB_HC_ADDR:-t9}\",\"name\":\"x\",\"state\":\"live\"}" ;;
  kill) touch "$TMP_DIR/hc-killed" ;;
  get)
    case "$2" in
      relogin-*) [ -e "$TMP_DIR/hc-killed" ] && [ "${STUB_HC_STUCK:-0}" != 1 ] && exit 3
                 case "${STUB_HC_EXISTING:-none}" in none) exit 3 ;; *) echo "{\"address\":\"t5\",\"state\":\"$STUB_HC_EXISTING\"}" ;; esac ;;
      *) case "${STUB_HC_GET:-live}" in
           gone) exit 3 ;; fail) printf 'hc:get-error\n' >> "$LOG"; exit 1 ;; garbage) echo "not json" ;;
           finished) echo '{"address":"t9","state":"finished"}' ;;
           *) echo '{"address":"t9","state":"live"}' ;;
         esac ;;
    esac ;;
esac
STUB
chmod +x "$TMP/bin/hc"
mk claude 'echo x >> "$TMP_DIR/claude.runs"; [ "${STUB_CLAUDE_BROWSER:-0}" = 1 ] && "$BROWSER" "$STUB_URL"; [ -n "${STUB_CLAUDE_OUT:-}" ] && echo "$STUB_CLAUDE_OUT"; echo $$ > "$TMP_DIR/claude.pid"; [ "${STUB_CLAUDE_HANG:-0}" = 1 ] && exec sleep 30; [ "${STUB_CLAUDE_HANG:-0}" = trap ] && { trap "" TERM; exec /bin/sleep 30; }; echo "ENV cfg=${CLAUDE_CONFIG_DIR-unset} browser=${BROWSER-unset} acc=${CLAUDE_LOGIN_ACCOUNT-unset} machine=${CLAUDE_LOGIN_MACHINE-unset} key=${ANTHROPIC_API_KEY-unset} tok=${CLAUDE_CODE_OAUTH_TOKEN-unset}" >> "$LOG"; exit "${STUB_LOGIN_RC:-0}"'
# expiry --json answers STUB_EXPIRY_BEFORE until the claude stub has run since the last reset(), then STUB_EXPIRY_AFTER
# (epoch ms; "none" = the Keychain item is unreadable: refresh_expires_at null; "fail" = the CLI itself fails). The default login moves forward 30 days.
mk claude-account 'case "$1 $2" in
  "expiry --json") if [ -e "$TMP_DIR/claude.runs" ]; then ms=${STUB_EXPIRY_AFTER:-1798761600000}; else ms=${STUB_EXPIRY_BEFORE:-1796169600000}; fi
    [ "$ms" = none ] && ms=null
    [ "$ms" = fail ] && exit 1
    echo "{\"accounts\":[{\"id\":\"me\",\"refresh_expires_at\":$ms},{\"id\":\"iu\",\"refresh_expires_at\":$ms}]}" ;;
  usage*|expiry*) echo "me max5x usage-line"; echo "iu max20x usage-line" ;;
esac; exit 0'
# Time compression: every `sleep` the scripts and stubs reach lasts 15% of its nominal seconds. The scripts count their waits
# in whole nominal seconds (POLL_S, idle, grace), so a window keeps its meaning and the suite runs ~6x faster.
# The TERM-ignoring claude stub hangs for a real 30 s: a compressed hang ends before the watchdog on a loaded host.
cat > "$TMP/bin/sleep" <<'STUB'
#!/bin/bash
v=${1%%.*}; f=${1#*.}; [ "$f" = "$1" ] && f=0   # whole seconds and one decimal (0.5) are all the scripts use
ms=$(( (${v:-0} * 10 + ${f:0:1}) * 15 ))
exec /bin/sleep "$((ms / 1000)).$(printf %03d $((ms % 1000)))"
STUB
chmod +x "$TMP/bin/sleep"
# `launchctl …` answers `managername`
mk launchctl 'echo "${STUB_SESSION:-Aqua}"'
# lib/core-up.sh's ps (PS_BIN): a launchd-born core by default; STUB_CORE="not running" shows a client-started stray instead
mk ps 'if [ "${STUB_CORE:-running}" = running ]; then echo "    1 /x/Herdr Core.app/Contents/MacOS/herdr-core --hc-launchd /tmp/hc-launchd-1/ready"; else echo "  4242 /x/Herdr Core.app/Contents/MacOS/herdr-core serve"; fi'
# the core's socket answers (lib/core-up.sh's second half) unless STUB_SOCK=down
mk nc '[ "${STUB_SOCK:-up}" = up ]'
# the gate's ioreg (it runs in-process for a MacBook's own --ask): STUB_IDLE_NS input idle time, STUB_LOCKED=1 a locked screen
cat > "$TMP/bin/ioreg" <<'STUB'
#!/bin/bash
case "$*" in
  *IOHIDSystem*) echo "    | |   \"HIDIdleTime\" = ${STUB_IDLE_NS:-1000000000}" ;;
  *) if [ "${STUB_LOCKED:-0}" = 1 ]; then echo "<dict><key>CGSSessionScreenIsLocked</key><true/></dict>"; else echo "<dict><key>CGSSessionScreenIsLocked</key><false/></dict>"; fi ;;
esac
STUB
chmod +x "$TMP/bin/ioreg"
export IUMAC_GATE_IOREG="$TMP/bin/ioreg" CLAUDE_RELOGIN_ASK_POLL_S=1 CLAUDE_RELOGIN_ASK_MAX_WAIT_S=4
export TMP_DIR="$TMP" PATH="$TMP/bin:$PATH" PS_BIN="$TMP/bin/ps"
mkdir -p "$TMP/space-repo"; export CLAUDE_RELOGIN_SPACE_DIR="$TMP/space-repo"
export CLAUDE_LOGIN_MSG_FILE="$TMP/msgs" CLAUDE_RELOGIN_STATE_DIR="$TMP/state"
# The idle watchdog is long (30 s real) so a loaded host never kills a healthy stub; the cases that hang set it to 6.
# workers run inline (never a stray detached process), no waits, a scratch log
export CLAUDE_RELOGIN_FOREGROUND=1 CLAUDE_RELOGIN_POLL_S=1 CLAUDE_RELOGIN_CLOSE_DELAY_S=0 CLAUDE_RELOGIN_BG_IDLE_S=200 CLAUDE_RELOGIN_LOG="$TMP/relogin.log" CLAUDE_RELOGIN_ABSENT_N=2 CLAUDE_RELOGIN_MAX_WAIT_S=4 CLAUDE_RELOGIN_TERM_GRACE_S=1
# Safety net: every external command the scripts reach must be one of our stubs, never the real hc/ssh/claude.
for c in ssh open hc osascript claude claude-account launchctl nc; do
  [[ "$(PATH="$PATH:$HOME/.local/bin:/opt/homebrew/bin" command -v "$c")" == "$TMP/bin/$c" ]] || { echo "✗ $c does not resolve to the test stub"; exit 2; }
done
as() { printf '%s' "$([[ $1 == mini ]] && echo cache || echo op)" > "$TMP/xdg/secrets/backend"; }
reset() { : > "$LOG"; : > "$TMP/msgs"; rm -rf "$TMP/hc-killed" "$TMP/ssh-stdin" "$TMP/ssh-open-stdin" "$TMP/ssh-fwd-stdin" "$TMP/ssh-code-stdin" "$TMP/hc-send" "$TMP/fwd-state" "$TMP/claude.runs" "$TMP/doc-sets.jsonl" "$TMP/state" "$TMP/dialog-release"; find "$TMP" -name '*.dialog-pid' -delete 2>/dev/null; }
# The code dialog and the forward hold their own background processes: wait until they have ended (their pid files are gone)
wait_dialog() { local _; for _ in $(seq 1 60); do [[ -z "$(find "$TMP" -name '*.dialog-pid' 2>/dev/null)" ]] && return 0; sleep 1; done; }
wait_for() { local _; for _ in $(seq 1 60); do [[ "$(cat "$1" 2>/dev/null)" == "$2" ]] && return 0; sleep 1; done; return 1; }
calls() { grep -v -e "^launchctl\[print\]" -e "^nc\[" "$LOG"; }

URL='https://claude.ai/oauth/authorize?code=true&client_id=abc&response_type=code&redirect_uri=http%3A%2F%2Flocalhost%3A58876%2Fcallback&scope=org%3Acreate_api_key+user%3Aprofile&state=x%y'

# ── lib: the code-paste URL, quoting, browser choice ─────────────────────────────────────────────
# shellcheck source=lib/claude-login.sh
source "$HERE/lib/claude-login.sh"
echo "code-paste URL"
PASTE='https://claude.ai/oauth/authorize?code=true&client_id=abc&response_type=code&redirect_uri=https%3A%2F%2Fplatform.claude.com%2Foauth%2Fcode%2Fcallback&scope=org%3Acreate_api_key+user%3Aprofile&state=x%y'
assert_eq "percent-encoded loopback redirect_uri becomes the code page, the rest is untouched" "$PASTE" "$(login_paste_url "$URL")"
assert_eq "raw loopback redirect_uri in the middle" 'https://x/a?code=true&redirect_uri=https%3A%2F%2Fplatform.claude.com%2Foauth%2Fcode%2Fcallback&c=d' "$(login_paste_url 'https://x/a?code=true&redirect_uri=http://localhost:4242/callback&c=d')"
assert_eq "127.0.0.1 and lower-case hex escapes, redirect_uri last" 'https://x/a?code=true&redirect_uri=https%3A%2F%2Fplatform.claude.com%2Foauth%2Fcode%2Fcallback' "$(login_paste_url 'https://x/a?code=true&redirect_uri=http%3a%2f%2f127.0.0.1%3a7001%2fcallback')"
assert_eq "already the code page: unchanged" "$PASTE" "$(login_paste_url "$PASTE")"
assert_contains "code=true is added when the CLI left it out" "&code=true" "$(login_paste_url 'https://x/a?redirect_uri=http%3A%2F%2Flocalhost%3A1%2Fcallback')"
assert_eq "an evil host is not rewritten into anything" 'https://x/a?code=true&redirect_uri=http%3A%2F%2Fevil.example%3A1%2Fcb' "$(login_paste_url 'https://x/a?code=true&redirect_uri=http%3A%2F%2Fevil.example%3A1%2Fcb')"

echo "quoting"
q=$(login_shquote "$URL")
assert_eq "URL round-trips through a shell word" "$URL" "$(eval "printf %s $q")"
q=$(login_shquote "it's a \"test\" \$HOME \`x\` & y")
assert_eq "quotes, \$, backticks and & survive" "it's a \"test\" \$HOME \`x\` & y" "$(eval "printf %s $q")"

echo "per-account browser"
assert_eq "iu -> Google Chrome" "Google Chrome" "$(login_browser_for "$CLAUDE_ACCOUNTS_REGISTRY" iu)"
assert_eq "me -> Helium" "Helium" "$(login_browser_for "$CLAUDE_ACCOUNTS_REGISTRY" me)"
assert_eq "no loginBrowser -> empty" "" "$(login_browser_for "$CLAUDE_ACCOUNTS_REGISTRY" nob)"
assert_eq "unknown account -> empty" "" "$(login_browser_for "$CLAUDE_ACCOUNTS_REGISTRY" nobody)"

echo "browser lookup fails distinctly on an unusable registry"
login_browser_for "$TMP/missing.json" me >/dev/null 2>&1; assert_eq "missing registry: rc 2" 2 "$?"
echo '{"accounts":' > "$TMP/broken.json"
login_browser_for "$TMP/broken.json" me >/dev/null 2>&1; assert_eq "malformed registry: rc 2" 2 "$?"
login_browser_for "$CLAUDE_ACCOUNTS_REGISTRY" nobody >/dev/null 2>&1; assert_eq "unknown account: rc 3" 3 "$?"
( export PATH=/nonexistent; login_browser_for "$CLAUDE_ACCOUNTS_REGISTRY" me >/dev/null 2>&1 ); assert_eq "jq missing: rc 2" 2 "$?"
login_browser_for "$CLAUDE_ACCOUNTS_REGISTRY" nob >/dev/null 2>&1; assert_eq "account without loginBrowser: rc 0 (empty is a real answer)" 0 "$?"

# ── helper ──────────────────────────────────────────────────────────────────────────────────────
echo "helper on the MacBook"
reset
CLAUDE_LOGIN_ACCOUNT=me CLAUDE_LOGIN_MACHINE=macbook bash "$BROWSER_SH" "$URL"; rc=$?
assert_eq "rc 0" 0 "$rc"
assert_eq "open -a Helium <url>, argv intact" "open[-a][Helium][$URL]" "$(calls)"
reset; CLAUDE_LOGIN_ACCOUNT=iu CLAUDE_LOGIN_MACHINE=macbook bash "$BROWSER_SH" "$URL"
assert_eq "iu opens in Google Chrome" "open[-a][Google Chrome][$URL]" "$(calls)"
reset; CLAUDE_LOGIN_ACCOUNT=nob CLAUDE_LOGIN_MACHINE=macbook bash "$BROWSER_SH" "$URL"
assert_eq "no loginBrowser: plain open <url>" "open[$URL]" "$(calls)"
assert_contains "...and it says so" "system default browser" "$(cat "$TMP/msgs")"
reset; bash "$BROWSER_SH" "$URL"
assert_contains "no account at all: default browser, says so" "no CLAUDE_LOGIN_ACCOUNT" "$(cat "$TMP/msgs")"
bash "$BROWSER_SH" >/dev/null 2>&1; assert_eq "no URL: usage error" 2 "$?"

echo "helper on the mini: the callback port is forwarded, the original URL is opened, nothing is pasted"
reset; export CLAUDE_LOGIN_URL_FILE="$TMP/approval-url"; rm -f "$CLAUDE_LOGIN_URL_FILE"; : > "$CLAUDE_LOGIN_URL_FILE"
CLAUDE_LOGIN_ACCOUNT=iu CLAUDE_LOGIN_MACHINE=mini bash "$BROWSER_SH" "$URL"; rc=$?
assert_eq "rc 0" 0 "$rc"
assert_eq "two ssh calls: login-forward and notify (no open-url, no code page)" "ssh[-o][BatchMode=yes][-o][ConnectTimeout=8][iumac][login-forward]|ssh[-o][BatchMode=yes][-o][ConnectTimeout=8][iumac][notify]" "$(calls | paste -sd'|' -)"
assert_eq "login-forward stdin: the app, the port of the redirect_uri, the ORIGINAL URL" "Google Chrome|58876|$URL" "$(paste -sd'|' "$TMP/ssh-fwd-stdin")"
assert_eq "the original URL is kept for a repeated trigger" "$URL" "$(cat "$CLAUDE_LOGIN_URL_FILE")"
assert_eq "the notification says to approve and that nothing is pasted" "Claude login iu|Approve in Google Chrome: the approval page is open and the login finishes by itself." "$(paste -sd'|' "$TMP/ssh-stdin")"
assert_contains "the terminal says nothing is pasted" "there is nothing to paste" "$(cat "$TMP/msgs")"
assert_eq "no code dialog, nothing sent to the terminal" "0/no" "$(grep -c 'login-code' "$LOG")/$([[ -e "$TMP/hc-send" ]] && echo yes || echo no)"
assert_eq "the forward is up while the login's marker file exists" "up" "$(cat "$TMP/fwd-state")"
sleep 3
assert_eq "...and still up a while later" "up" "$(cat "$TMP/fwd-state")"
rm -f "$CLAUDE_LOGIN_URL_FILE"
wait_for "$TMP/fwd-state" closed; assert_eq "...closed once the marker file is gone (the login is over)" "closed" "$(cat "$TMP/fwd-state")"
reset; : > "$CLAUDE_LOGIN_URL_FILE"; CLAUDE_LOGIN_ACCOUNT=me CLAUDE_LOGIN_MACHINE=mini bash "$BROWSER_SH" "$URL"
assert_eq "me: Helium" "Helium|58876|$URL" "$(paste -sd'|' "$TMP/ssh-fwd-stdin")"
rm -f "$CLAUDE_LOGIN_URL_FILE"; wait_for "$TMP/fwd-state" closed
reset; : > "$CLAUDE_LOGIN_URL_FILE"; CLAUDE_LOGIN_ACCOUNT=nob CLAUDE_LOGIN_MACHINE=mini bash "$BROWSER_SH" "$URL"
assert_eq "no loginBrowser: the default browser (empty app line)" "|58876|$URL" "$(paste -sd'|' "$TMP/ssh-fwd-stdin")"
rm -f "$CLAUDE_LOGIN_URL_FILE"; wait_for "$TMP/fwd-state" closed

echo "helper on the mini: the forward cannot be opened, the code goes into a dialog on the MacBook"
reset; : > "$CLAUDE_LOGIN_URL_FILE"
STUB_FWD=busy STUB_CODE='abcdef123456#zzstate99' CLAUDE_LOGIN_ACCOUNT=iu CLAUDE_LOGIN_MACHINE=mini CLAUDE_LOGIN_TERMINAL=relogin-iu bash "$BROWSER_SH" "$URL"; rc=$?
wait_dialog
assert_eq "rc 0: the fallback is the flow" 0 "$rc"
assert_eq "ssh calls: login-forward (refused), open-url, notify, login-code" "login-forward|open-url|notify|login-code" "$(calls | grep '^ssh' | sed -E 's/.*\]\[iumac\]\[([a-z-]+)\].*/\1/' | paste -sd'|' -)"
assert_eq "open-url stdin: the app, then the code-paste URL (not the localhost one)" "Google Chrome|$PASTE" "$(paste -sd'|' "$TMP/ssh-open-stdin")"
assert_eq "the code-paste URL is kept for a repeated trigger" "$PASTE" "$(cat "$CLAUDE_LOGIN_URL_FILE")"
assert_contains "the terminal says why" "could not forward the callback port to this machine (port-busy)" "$(cat "$TMP/msgs")"
assert_contains "...and where the code goes" "into the dialog on the MacBook" "$(cat "$TMP/msgs")"
assert_contains "the notification points at the dialog, not at a terminal" "paste the code the page shows into the dialog on this MacBook." "$(cat "$TMP/ssh-stdin")"
assert_eq "the dialog is asked for this account" "iu" "$(cat "$TMP/ssh-code-stdin")"
assert_eq "what was typed reaches the login prompt: hc send into the login terminal" "send --force relogin-iu abcdef123456#zzstate99" "$(cat "$TMP/hc-send")"
for f in "$LOG" "$TMP/msgs" "$TMP/ssh-stdin" "$TMP/ssh-open-stdin" "$CLAUDE_RELOGIN_LOG"; do
  case "$(cat "$f" 2>/dev/null)" in *abcdef123456*|*zzstate99*) bad "the code is in $f" ;; *) ok "the code is in no log or message: ${f##*/}" ;; esac
done
reset; : > "$CLAUDE_LOGIN_URL_FILE"; STUB_FWD=busy STUB_CODE='' CLAUDE_LOGIN_ACCOUNT=me CLAUDE_LOGIN_MACHINE=mini bash "$BROWSER_SH" "$URL"; wait_dialog
assert_eq "a cancelled or empty dialog sends nothing" "no" "$([[ -e "$TMP/hc-send" ]] && echo yes || echo no)"
assert_contains "...and the owner is told how to reopen it" "No code entered. Run claude-relogin me again" "$(cat "$TMP/ssh-stdin")"
reset; : > "$CLAUDE_LOGIN_URL_FILE"; STUB_FWD=busy STUB_CODE='hello world not a code' CLAUDE_LOGIN_ACCOUNT=me CLAUDE_LOGIN_MACHINE=mini bash "$BROWSER_SH" "$URL"; wait_dialog
assert_eq "text that is no code is not sent" "no" "$([[ -e "$TMP/hc-send" ]] && echo yes || echo no)"
assert_contains "...and the owner is told" "did not look like the code" "$(cat "$TMP/ssh-stdin")"
reset; : > "$CLAUDE_LOGIN_URL_FILE"; STUB_FWD=busy STUB_CODE='abcdef123456#zzstate99' STUB_SEND_RC=1 CLAUDE_LOGIN_ACCOUNT=me CLAUDE_LOGIN_MACHINE=mini bash "$BROWSER_SH" "$URL"; wait_dialog
assert_contains "a code that cannot be sent is reported, without the code" "could not be sent to the login terminal relogin-me" "$(cat "$TMP/ssh-stdin")"
case "$(cat "$TMP/ssh-stdin" "$TMP/msgs")" in *abcdef123456*) bad "the code leaked into a message" ;; *) ok "...the code is in no message" ;; esac
reset; : > "$CLAUDE_LOGIN_URL_FILE"; STUB_FWD=busy STUB_CODE='abcdef123456#zzstate99' STUB_HOLD="$TMP/dialog-release" CLAUDE_LOGIN_ACCOUNT=me CLAUDE_LOGIN_MACHINE=mini bash "$BROWSER_SH" "$URL"
rm -f "$CLAUDE_LOGIN_URL_FILE"; : > "$TMP/dialog-release"; wait_dialog
assert_eq "the login ended while the dialog was open: nothing is sent" "no" "$([[ -e "$TMP/hc-send" ]] && echo yes || echo no)"
reset; : > "$CLAUDE_LOGIN_URL_FILE"; STUB_FWD=down CLAUDE_LOGIN_ACCOUNT=me CLAUDE_LOGIN_MACHINE=mini bash "$BROWSER_SH" "$URL"; rc=$?; wait_dialog
assert_eq "forward dead (ssh 255) but open-url works: fallback, rc 0" 0 "$rc"
assert_eq "...the page is the code page" "$PASTE" "$(cat "$CLAUDE_LOGIN_URL_FILE")"
unset CLAUDE_LOGIN_URL_FILE

echo "helper on the mini: failures print the code-paste URL"
reset; STUB_OPEN=fail CLAUDE_LOGIN_ACCOUNT=me CLAUDE_LOGIN_MACHINE=mini bash "$BROWSER_SH" "$URL"; rc=$?
assert_eq "remote open failed: rc 1" 1 "$rc"
assert_contains "the URL that works from the MacBook is printed" "$PASTE" "$(cat "$TMP/msgs")"
assert_contains "tells to paste the code" "paste the code" "$(cat "$TMP/msgs")"
assert_eq "no notification for a page that did not open" 0 "$(grep -c 'iumac\]\[notify' "$LOG")"
reset; export CLAUDE_LOGIN_URL_FILE="$TMP/approval-url"; : > "$CLAUDE_LOGIN_URL_FILE"
CLAUDE_LOGIN_ACCOUNT=me CLAUDE_LOGIN_MACHINE=mini bash "$BROWSER_SH" 'https://claude.ai/oauth/authorize?state=1'; rc=$?; wait_dialog; unset CLAUDE_LOGIN_URL_FILE
assert_eq "a URL without a loopback redirect is opened as it is" "0/Helium|https://claude.ai/oauth/authorize?state=1&code=true" "$rc/$(paste -sd'|' "$TMP/ssh-open-stdin")"

echo "helper: open fails on the MacBook, unusable registry, unwritable terminal"
reset; STUB_OPENBIN=fail CLAUDE_LOGIN_ACCOUNT=me CLAUDE_LOGIN_MACHINE=macbook bash "$BROWSER_SH" "$URL"; rc=$?
assert_eq "open failed: rc 1" 1 "$rc"
assert_contains "...URL printed" "$URL" "$(cat "$TMP/msgs")"
assert_contains "...paste hint" "paste the code" "$(cat "$TMP/msgs")"
reset; CLAUDE_ACCOUNTS_REGISTRY="$TMP/broken.json" CLAUDE_LOGIN_ACCOUNT=me CLAUDE_LOGIN_MACHINE=macbook bash "$BROWSER_SH" "$URL" 2>/dev/null; rc=$?
assert_eq "unusable registry: rc 1, no browser guessed" "1/" "$rc/$(calls)"
assert_contains "...URL printed" "$URL" "$(cat "$TMP/msgs")"
reset; err=$(CLAUDE_LOGIN_MSG_FILE="$TMP/no-such-dir/msgs" CLAUDE_LOGIN_ACCOUNT=nob CLAUDE_LOGIN_MACHINE=macbook bash "$BROWSER_SH" "$URL" 2>&1 >/dev/null)
assert_contains "unwritable terminal: messages fall back to stderr" "system default browser" "$err"
reset; err=$(STUB_OPENBIN=fail CLAUDE_LOGIN_MSG_FILE="$TMP/no-such-dir/msgs" CLAUDE_LOGIN_ACCOUNT=me CLAUDE_LOGIN_MACHINE=macbook bash "$BROWSER_SH" "$URL" 2>&1 >/dev/null)
assert_contains "unwritable terminal: the URL fallback still reaches stderr" "$URL" "$err"

echo "helper --dry-run runs nothing"
reset; out=$(CLAUDE_LOGIN_ACCOUNT=me CLAUDE_LOGIN_MACHINE=mini bash "$BROWSER_SH" --dry-run "$URL" 2>&1)
assert_eq "no stub called" "" "$(calls)"
assert_contains "prints the open-url step" "login_open_on_mac Helium" "$out"
assert_contains "prints the notify step" "login_mac_notify 'Claude login me'" "$out"

echo "helper on the mini, page here: opened in this machine's browser, no forward, the URL kept for a repeated relogin"
reset; mkdir -p "$TMP/state"
out=$(CLAUDE_LOGIN_ACCOUNT=me CLAUDE_LOGIN_MACHINE=mini CLAUDE_LOGIN_PAGE_HOST=mini CLAUDE_LOGIN_URL_FILE="$TMP/state/me.relogin-url" bash "$BROWSER_SH" "$URL" 2>&1)
assert_contains "opens the page in the account's browser here" "open[-a][Helium][$URL]" "$(cat "$LOG")"
assert_not_contains "no forward" "login-forward" "$(cat "$LOG")"
assert_eq "the URL is kept for a repeated relogin" "$URL" "$(cat "$TMP/state/me.relogin-url")"
reset; mkdir -p "$TMP/state"
out=$(CLAUDE_LOGIN_ACCOUNT=me CLAUDE_LOGIN_MACHINE=mini CLAUDE_LOGIN_PAGE_HOST=mini CLAUDE_LOGIN_URL_FILE="$TMP/state/me.relogin-url" bash "$BROWSER_SH" --dry-run "$URL" 2>&1)
assert_contains "dry run: says it opens here" "'-a' 'Helium'" "$out"
assert_eq "dry run: nothing called, nothing kept" "" "$(cat "$LOG")$([[ -e "$TMP/state/me.relogin-url" ]] && echo kept)"
reset; CLAUDE_LOGIN_ACCOUNT=me CLAUDE_LOGIN_MACHINE=mini bash "$BROWSER_SH" "$URL" >/dev/null 2>&1
assert_contains "a mini login without a page host still forwards to the MacBook" "login-forward" "$(cat "$LOG")"

# ── relogin ─────────────────────────────────────────────────────────────────────────────────────
echo "relogin --ask waits until the MacBook is in use, then starts the login"
as macbook; reset; bash "$RELOGIN" me --ask --reason "login dead" >/dev/null 2>"$TMP/err"
assert_eq "MacBook itself, in use: the login starts" "yes" "$([[ -e "$TMP/claude.runs" ]] && echo yes || echo no)"
assert_contains "...and it says why" "(login dead)" "$(cat "$TMP/err")"
as mini; reset; STUB_INUSE=active bash "$RELOGIN" me --ask >/dev/null 2>"$TMP/err"; rc=$?
assert_eq "mini login, MacBook in use: one probe, no wait" "1" "$(grep -c 'iumac\]\[in-use' "$LOG")"
assert_contains "...the page opens on the MacBook" "--page macbook" "$(cat "$LOG")"
assert_contains "...and it says so" "the approval page opens on the MacBook, starting it" "$(cat "$TMP/err")"
for state in idle locked fail; do
  reset; STUB_INUSE=$state bash "$RELOGIN" me --ask >/dev/null 2>"$TMP/err"; rc=$?
  assert_eq "mini login, MacBook $state: one probe, no wait" "1" "$(grep -c 'iumac\]\[in-use' "$LOG")"
  assert_contains "...the page opens on this mini" "--page mini" "$(cat "$LOG")"
  assert_not_contains "...no MacBook page" "--page macbook" "$(cat "$LOG")"
  assert_not_contains "...no login-forward" "login-forward" "$(cat "$LOG")"
  assert_contains "...and it says so" "the approval page opens on this mini, starting it" "$(cat "$TMP/err")"
done
echo "relogin --ask: a repeated mini login waiting here opens its page here again"
as mini; reset; mkdir -p "$TMP/state"; printf '%s\n' "$URL" > "$TMP/state/me.relogin-url"
STUB_HC_EXISTING=live bash "$RELOGIN" me --page mini >/dev/null 2>"$TMP/err"; rc=$?
assert_eq "waiting login on the mini: rc 0" 0 "$rc"
assert_contains "...its page opens in the account's browser here" "open[-a][Helium][$URL]" "$(cat "$LOG")"
assert_not_contains "...nothing forwarded to the MacBook" "login-forward" "$(cat "$LOG")"
as mini; reset; STUB_INUSE=idle bash "$RELOGIN" me --ask --machine macbook >/dev/null 2>"$TMP/err"; rc=$?
probes=$(grep -c 'iumac\]\[in-use' "$LOG")
assert_eq "a MacBook login waits for the MacBook: rc 0, nothing opened" "0/no" "$rc/$([[ -e "$TMP/claude.runs" ]] && echo yes || echo no)"
assert_eq "...and polls until the limit" "yes" "$([[ $probes -ge 2 ]] && echo yes || echo no)"
assert_contains "...and it says so" "no login started" "$(cat "$TMP/err")"
as macbook; reset; STUB_IDLE_NS=900000000000 bash "$RELOGIN" me --ask >/dev/null 2>&1
assert_eq "MacBook itself, 15 min without input: nothing opened" "no" "$([[ -e "$TMP/claude.runs" ]] && echo yes || echo no)"
reset; STUB_LOCKED=1 bash "$RELOGIN" me --ask >/dev/null 2>&1
assert_eq "MacBook itself, screen locked: nothing opened" "no" "$([[ -e "$TMP/claude.runs" ]] && echo yes || echo no)"

echo "a mini login asked for from the MacBook carries its page across the ssh hop"
as macbook; reset; STUB_IDLE_NS=900000000000 bash "$RELOGIN" me --ask --machine mini >/dev/null 2>"$TMP/err"
assert_contains "idle MacBook: the hop runs the mini login with its page on the mini" "--machine mini --page mini]" "$(cat "$LOG")"
assert_not_contains "...and never with the MacBook page" "--page macbook]" "$(cat "$LOG")"

echo "relogin opens the login terminal in the mini's core"
as mini; reset
bash "$RELOGIN" me --visible >/dev/null; rc=$?
assert_eq "rc 0" 0 "$rc"
assert_contains "hc run in HOME, named for the account" "hc[run][--bg][--json][--no-parent][--no-notify][--name][relogin-me][--cwd][$HOME]" "$(calls)"
assert_contains "the --in-pane run is the terminal's command" "bash '$HERE/claude-relogin.sh' me --machine mini --in-pane --page macbook; exec" "$(calls)"
as macbook; reset
bash "$RELOGIN" me --visible >/dev/null
assert_contains "MacBook --visible: Terminal via osascript, command as argv" "osascript:open[-][bash '$HERE/claude-relogin.sh' me --machine macbook --in-pane --page macbook]" "$(calls)"
as mini; reset
bash "$RELOGIN" me --machine macbook >/dev/null
assert_contains "mini -> MacBook: one ssh hop to iumac, the relogin verb" "ssh[-o][BatchMode=yes][-o][ConnectTimeout=8][iumac][relogin me]" "$(calls)"
reset; bash "$RELOGIN" me --machine macbook --visible >/dev/null
assert_contains "...with --visible" "[iumac][relogin me --visible]" "$(calls)"
assert_not_contains "...no shell string to the MacBook" "export PATH" "$(calls)"
as macbook; reset
bash "$RELOGIN" me --machine mini >/dev/null
assert_contains "MacBook -> mini: hop to mini" "[mini][export PATH=" "$(calls)"

echo "relogin --in-pane (the login itself)"
as mini; reset
bash "$RELOGIN" me --machine mini --in-pane >/dev/null; rc=$?
assert_eq "rc 0" 0 "$rc"
c=$(calls)
assert_contains "claude auth login --claudeai on the me dir, BROWSER = helper" "ENV cfg=$HOME/.claude-me browser=$HERE/claude-login-browser.sh acc=me machine=mini key=unset tok=unset" "$c"
assert_contains "refresh afterwards" "claude-account[refresh][--ids][me]" "$c"
assert_contains "usage afterwards" "claude-account[usage]" "$c"
assert_contains "expiry afterwards" "claude-account[expiry][--ids][me]" "$c"
assert_contains "the login end is read before and after (renewal is proven, not assumed)" "claude-account[expiry][--json][--ids][me]" "$c"
assert_eq "...exactly twice" 2 "$(grep -c 'claude-account\[expiry\]\[--json\]\[--ids\]\[me\]' <<<"$c")"
reset; ANTHROPIC_API_KEY=k CLAUDE_CODE_OAUTH_TOKEN=t CLAUDE_CONFIG_DIR=/elsewhere bash "$RELOGIN" iu --machine mini --in-pane >/dev/null
assert_contains "iu: CLAUDE_CONFIG_DIR stays unset, token env stripped" "ENV cfg=unset browser=$HERE/claude-login-browser.sh acc=iu machine=mini key=unset tok=unset" "$(calls)"
reset; STUB_LOGIN_RC=1 bash "$RELOGIN" me --machine mini --in-pane >/dev/null 2>"$TMP/err"; rc=$?
assert_eq "failed login: rc 1" 1 "$rc"
assert_not_contains "failed login: no refresh" "refresh" "$(calls)"
assert_contains "failed login: manual fallback named" "Manual fallback" "$(cat "$TMP/err")"
bash "$RELOGIN" me --machine macbook --in-pane >/dev/null 2>&1; assert_eq "--in-pane on the wrong machine is refused" 2 "$?"

D=$(date -r 1798761600 +%Y-%m-%d)   # what the stubbed expiry (1798761600000 ms) renders to
count() { grep -c -- "$1" <<<"$(calls)" || true; }

echo "MacBook: the login runs behind the scenes"
as macbook; reset; : > "$CLAUDE_RELOGIN_LOG"
out=$(STUB_CLAUDE_OUT='signed in sk-ant-oat01-SECRETTOKEN123 accessToken: abcdefghijklmnopqrstuvwxyz0123' bash "$RELOGIN" me --machine macbook); rc=$?
c=$(calls)
assert_eq "rc 0" 0 "$rc"
assert_contains "says it runs in the background" "running in the background" "$out"
assert_contains "login ran on the me dir with the helper as BROWSER" "ENV cfg=$HOME/.claude-me browser=$HERE/claude-login-browser.sh acc=me machine=macbook" "$c"
assert_eq "no Terminal window opened" 0 "$(count 'osascript:open')"
assert_contains "quota cache refreshed" "claude-account[refresh][--ids][me]" "$c"
assert_contains "success notification with the expiry date" "osascript:notify[-][Claude login me][Claude login me: renewed, valid until $D]" "$c"
assert_eq "exactly one notification" 1 "$(count 'osascript:notify')"
assert_contains "output is in the log" "signed in" "$(cat "$CLAUDE_RELOGIN_LOG")"
assert_not_contains "token redacted in the log" "SECRETTOKEN" "$(cat "$CLAUDE_RELOGIN_LOG")"
assert_not_contains "access token value redacted in the log" "abcdefghijklmnopqrstuvwxyz0123" "$(cat "$CLAUDE_RELOGIN_LOG")"
assert_not_contains "no token in any recorded call (notification text included)" "SECRETTOKEN" "$c"

echo "MacBook: a login that fails falls back to an interactive Terminal, closed again after success"
as macbook; reset; : > "$CLAUDE_RELOGIN_LOG"
STUB_LOGIN_RC=1 STUB_CLAUDE_OUT='sk-ant-oat01-SECRETTOKEN123' STUB_TERM_RESULT="ok 2027-01-01" STUB_WINID=777 bash "$RELOGIN" me --machine macbook >/dev/null; rc=$?
c=$(calls)
assert_eq "rc 0" 0 "$rc"
assert_contains "Terminal opened with the interactive login and a result file" "osascript:open[-][bash '$HERE/claude-relogin.sh' me --machine macbook --in-pane --result-file '" "$c"
assert_eq "exactly one window closed" 1 "$(count 'osascript:close')"
assert_contains "...the one we opened, by id" "osascript:close[-][777]" "$c"
assert_contains "success notification" "Claude login me: renewed, valid until 2027-01-01" "$c"
assert_contains "log says why it fell back" "background login failed" "$(cat "$CLAUDE_RELOGIN_LOG")"
assert_not_contains "no token in any recorded call" "SECRETTOKEN" "$c"
reset; STUB_LOGIN_RC=1 STUB_TERM_RESULT="fail 1" bash "$RELOGIN" me --machine macbook >/dev/null; rc=$?
c=$(calls)
assert_eq "fallback fails too: rc 1" 1 "$rc"
assert_eq "...the window stays open" 0 "$(count 'osascript:close')"
assert_contains "...failure notification with the log path" "Claude login me failed - retry with: claude-relogin me (log: $CLAUDE_RELOGIN_LOG)" "$c"
reset; STUB_LOGIN_RC=1 STUB_WIN_EXISTS=false bash "$RELOGIN" me --machine macbook >/dev/null; rc=$?
assert_eq "window closed by the user before the result: rc 1, nothing closed" "1/0" "$rc/$(count 'osascript:close')"
assert_contains "...a closed window is reported, never silent" "osascript:notify[-][Claude login me][Claude login me: the login window was closed before the login finished" "$(calls)"
reset; CLAUDE_RELOGIN_BG_IDLE_S=6 STUB_CLAUDE_HANG=1 STUB_WIN_EXISTS=false bash "$RELOGIN" me --machine macbook >/dev/null 2>&1
assert_contains "a stuck background login (no output for the idle window) falls back to Terminal" "osascript:open" "$(calls)"
assert_contains "...and says so in the log" "background login failed (rc 3)" "$(cat "$CLAUDE_RELOGIN_LOG")"
reset; bash "$RELOGIN" me --machine macbook --visible >/dev/null
assert_contains "--visible: today's Terminal window, no result file" "osascript:open[-][bash '$HERE/claude-relogin.sh' me --machine macbook --in-pane --page macbook]" "$(calls)"
assert_eq "--visible: no notification, no close" "0/0" "$(count 'osascript:notify')/$(count 'osascript:close')"

echo "a probe that could not ask never reads as closed"
as macbook; reset
STUB_LOGIN_RC=1 STUB_WIN_EXISTS=error bash "$RELOGIN" me --machine macbook >/dev/null 2>&1
c=$(calls)
assert_eq "osascript probe fails every time: no window closed" 0 "$(count 'osascript:close')"
assert_not_contains "...never concluded as closed" "was closed before" "$c"
assert_contains "...ends with the did-not-finish notification instead (window left open)" "Claude login me did not finish within 0 min - the login window is still open" "$c"
reset; STUB_LOGIN_RC=1 STUB_WIN_EXISTS=garbage bash "$RELOGIN" me --machine macbook >/dev/null 2>&1
assert_not_contains "an unintelligible probe answer is not 'gone' either" "was closed before" "$(calls)"
reset; printf 'false\nerror\nfalse\nfalse\n' > "$TMP/seq"
STUB_LOGIN_RC=1 STUB_WIN_SEQ_FILE="$TMP/seq" bash "$RELOGIN" me --machine macbook >/dev/null 2>&1
c=$(calls)
assert_eq "absent, could-not-ask, absent, absent: only the last two are consecutive (4 probes)" 4 "$(count 'osascript:exists')"
assert_contains "...then it concludes closed, and says so" "was closed before the login finished" "$c"
as macbook; reset
STUB_LOGIN_RC=1 bash "$RELOGIN" me --machine macbook >/dev/null 2>&1
assert_contains "terminal present but no result within the maximum wait: notified" "the login window is still open" "$(calls)"
assert_eq "...window not closed" 0 "$(count 'osascript:close')"

echo "a planted or empty result file is never read as success"
reset; STUB_LOGIN_RC=1 STUB_TERM_SYMLINK=1 STUB_WIN_EXISTS=false bash "$RELOGIN" me --machine macbook >/dev/null 2>&1
assert_eq "result file replaced by a symlink to an 'ok' file: nothing closed" 0 "$(count 'osascript:close')"
assert_not_contains "...no success notification" "renewed" "$(calls)"
reset; STUB_LOGIN_RC=1 STUB_WIN_EXISTS=false bash "$RELOGIN" me --machine macbook >/dev/null 2>&1
assert_eq "the empty mktemp'd file is not a result either" 0 "$(count 'osascript:close')"
first=$(calls | sed -nE "s/.*--result-file '([^']*)'.*/\1/p" | head -1)
reset; STUB_LOGIN_RC=1 STUB_WIN_EXISTS=false bash "$RELOGIN" me --machine macbook >/dev/null 2>&1
second=$(calls | sed -nE "s/.*--result-file '([^']*)'.*/\1/p" | head -1)
[[ -n "$first" && -n "$second" && "$first" != "$second" ]] && ok "result file names are unpredictable (differ per run)" || bad "result file names are unpredictable" "[$first] [$second]"

echo "GUI session"
reset; : > "$CLAUDE_RELOGIN_LOG"
STUB_SESSION=Background STUB_TERM_RESULT="ok 2027-01-01" bash "$RELOGIN" me --machine macbook >/dev/null; rc=$?
c=$(calls)
assert_eq "outside Aqua: rc 0" 0 "$rc"
assert_not_contains "...no windowless login attempted" "ENV cfg=" "$c"
assert_contains "...Terminal via osascript instead" "osascript:open[-][bash '$HERE/claude-relogin.sh' me --machine macbook --in-pane --result-file '" "$c"
assert_contains "...closed again and notified" "osascript:close[-][4242]" "$c"
assert_contains "...the log says why" "not in the Aqua GUI session (Background)" "$(cat "$CLAUDE_RELOGIN_LOG")"

echo "mini: the login runs in the mini's core (hc run), labelled into the dotfiles space"
SPACE_ID="sp-space-repo-$(printf %s "$(cd "$TMP/space-repo" && pwd -P)" | shasum -a 256 | cut -c1-12)"
as mini; reset
STUB_PANE_RESULT="ok 2027-01-01" bash "$RELOGIN" me >/dev/null; rc=$?
c=$(calls)
assert_eq "rc 0" 0 "$rc"
assert_contains "hc run: background, no parent, named, labelled into the space and tab, removed on exit" "hc[run][--bg][--json][--no-parent][--no-notify][--name][relogin-me][--cwd][$HOME][--label][herdr.space=$SPACE_ID][--label][herdr.tab=tb-relogin-me][--rm][bash '$HERE/claude-relogin.sh' me --machine mini --in-pane --page macbook --result-file '" "$c"
assert_contains "...a failed login drops into a shell, a clean one exits" 'if [ "$rc" -ne 0 ]; then exec "${SHELL:-/bin/zsh}" -l; fi; exit "$rc"' "$c"
assert_eq "the herdr-app doc is read for the space, then once more to name the tab (no entry yet: no write)" "2/0" "$(count 'rpc:doc.get')/$(count 'rpc:doc.set')"
assert_contains "terminal swept after success: hc rm of the address it created, no other" "hc[rm][t9]" "$c"
assert_eq "...exactly one rm" 1 "$(count 'hc\[rm\]')"
assert_not_contains "...never a kill" "hc[kill]" "$c"
iumac_cmds=$(sed -n 's/^ssh.*\[iumac\]\[\(.*\)\]$/\1/p' <<<"$c")
assert_eq "every send to iumac is a bare verb (no shell metacharacters)" "" "$(grep -vE '^[a-z0-9 -]+$' <<<"$iumac_cmds")"
assert_contains "notification over ssh to the MacBook: the notify verb" "ssh[-o][BatchMode=yes][-o][ConnectTimeout=8][iumac][notify]" "$c"
assert_eq "...title and text on stdin" "Claude login me|Claude login me: renewed, valid until 2027-01-01" "$(paste -sd'|' "$TMP/ssh-stdin")"
reset; STUB_DOC_VALUE='{"spaces":[{"id":"spAPP","folder":"'"$TMP/space-repo"'","tabs":[{"id":"tb-relogin-me","name":"3"}]},{"id":"spOther","folder":"/elsewhere"}]}' STUB_PANE_RESULT="ok 2027-01-01" bash "$RELOGIN" me >/dev/null
c=$(calls)
assert_contains "the app's own space entry for the folder wins" "[--label][herdr.space=spAPP][--label][herdr.tab=tb-relogin-me]" "$c"
assert_eq "...the tab is named 'relogin me' (doc.set, compare-and-set on the version read)" "relogin me/7" "$(jq -rs 'map(.value.spaces[0].tabs[0].name + "/" + (.version | tostring)) | .[0] // "none"' "$TMP/doc-sets.jsonl" 2>/dev/null)"
# over 2 MB: beyond what argv or the environment can carry (ARG_MAX 1 MB)
jq -nc --arg f "$TMP/space-repo" '{spaces:[{id:"spAPP",folder:$f,tabs:[{id:"tb-relogin-me",name:"3"}]}],pad:("x" * 2200000)}' > "$TMP/big-doc.json"
reset; STUB_DOC_FILE="$TMP/big-doc.json" STUB_PANE_RESULT="ok 2027-01-01" bash "$RELOGIN" me >/dev/null
assert_eq "a herdr-app document over 2 MB still names the tab, whole" "relogin me/2200000" "$(jq -rs 'map(.value.spaces[0].tabs[0].name + "/" + (.value.pad | length | tostring)) | .[0] // "none"' "$TMP/doc-sets.jsonl" 2>/dev/null)"
reset; STUB_PANE_RESULT="fail 1" bash "$RELOGIN" me >/dev/null; rc=$?
c=$(calls)
assert_eq "failed login: rc 1, nothing removed or killed" "1/0/0" "$rc/$(count 'hc\[rm\]')/$(count 'hc\[kill\]')"
assert_contains "...failure notification to the MacBook" "Claude login me failed - retry with: claude-relogin me" "$(cat "$TMP/ssh-stdin" 2>/dev/null)"
reset; STUB_PANE_RESULT="unchanged 2026-12-01" bash "$RELOGIN" me >/dev/null; rc=$?
assert_eq "unchanged login: rc 1, terminal stays" "1/0" "$rc/$(count 'hc\[rm\]')"
reset; STUB_HC_GET=gone bash "$RELOGIN" me >/dev/null; rc=$?
c=$(calls)
assert_eq "terminal closed by the user: rc 1, nothing removed" "1/0" "$rc/$(count 'hc\[rm\]')"
assert_contains "...and the owner is told, never silent" "Claude login me: the login terminal was closed before the login finished" "$(cat "$TMP/ssh-stdin" 2>/dev/null)"
reset; STUB_HC_GET=finished bash "$RELOGIN" me >/dev/null
assert_contains "a finished terminal without a result counts as gone" "the login terminal was closed before the login finished" "$(cat "$TMP/ssh-stdin" 2>/dev/null)"
reset; STUB_HC_GET=fail bash "$RELOGIN" me >/dev/null 2>&1
c=$(calls)
assert_not_contains "hc failing to answer is not 'gone'" "was closed before" "$c"
assert_contains "...did-not-finish notification, terminal left open" "the login terminal is still open" "$(cat "$TMP/ssh-stdin" 2>/dev/null)"
reset; STUB_HC_GET=garbage bash "$RELOGIN" me >/dev/null 2>&1
assert_not_contains "hc answering garbage is not 'gone' either" "was closed before" "$(calls)"
reset; STUB_PANE_RESULT="" bash "$RELOGIN" me >/dev/null 2>&1
assert_contains "no result within the maximum wait, terminal live: notified, not removed" "the login terminal is still open" "$(cat "$TMP/ssh-stdin" 2>/dev/null)"
assert_eq "...nothing removed" 0 "$(count 'hc\[rm\]')"
reset; STUB_PANE_RESULT="ok 2027-01-01" bash "$RELOGIN" me --visible >/dev/null
c=$(calls)
assert_not_contains "--visible: no --rm, no result file, no watcher call" "--rm" "$c"
assert_not_contains "--visible: no result file in the command" "--result-file" "$c"
assert_contains "--visible: always ends in a shell" "--in-pane --page macbook; exec \"\${SHELL:-/bin/zsh}\" -l" "$c"
assert_eq "--visible: nothing swept, no notification" "0/0" "$(count 'hc\[rm\]')/$(count 'osascript - ')"
echo "the opener marks the login before the terminal exists"
as mini; reset
STUB_PANE_RESULT="ok 2027-01-01" bash "$RELOGIN" me >/dev/null
assert_contains "the URL file is there when hc run is called" "marker-present" "$(calls)"
reset; STUB_HC_RUN=fail bash "$RELOGIN" me >/dev/null 2>&1
assert_eq "...and gone again when hc run fails" "" "$(ls "$TMP/state" 2>/dev/null)"

echo "a repeated trigger while the login terminal waits is never a silent refusal"
mkdir -p "$TMP/state"
reset; mkdir -p "$TMP/state"; echo "$PASTE" > "$TMP/state/me.relogin-url"
STUB_HC_EXISTING=live bash "$RELOGIN" me >"$TMP/out" 2>"$TMP/err"; rc=$?
c=$(calls)
assert_eq "waiting login: rc 0, not a refusal" 0 "$rc"
assert_eq "...its approval page is opened again (same code-paste URL, the account's browser)" "Helium|$PASTE" "$(paste -sd'|' "$TMP/ssh-open-stdin")"
wait_dialog
assert_contains "...the owner is notified where the code goes: the dialog" "paste the code the page shows into the dialog on this MacBook" "$(cat "$TMP/ssh-stdin")"
assert_contains "...and the caller is told the same" "already waits: its approval page is open again in Helium; the code goes into the dialog on the MacBook" "$(cat "$TMP/out")"
assert_eq "...the code dialog is open again (a cancelled one is reopened by asking again)" "1" "$(grep -c 'iumac\]\[login-code' "$LOG")"
reset; mkdir -p "$TMP/state"; echo "$URL" > "$TMP/state/me.relogin-url"
STUB_FWD=busy STUB_HC_EXISTING=live bash "$RELOGIN" me >"$TMP/out" 2>"$TMP/err"; rc=$?
assert_eq "waiting login with a forwarded callback, the forward still alive (port-busy): rc 0" 0 "$rc"
assert_eq "...its approval page is opened again (the original URL)" "Helium|$URL" "$(paste -sd'|' "$TMP/ssh-open-stdin")"
assert_contains "...the owner is told to approve, nothing to paste" "the login finishes by itself" "$(cat "$TMP/ssh-stdin")"
assert_contains "...and the caller is told the same" "approve there, nothing to paste" "$(cat "$TMP/out")"
assert_eq "...no code dialog" "0" "$(grep -c 'login-code' "$LOG")"
reset; mkdir -p "$TMP/state"; echo "$URL" > "$TMP/state/me.relogin-url"
STUB_HC_EXISTING=live bash "$RELOGIN" me >"$TMP/out" 2>"$TMP/err"; rc=$?
assert_eq "waiting login whose forward has ended: the forward is asked for again, its verb opens the page" "0/Helium|58876|$URL/no" "$rc/$(paste -sd'|' "$TMP/ssh-fwd-stdin")/$([[ -e "$TMP/ssh-open-stdin" ]] && echo yes || echo no)"
assert_contains "...and the owner is told to approve" "the login finishes by itself" "$(cat "$TMP/ssh-stdin")"
rm -rf "$TMP/state"; wait_for "$TMP/fwd-state" closed
reset; mkdir -p "$TMP/state"; echo "$URL" > "$TMP/state/me.relogin-url"
STUB_FWD=down STUB_HC_EXISTING=live STUB_CODE='abcdef123456#zzstate99' bash "$RELOGIN" me >"$TMP/out" 2>"$TMP/err"; rc=$?; wait_dialog
assert_eq "waiting login with no forward to be had: the code page opens and the dialog takes over" "0/Helium|$PASTE" "$rc/$(paste -sd'|' "$TMP/ssh-open-stdin")"
assert_eq "...the page is kept as the code page" "$PASTE" "$(cat "$TMP/state/me.relogin-url")"
assert_eq "...what is typed reaches the login's terminal" "send --force relogin-me abcdef123456#zzstate99" "$(cat "$TMP/hc-send")"
assert_not_contains "...nothing new started, nothing killed" "hc[run]" "$c"
assert_eq "...the waiting terminal is left alone" 0 "$(count 'hc\[kill\]')"
reset; mkdir -p "$TMP/state"; : > "$TMP/state/me.relogin-url"
STUB_HC_EXISTING=live bash "$RELOGIN" me >"$TMP/out" 2>"$TMP/err"; rc=$?
assert_eq "login still starting (no URL yet): rc 0" 0 "$rc"
assert_contains "...the owner is told, not refused" "is starting" "$(cat "$TMP/ssh-stdin")"
assert_not_contains "...nothing started" "hc[run]" "$(calls)"
reset; mkdir -p "$TMP/state"; echo "$PASTE" > "$TMP/state/me.relogin-url"
STUB_OPEN=fail STUB_HC_EXISTING=live bash "$RELOGIN" me >"$TMP/out" 2>"$TMP/err"; rc=$?
assert_eq "waiting login whose page cannot be opened: rc 2" 2 "$rc"
assert_contains "...the URL to open by hand is printed" "$PASTE" "$(cat "$TMP/err")"
assert_contains "...and the owner is notified" "approval page could not be opened" "$(cat "$TMP/ssh-stdin")"
reset
STUB_HC_EXISTING=live STUB_PANE_RESULT="ok 2027-01-01" bash "$RELOGIN" me >/dev/null 2>"$TMP/err"; rc=$?
c=$(calls)
assert_eq "a live terminal whose login is over (no URL file): killed and replaced, rc 0" 0 "$rc"
assert_contains "...hc kill then hc rm of that terminal" "hc[kill][relogin-me]" "$c"
assert_contains "...then the new login starts" "hc[run]" "$c"
assert_eq "...no approval page opened for the dead one" "" "$(cat "$TMP/ssh-open-stdin" 2>/dev/null)"
reset; STUB_HC_EXISTING=live STUB_HC_STUCK=1 bash "$RELOGIN" me >/dev/null 2>"$TMP/err"; rc=$?
assert_eq "a dead login's terminal that will not close: refuses (rc 2)" 2 "$rc"
assert_contains "...says which, and how to close it" "(t5) is open and could not be closed: close it with  hc kill relogin-me" "$(cat "$TMP/err")"
assert_not_contains "...started nothing" "hc[run]" "$(calls)"
reset; STUB_HC_EXISTING=finished STUB_PANE_RESULT="ok 2027-01-01" bash "$RELOGIN" me >/dev/null
assert_contains "a finished one is removed first, then the new login starts" "hc[rm][relogin-me]" "$(calls)"
reset; STUB_DOC=fail bash "$RELOGIN" me >/dev/null 2>"$TMP/err"; rc=$?
assert_eq "the doc cannot be read: refuses to guess a space (rc 2)" 2 "$rc"
assert_not_contains "...started nothing" "hc[run]" "$(calls)"
reset; STUB_HC_RUN=fail bash "$RELOGIN" me >/dev/null 2>"$TMP/err"; rc=$?
assert_eq "hc run fails: rc 2, no watcher notification" "2/0" "$rc/$(count 'osascript - ')"
reset; STUB_HC_ADDR='t9; rm -rf /' bash "$RELOGIN" me >/dev/null 2>"$TMP/err"; rc=$?
assert_eq "a malformed address is never passed on (rc 2)" 2 "$rc"
export STUB_CORE="not running"; reset
STUB_PANE_RESULT="ok 2027-01-01" bash "$RELOGIN" me >/dev/null 2>"$TMP/err"; rc=$?
assert_eq "a core that launchd did not start (a stray): refuses (rc 2)" 2 "$rc"
assert_not_contains "...hc is never called (it would start a stray core)" "hc[" "$(calls)"
assert_contains "...says how to start the core" "herdr-core is not up on the mini" "$(cat "$TMP/err")"
assert_contains "...names the stray" "launchd did not start it" "$(cat "$TMP/err")"
assert_contains "...and the kickstart" "launchctl kickstart gui/" "$(cat "$TMP/err")"
unset STUB_CORE
export STUB_SOCK=down; reset
STUB_PANE_RESULT="ok 2027-01-01" bash "$RELOGIN" me >/dev/null 2>"$TMP/err"; rc=$?
assert_eq "the socket does not answer: refuses (rc 2)" 2 "$rc"
assert_not_contains "...hc is never called" "hc[" "$(calls)"
assert_contains "...says no core answers" "no core answers" "$(cat "$TMP/err")"
unset STUB_SOCK
as mini; reset
CLAUDE_RELOGIN_FOREGROUND=0 STUB_PANE_RESULT="ok 2027-01-01" bash "$RELOGIN" me >/dev/null
for _ in $(seq 1 20); do grep -q "hc\[rm\]" "$LOG" && break; sleep 1; done
assert_contains "detached watcher sweeps the terminal it created" "hc[rm][t9]" "$(calls)"
out=$(bash "$RELOGIN" me --dry-run 2>&1); reset
assert_eq "core dry run: nothing called" "" "$(calls)"
assert_contains "core dry run: the hc run step, labelled" "'hc' 'run' '--bg'" "$out"
assert_contains "core dry run: space label placeholder" "herdr.space=<the dotfiles space>" "$out"
assert_contains "core dry run: sweep" "'hc' 'rm'" "$out"

echo "idle watchdog: per-run output, SIGKILL after the grace period"
as macbook; reset; : > "$CLAUDE_RELOGIN_LOG"; rm -f "$TMP/claude.pid"
CLAUDE_RELOGIN_BG_IDLE_S=6 STUB_CLAUDE_HANG=trap STUB_WIN_EXISTS=false bash "$RELOGIN" me --machine macbook >/dev/null 2>&1
cp_=$(cat "$TMP/claude.pid" 2>/dev/null)
[[ -n "$cp_" ]] && ! kill -0 "$cp_" 2>/dev/null && ok "a login that ignores SIGTERM is SIGKILLed" || bad "a login that ignores SIGTERM is SIGKILLed" "pid [$cp_]"
assert_contains "...and counted as stuck, falling back" "background login failed (rc 3)" "$(cat "$CLAUDE_RELOGIN_LOG")"

echo "log: owner-only, widely redacted"
rm -f "$CLAUDE_RELOGIN_LOG"; reset
STUB_CLAUDE_OUT='open https://x/cb?code=abcdef123456&state=zz11yy22xx Bearer abcdefgh12345 "refresh_token":"abcdefgh12345678" paste the code' bash "$RELOGIN" me --machine macbook >/dev/null
l=$(cat "$CLAUDE_RELOGIN_LOG")
assert_eq "log created with mode 600" 600 "$(stat -f %Lp "$CLAUDE_RELOGIN_LOG")"
for secret in abcdef123456 zz11yy22xx abcdefgh12345; do assert_not_contains "log has no $secret" "$secret" "$l"; done
assert_contains "...but keeps the harmless words" "paste the code" "$l"
chmod 644 "$CLAUDE_RELOGIN_LOG"; reset
bash "$RELOGIN" me --machine macbook >/dev/null
assert_eq "an existing log is tightened to 600" 600 "$(stat -f %Lp "$CLAUDE_RELOGIN_LOG")"
reset; err=$(CLAUDE_LOGIN_MSG_FILE="$TMP/helper-msgs" CLAUDE_LOGIN_ACCOUNT=me CLAUDE_LOGIN_MACHINE=macbook STUB_OPENBIN=fail bash "$BROWSER_SH" 'https://x/a?code=abcdef123456&state=zz11yy22xx' 2>&1)
assert_not_contains "the helper's direct writes to a file are redacted too" "abcdef123456" "$(cat "$TMP/helper-msgs")"

echo "detached workers (CLAUDE_RELOGIN_FOREGROUND=0)"
as macbook; reset; rm -f "$CLAUDE_RELOGIN_LOG"
out=$(CLAUDE_RELOGIN_FOREGROUND=0 bash "$RELOGIN" me --machine macbook); rc=$?
assert_eq "returns at once with rc 0" "0" "$rc"
assert_contains "...says it runs in the background" "running in the background" "$out"
for _ in $(seq 1 20); do grep -q "osascript:notify" "$LOG" && break; sleep 1; done
assert_contains "the detached worker finishes on its own and notifies" "osascript:notify[-][Claude login me][Claude login me: renewed" "$(calls)"
assert_eq "...worker output went to the owner-only log, not the caller's stdout" "1" "$(grep -c 'background login for' "$CLAUDE_RELOGIN_LOG")"
assert_not_contains "...caller's stdout stays clean" "background login for" "$out"
as mini; reset
CLAUDE_RELOGIN_FOREGROUND=0 STUB_PANE_RESULT="ok 2027-01-01" bash "$RELOGIN" me >/dev/null; rc=$?
echo "in-pane result file"
as mini; reset; rf="$TMP/result-ok"; rm -f "$rf"
bash "$RELOGIN" me --machine mini --in-pane --result-file "$rf" >/dev/null
assert_eq "success writes ok + expiry date" "ok $D" "$(cat "$rf")"
reset; rf="$TMP/result-fail"; rm -f "$rf"
STUB_LOGIN_RC=1 bash "$RELOGIN" me --machine mini --in-pane --result-file "$rf" >/dev/null 2>&1
assert_eq "failure writes fail" "fail 1" "$(cat "$rf")"

echo "renewal is proven: the login end must move"
D0=$(date -r 1796169600 +%Y-%m-%d)   # the stubbed expiry before the login
UNCH="login finished but the Keychain login did not change (still valid until $D0)"
as mini; reset; rf="$TMP/result-unchanged"; rm -f "$rf"
STUB_EXPIRY_AFTER=1796169600000 bash "$RELOGIN" me --machine mini --in-pane --result-file "$rf" >/dev/null 2>"$TMP/err"; rc=$?
assert_eq "unchanged expiry: rc 1" 1 "$rc"
assert_eq "...result says unchanged + the date" "unchanged $D0" "$(cat "$rf")"
assert_contains "...and the terminal says why" "$UNCH" "$(cat "$TMP/err")"
reset; rf="$TMP/result-older"; rm -f "$rf"
STUB_EXPIRY_AFTER=1790000000000 bash "$RELOGIN" me --machine mini --in-pane --result-file "$rf" >/dev/null 2>&1; rc=$?
assert_eq "an older expiry than before is no renewal either" "1/unchanged $(date -r 1790000000 +%Y-%m-%d)" "$rc/$(cat "$rf")"
reset; rf="$TMP/result-null-after"; rm -f "$rf"
STUB_EXPIRY_AFTER=none bash "$RELOGIN" me --machine mini --in-pane --result-file "$rf" >/dev/null 2>&1; rc=$?
assert_eq "an unreadable item afterwards is no proof" "1/unchanged " "$rc/$(cat "$rf")"
reset; rf="$TMP/result-first"; rm -f "$rf"
STUB_EXPIRY_BEFORE=none bash "$RELOGIN" me --machine mini --in-pane --result-file "$rf" >/dev/null 2>&1; rc=$?
assert_eq "a first login (nothing before) counts when an expiry exists afterwards" "0/ok $D" "$rc/$(cat "$rf")"
as mini; reset; rm -f "$rf"
STUB_EXPIRY_BEFORE=fail STUB_EXPIRY_AFTER=$(( ($(date +%s) + 10 * 86400) * 1000 )) bash "$RELOGIN" me --machine mini --in-pane --result-file "$rf" >/dev/null 2>&1; rc=$?
assert_eq "a failed read before the login is no proof: an old-looking expiry after it is unchanged" "1" "$rc"
as mini; reset; rm -f "$rf"
STUB_EXPIRY_BEFORE=fail STUB_EXPIRY_AFTER=$(( ($(date +%s) + 30 * 86400) * 1000 )) bash "$RELOGIN" me --machine mini --in-pane --result-file "$rf" >/dev/null 2>&1; rc=$?
assert_eq "...but a fresh 30-day login after a failed read is renewed" "0" "$rc"
reset; rf="$TMP/result-moved"; rm -f "$rf"
bash "$RELOGIN" me --machine mini --in-pane --result-file "$rf" >/dev/null 2>&1; rc=$?
assert_eq "a moved expiry is a renewal" "0/ok $D" "$rc/$(cat "$rf")"

echo "MacBook: a login that changed nothing is reported as such, not as renewed"
as macbook; reset; : > "$CLAUDE_RELOGIN_LOG"
STUB_EXPIRY_AFTER=1796169600000 bash "$RELOGIN" me --machine macbook >/dev/null; rc=$?
c=$(calls)
assert_eq "rc 1" 1 "$rc"
assert_contains "notification names the unchanged Keychain login" "osascript:notify[-][Claude login me][$UNCH]" "$c"
assert_not_contains "...never 'renewed'" "renewed" "$c"
assert_eq "...no Terminal retry window" 0 "$(count 'osascript:open')"
assert_contains "log carries the same text" "$UNCH" "$(cat "$CLAUDE_RELOGIN_LOG")"
reset; STUB_LOGIN_RC=1 STUB_TERM_RESULT="unchanged $D0" STUB_WINID=555 bash "$RELOGIN" me --machine macbook >/dev/null; rc=$?
c=$(calls)
assert_eq "Terminal fallback that changed nothing: rc 1, window stays open" "1/0" "$rc/$(count 'osascript:close')"
assert_contains "...with the unchanged notification" "osascript:notify[-][Claude login me][$UNCH]" "$c"

echo "the approval URL file lives exactly as long as the login"
as mini; reset; export STUB_URL="$URL"
STUB_CLAUDE_BROWSER=1 bash "$RELOGIN" me --machine mini --in-pane >/dev/null; rc=$?
assert_eq "login finished: rc 0" 0 "$rc"
assert_eq "...the helper had the callback port forwarded and the original URL opened on the MacBook" "Helium|58876|$URL" "$(paste -sd'|' "$TMP/ssh-fwd-stdin")"
wait_for "$TMP/fwd-state" closed; assert_eq "...and the forward is closed with the login" "closed" "$(cat "$TMP/fwd-state")"
assert_eq "...the URL file is gone" "" "$(ls "$TMP/state" 2>/dev/null)"
reset; STUB_CLAUDE_BROWSER=1 STUB_LOGIN_RC=1 bash "$RELOGIN" me --machine mini --in-pane >/dev/null 2>&1; rc=$?
assert_eq "failed login: rc 1" 1 "$rc"
assert_eq "...the URL file is gone too (a later trigger sees a dead login and replaces it)" "" "$(ls "$TMP/state" 2>/dev/null)"
reset; STUB_CLAUDE_BROWSER=1 STUB_CLAUDE_HANG=1 bash "$RELOGIN" me --machine mini --in-pane >/dev/null 2>&1 &
pane=$!; for _ in 1 2 3 4 5 6 7 8 9 10; do [[ -s "$TMP/state/me.relogin-url" ]] && break; sleep 1; done
assert_eq "while the login waits the file holds the URL" "$URL" "$(cat "$TMP/state/me.relogin-url" 2>/dev/null)"
assert_eq "...and is private (mode 600)" "600" "$(stat -f %Lp "$TMP/state/me.relogin-url" 2>/dev/null)"
kill "$pane" 2>/dev/null; wait "$pane" 2>/dev/null
unset STUB_URL

echo "relogin --dry-run (me and iu on the mini) runs nothing"
for a in me iu; do
  reset; out=$(bash "$RELOGIN" $a --dry-run 2>&1)
  assert_eq "$a: no stub called" "" "$(calls)"
  assert_contains "$a: prints the hc step" "would run: 'hc' 'run'" "$out"
  assert_contains "$a: prints the login command" "'claude' 'auth' 'login' '--claudeai'" "$out"
  assert_contains "$a: prints the forward step" "login_forward_open" "$out"
  assert_contains "$a: prints the code-paste fallback" "login_open_on_mac" "$out"
done
as macbook; reset; out=$(bash "$RELOGIN" me --machine macbook --dry-run 2>&1)
assert_eq "macbook dry run: no stub called" "" "$(calls)"
assert_contains "macbook dry run: detached worker, no window" "would start detached: bash '$HERE/claude-relogin.sh' me --machine macbook --worker" "$out"
assert_contains "macbook dry run: success notification" "'osascript' '-' 'Claude login me' 'Claude login me: renewed, valid until <date>'" "$out"
assert_contains "macbook dry run: Terminal fallback and its close" "close of that window id" "$out"
as mini; reset; out=$(bash "$RELOGIN" me --dry-run 2>&1)
assert_contains "mini dry run: watcher sweeps the terminal" "'hc' 'rm'" "$out"
assert_contains "mini dry run: notification over ssh" "'ssh' '-o' 'BatchMode=yes' '-o' 'ConnectTimeout=8' 'iumac' 'notify'" "$out"
assert_contains "iu dry run: config dir unset" "'-u' 'CLAUDE_CONFIG_DIR' 'USER=" "$(bash "$RELOGIN" iu --dry-run 2>&1)"
assert_contains "me dry run: config dir set" "CLAUDE_CONFIG_DIR=$HOME/.claude-me" "$(bash "$RELOGIN" me --dry-run 2>&1)"
reset; out=$(bash "$RELOGIN" me --ask --dry-run 2>&1)
assert_eq "--ask --dry-run: no dialog" "" "$(calls)"
assert_contains "--ask --dry-run: prints the wait and the start" "'me' '--machine' 'mini'" "$out"
assert_contains "--ask --dry-run on the mini: the MacBook page" "'--page' 'macbook'" "$out"
assert_contains "--ask --dry-run on the mini: this mini's page" "'--page' 'mini'" "$out"

echo "argument errors"
bash "$RELOGIN" nobody >/dev/null 2>&1; assert_eq "unknown account" 2 "$?"
bash "$RELOGIN" nope >/dev/null 2>&1; assert_eq "unregistered account" 2 "$?"
bash "$RELOGIN" off --dry-run >/dev/null 2>&1; assert_eq "disabled account (first login) allowed" 0 "$?"
bash "$RELOGIN" me --machine laptop >/dev/null 2>&1; assert_eq "bad machine" 2 "$?"
bash "$RELOGIN" me --page laptop >/dev/null 2>&1; assert_eq "bad page" 2 "$?"
bash "$RELOGIN" >/dev/null 2>&1; assert_eq "no id" 2 "$?"

echo
if (( fail )); then printf '\033[31m%d failed\033[0m, %d passed\n' "$fail" "$pass"; exit 1; fi
printf '\033[32mall %d passed\033[0m\n' "$pass"
