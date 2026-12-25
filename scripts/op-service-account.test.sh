#!/usr/bin/env bash
# Hermetic suite for op-service-account.sh: stubbed op, ssh, secrets-run and seal, a real git
# repo with a bare origin standing in for dotfiles-private. Bash 3.2.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/op-service-account.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/op-sa-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0
ok()  { printf '  ok   %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL %s\n     %s\n' "$1" "${2:-}"; fail=$((fail + 1)); }
check() { local name=$1; shift; if "$@"; then ok "$name"; else bad "$name" "${out:-}"; fi; }

export HOME="$TMP/home" STATE="$TMP/state"
mkdir -p "$HOME/.local/bin" "$STATE" "$TMP/bin"
: >"$STATE/argv"; : >"$STATE/items"

cat >"$TMP/bin/op" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$STATE/argv"
case "$1 ${2:-}" in
  "--version "*) echo "${STUB_VERSION:-2.42.0}" ;;
  "account get") exit 0 ;;
  "vault get")
    # a token is refused every vault listed in $STATE/refused
    if [ -n "${OP_SERVICE_ACCOUNT_TOKEN:-}" ] && grep -qxF -- "$3" "$STATE/refused" 2>/dev/null; then
      echo "[ERROR] \"$3\" isn't a vault in this account." >&2; exit 1
    fi
    [ -z "${STUB_VAULT_ERR:-}" ] || { echo "$STUB_VAULT_ERR" >&2; exit 1; } ;;
  "item list") jq -Rn '[inputs | split("\t") | {title: .[0], id: .[0], vault: {name: .[1]}}]' <"$STATE/items" ;;
  "item get") jq -Rc '{value: .}' <"$STATE/vaults.$3" ;;  "item create")
    json=$(cat); title=$(jq -r .title <<<"$json")
    vault=""; while [ $# -gt 0 ]; do [ "$1" = --vault ] && vault=$2; shift; done
    printf '%s\t%s\n' "$title" "$vault" >>"$STATE/items"
    jq -r '.fields[] | select(.id == "vaults") | .value' <<<"$json" >"$STATE/vaults.$title"
    jq -r '.fields[] | select(.id == "credential") | .value' <<<"$json" >>"$STATE/saved" ;;
  "service-account create") echo "ops_SECRETTOKEN" ;;
  "user get")
    [ "${OP_SERVICE_ACCOUNT_TOKEN:-}" = ops_SECRETTOKEN ] || exit 1
    printf 'ID: x\nType:       %s\n' "${STUB_TYPE:-SERVICE_ACCOUNT}" ;;
  *) exit 1 ;;
esac
STUB
printf '#!/usr/bin/env bash\necho "$*" >>"$STATE/seed"\nexit "${STUB_SEED_RC:-0}"\n' >"$TMP/seed.sh"
cat >"$TMP/bin/ssh-stub" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$STATE/ssh"
case "$*" in
  *"keys[]"*) cat "$STATE/mini_keys" 2>/dev/null || true ;;
