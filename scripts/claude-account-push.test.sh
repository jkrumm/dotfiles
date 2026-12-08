#!/usr/bin/env bash
# claude-account-push.test.sh — claude-account-push.sh on both machines with PATH stubs for curl, secrets-run
# and ssh in a scratch HOME. Never posts and never connects.
# Usage: scripts/claude-account-push.test.sh   (exit 0 = all pass)
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
pass=0; fail=0
ok()  { printf '  \033[32mok\033[0m   %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; [[ -n "${2:-}" ]] && printf '         %s\n' "$2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1" "expected [$2] got [$3]"; fi; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/claude-push-test.XXXXXX")" || exit 2
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/mini/.config/secrets" "$TMP/macbook"
echo cache > "$TMP/mini/.config/secrets/backend"

# curl and ssh record one line per call, then the last argument (the body / the remote command) on its own
cat > "$TMP/bin/curl" <<'STUB'
#!/bin/bash
echo call >> "$LOG/curl.calls"
printf '%s\n' "$@" > "$LOG/curl.args"
while (( $# )); do [[ "$1" == --data-raw ]] && printf '%s' "$2" > "$LOG/curl.body"; shift; done
exit "${STUB_CURL_RC:-0}"
STUB
cat > "$TMP/bin/ssh" <<'STUB'
#!/bin/bash
echo call >> "$LOG/ssh.calls"
printf '%s\n' "$@" > "$LOG/ssh.args"
printf '%s' "${@: -1}" > "$LOG/ssh.remote"
[[ "${STUB_SSH_RC:-0}" == 0 ]] || echo "ssh: connect timed out" >&2
exit "${STUB_SSH_RC:-0}"
STUB
cat > "$TMP/bin/secrets-run" <<'STUB'
#!/bin/sh
[ "${STUB_NO_TOKEN:-0}" = 1 ] && exit 1
echo stub-token
STUB
chmod +x "$TMP/bin/"*

# push <mini|macbook> <message> [VAR=value …] — sets rc and err, with a fresh log
push() {
  local machine=$1 message=$2; shift 2
  rm -rf "$TMP/log"; mkdir "$TMP/log"
  err=$(env -i HOME="$TMP/$machine" PATH="$TMP/bin:/usr/bin:/bin" LOG="$TMP/log" "$@" \
    /bin/bash "$HERE/claude-account-push.sh" "$message" 2>&1)
  rc=$?
}
calls() { if [[ -f "$TMP/log/$1.calls" ]]; then wc -l < "$TMP/log/$1.calls" | tr -d ' '; else echo 0; fi; }
logged() { cat "$TMP/log/$1" 2>/dev/null; }
lines() { printf '%s' "$err" | grep -c ''; }

echo "mini"
push mini "iu login ends tomorrow" NTFY_URL=https://ntfy.example.com/
assert_eq "exit 0, silent" "0:" "$rc:$err"
assert_eq "one curl call, no ssh" "1:0" "$(calls curl):$(calls ssh)"
assert_eq "body is the message" "iu login ends tomorrow" "$(logged curl.body)"
assert_eq "URL ends in /factory" "https://ntfy.example.com/factory" "$(logged curl.args | grep '^https://')"
assert_eq "POST, title and priority" "3" "$(logged curl.args | grep -c -x -e POST -e 'Title: Claude accounts' -e 'Priority: high')"

mkdir -p "$TMP/mini/SourceRoot/homelab/config/ntfy"
echo 'base-url: "https://config.example.com"' > "$TMP/mini/SourceRoot/homelab/config/ntfy/server.yml"
push mini "hi"
assert_eq "base URL from the ntfy config" "https://config.example.com/factory" "$(logged curl.args | grep '^https://')"
rm -rf "$TMP/mini/SourceRoot"

push mini "hi" NTFY_URL=https://ntfy.example.com STUB_NO_TOKEN=1
assert_eq "no token: exit 0, no curl, one line" "0:0:1" "$rc:$(calls curl):$(lines)"
push mini "hi"
assert_eq "no base URL: exit 0, no curl, one line" "0:0:1" "$rc:$(calls curl):$(lines)"
push mini "hi" NTFY_URL=https://ntfy.example.com STUB_CURL_RC=22
assert_eq "failed post: exit 0, one line" "0:1" "$rc:$(lines)"
case "$err" in *stub-token*) bad "token not logged" "$err" ;; *) ok "token not logged" ;; esac

long=$(printf '%0400d' 0)
push mini "$long" NTFY_URL=https://ntfy.example.com
assert_eq "400 characters arrive as 300" "${long:0:300}" "$(logged curl.body)"
umlauts=${long//0/ü}
push mini "$umlauts" NTFY_URL=https://ntfy.example.com
assert_eq "the cut counts characters, not bytes" "600" "$(logged curl.body | wc -c | tr -d ' ')"

echo "macbook"
push macbook "it's \$HOME & \`done\`"
assert_eq "exit 0, silent" "0:" "$rc:$err"
assert_eq "one ssh call, no curl" "1:0" "$(calls ssh):$(calls curl)"
assert_eq "BatchMode, 8 s, the registry's peer" "3" "$(logged ssh.args | grep -c -x -e BatchMode=yes -e ConnectTimeout=8 -e mini)"
# run the remote command as the mini's shell would, against a scratch checkout of this script
mkdir -p "$TMP/mini/SourceRoot/dotfiles"
ln -s "$HERE" "$TMP/mini/SourceRoot/dotfiles/scripts"
remote=$(logged ssh.remote)
env -i HOME="$TMP/mini" PATH="$TMP/bin:/usr/bin:/bin" LOG="$TMP/log" NTFY_URL=https://ntfy.example.com /bin/sh -c "$remote"
assert_eq "the mini posts the message unchanged" "it's \$HOME & \`done\`" "$(logged curl.body)"

push macbook "$long"
case "$(logged ssh.remote)" in *"'${long:0:300}'") ok "400 characters are handed over as 300" ;; *) bad "400 characters are handed over as 300" ;; esac
push macbook "hi" STUB_SSH_RC=255
assert_eq "unreachable mini: exit 0, one line" "0:1" "$rc:$(lines)"
push macbook "hi" CLAUDE_PUSH_RELAYED=1
assert_eq "a relayed push is not relayed again" "0:0" "$rc:$(calls ssh)"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
