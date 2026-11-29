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
  "account get"|"vault get") exit 0 ;;
  "item list") jq -Rn '[inputs | split("\t") | {title: .[0], id: .[0], vault: {name: .[1]}}]' <"$STATE/items" ;;
  "item get") jq -Rc '{value: .}' <"$STATE/vaults.$3" ;;
  "item create")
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
printf '#!/usr/bin/env bash\necho "$*" >>"$STATE/ssh"\n' >"$TMP/bin/ssh-stub"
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

echo; echo "  $pass passed, $fail failed"
[ "$fail" -eq 0 ]