esac
STUB
printf '#!/usr/bin/env bash\necho ops_SECRETTOKEN\n' >"$TMP/bin/secrets-run"
chmod +x "$TMP"/bin/*
export PATH="$TMP/bin:$PATH" OP_SA_SEED="$TMP/seed.sh" OP_SA_SSH="$TMP/bin/ssh-stub"
export OP_SA_BACKEND_MARKER="$TMP/backend" SECRETS_PRIVATE_REPO="$TMP/private"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
echo op >"$TMP/backend"

git init -q --bare "$TMP/origin.git"
git clone -q "$TMP/origin.git" "$TMP/private" 2>/dev/null
printf '# refs\nop://alpha/a/x\nop://beta two/b/x\nop://beta two/c/x\n' >"$TMP/private/headless.refs"
printf 'op://workvault/w/x\n' >"$TMP/private/headless.iu.refs"
git -C "$TMP/private" add -A && git -C "$TMP/private" commit -qm init && git -C "$TMP/private" push -q -u origin HEAD

refs="$TMP/private/headless.refs"
sa_refs() { grep -c 'mini-service-account-' "$refs"; }
creates() { grep -c '^service-account create' "$STATE/argv"; }

out=$(bash "$SCRIPT" create 2>&1); rc=$?
check "create succeeds" test "$rc" -eq 0
line=$(grep '^service-account create' "$STATE/argv")
check "every list vault read+write" grep -qF -- '--vault alpha:read_items,write_items --vault beta two:read_items,write_items' <<<"$line"
check "the work list's vault is not granted" bash -c '! grep -q workvault "$STATE/argv"'
check "token saved through stdin" grep -qx ops_SECRETTOKEN "$STATE/saved"
check "token never in an argv" bash -c '! grep -q ops_SECRET "$STATE/argv"'
check "token never printed" bash -c '! grep -q ops_SECRET <<<"$1"' _ "$out"
check "ref added in the busiest vault" grep -qE '^op://beta two/mini-service-account-[0-9]+/credential$' "$refs"
check "list pushed" test "$(git -C "$TMP/private" rev-parse HEAD)" = "$(git -C "$TMP/origin.git" rev-parse HEAD)"
check "incremental seal" grep -qx -- --new-only "$STATE/seed"
check "proved on the mini" grep -q 'op-service-account.sh" check' "$STATE/ssh"

out=$(STUB_SEED_RC=3 bash "$SCRIPT" create 2>&1); rc=$?
check "second run succeeds, a partial seal included" test "$rc" -eq 0
check "second run creates no account" test "$(creates)" -eq 1
check "second run adds no line" test "$(sa_refs)" -eq 1

sleep 1  # the item title is a timestamp in seconds
printf 'op://gamma/g/x\n' >>"$refs"; git -C "$TMP/private" commit -qam gamma && git -C "$TMP/private" push -q
out=$(bash "$SCRIPT" create 2>&1); rc=$?
check "a new vault makes a new account" test "$rc.$(creates)" = 0.2
check "the old ref is replaced" test "$(sa_refs)" -eq 1
check "the old item is named for revocation" grep -q 'replaced accounts' <<<"$out"

printf 'op://Shared/s/x\n' >>"$refs"; git -C "$TMP/private" commit -qam shared && git -C "$TMP/private" push -q
out=$(bash "$SCRIPT" create 2>&1); rc=$?
check "a built-in vault is refused" test "$rc.$(creates)" = 1.2

# --- grants: without a file the arguments are today's, byte by byte -------------
git -C "$TMP/private" checkout -q HEAD~1 -- headless.refs && git -C "$TMP/private" commit -qm unshared && git -C "$TMP/private" push -q
argv_of() { grep '^service-account create' "$STATE/argv" | tail -n 1 | sed 's/mini-service-account-[0-9]*/NAME/'; }
check "no grants file: today's arguments" test "$(argv_of)" = "service-account create NAME --account tkrumm --raw --vault alpha:read_items,write_items --vault beta two:read_items,write_items --vault gamma:read_items,write_items"
grants="$TMP/private/service-account.grants"
commit_private() { git -C "$TMP/private" add -A headless.refs service-account.grants && git -C "$TMP/private" commit -qm x && git -C "$TMP/private" push -q; }
cached_keys() { printf '%s\n' "$@" >"$STATE/mini_keys"; }
latest_vaults() { cat "$STATE/vaults.$(tail -n 1 "$STATE/items" | cut -f1)"; }

printf '# grants\nalpha write # own\nbeta two read # shared\ngamma none # server\n' >"$grants"; commit_private
cached_keys 'op://alpha/a/x' 'op://gamma/g/x' 'op://gamma/dead/x'
sleep 1
out=$(bash "$SCRIPT" create 2>&1); rc=$?
check "an unlisted cached ref of a none vault stops create" test "$rc.$(creates)" = 1.2
check "… and is named" grep -qF 'op://gamma/dead/x' <<<"$out"

echo 'drop op://gamma/dead/x' >>"$grants"; commit_private
out=$(bash "$SCRIPT" create 2>&1); rc=$?
check "a drop line lets create run" test "$rc.$(creates)" = 0.3
check "write, read and none become arguments" test "$(argv_of)" = "service-account create NAME --account tkrumm --raw --vault alpha:read_items,write_items --vault beta two:read_items"
check "a changed grant does not reuse the old item" test "$(latest_vaults)" = "alpha,beta two:read,gamma:none"
check "the grants are printed before creating" grep -q 'grants (service-account.grants): alpha, beta two:read, gamma:none' <<<"$out"
check "the old items are named" grep -q 'replaced accounts' <<<"$out"

printf 'op://gamma/g/y\n' >>"$refs"; commit_private
out=$(bash "$SCRIPT" create 2>&1); rc=$?
check "a listed none ref missing after the seal ends red" test "$rc" -eq 1
check "… naming it and not asking to revoke" bash -c 'grep -qF "op://gamma/g/y" <<<"$1" && ! grep -q "replaced accounts" <<<"$1"' _ "$out"
printf 'alpha writ\n' >"$grants"; commit_private
out=$(bash "$SCRIPT" create 2>&1); rc=$?
check "a typo in a grant makes nothing" test "$rc.$(creates)" = 1.3
printf 'delta none\n' >"$grants"; commit_private
out=$(bash "$SCRIPT" create 2>&1); rc=$?
check "a grant for an unlisted vault makes nothing" test "$rc.$(creates)" = 1.3
printf 'beta two read\n' >"$grants"; commit_private
sleep 1
out=$(bash "$SCRIPT" create 2>&1); rc=$?
check "a vault without a line keeps read and write and is named" bash -c 'grep -q "no line, read + write as before: alpha, gamma" <<<"$1"' _ "$out"
printf 'gamma none\n' >>"$grants"; commit_private
check "no value in any argument" bash -c '! grep -q ops_SECRET "$STATE/argv"'

echo cache >"$TMP/backend"
out=$(bash "$SCRIPT" create 2>&1); rc=$?
check "create refuses the cache backend" test "$rc" -eq 1
out=$(STUB_VERSION=2.13.1 bash "$SCRIPT" check 2>&1); rc=$?
check "check fails on an old op" test "$rc" -eq 1

mkdir -p "$TMP/private/cache"; cache="$TMP/private/cache/secrets.enc.json"
bash "$SCRIPT" needed; check "needed: no cache means cannot tell" test $? -eq 126
echo '{"op://alpha/a/x":"ENC"}' >"$cache"
bash "$SCRIPT" needed; check "needed: no token cached" test $? -eq 0
out=$(bash "$SCRIPT" check 2>&1); rc=$?
check "check without a token exits 3" test "$rc" -eq 3
echo '{"op://alpha/mini-service-account-1/credential":"ENC"}' >"$cache"
bash "$SCRIPT" needed; check "needed: token cached" test $? -eq 1
out=$(bash "$SCRIPT" check 2>&1); rc=$?
check "check passes on SERVICE_ACCOUNT" test "$rc" -eq 0
check "check prints the type" grep -q 'Type: SERVICE_ACCOUNT' <<<"$out"
out=$(STUB_TYPE=MEMBER bash "$SCRIPT" check 2>&1); rc=$?
check "check fails on another type" test "$rc" -eq 1

# --- check --cut ---------------------------------------------------------------
echo '{"op://alpha/mini-service-account-9/credential":"ENC","op://gamma/g/x":"ENC","op://gamma/g/y":"ENC"}' >"$cache"
title=mini-service-account-9
printf '%s\talpha\n' "$title" >"$STATE/items"
echo 'alpha,beta two,gamma' >"$STATE/vaults.$title"; : >"$STATE/refused"
out=$(bash "$SCRIPT" check --cut 2>&1); rc=$?
check "check --cut fails on an account made without a cut" test "$rc" -eq 1
check "… while check stays green" bash "$SCRIPT" check
echo 'alpha,beta two:read,gamma:none' >"$STATE/vaults.$title"
out=$(bash "$SCRIPT" check --cut 2>&1); rc=$?
check "fails while the token reaches the none vault" test "$rc" -eq 1
echo gamma >"$STATE/refused"
out=$(bash "$SCRIPT" check --cut 2>&1); rc=$?
check "passes when refused, cached and no older item" test "$rc" -eq 0
: >"$STATE/refused"
out=$(STUB_VAULT_ERR='[ERROR] Too many requests' bash "$SCRIPT" check --cut 2>&1); rc=$?
check "a rate limit is no proof" bash -c '[ "$1" -eq 1 ] && grep -q "no proof" <<<"$2"' _ "$rc" "$out"
echo gamma >"$STATE/refused"
echo '{"op://alpha/mini-service-account-9/credential":"ENC","op://gamma/g/x":"ENC"}' >"$cache"
out=$(bash "$SCRIPT" check --cut 2>&1); rc=$?
check "fails on a listed none ref the cache lacks" test "$rc" -eq 1
echo '{"op://alpha/mini-service-account-9/credential":"ENC","op://gamma/g/x":"ENC","op://gamma/g/y":"ENC"}' >"$cache"
printf 'mini-service-account-1\talpha\n' >>"$STATE/items"
out=$(bash "$SCRIPT" check --cut 2>&1); rc=$?
check "fails while an older item is left" bash -c '[ "$1" -eq 1 ] && grep -q "older" <<<"$2"' _ "$rc" "$out"

echo; echo "  $pass passed, $fail failed"
[ "$fail" -eq 0 ]
