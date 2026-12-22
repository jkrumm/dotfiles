#!/usr/bin/env bash
# rollhook.test.sh — regression harness for scripts/rollhook.sh (the launcher) and scripts/rollhook-install.sh.
#
# Hermetic: the binary and secrets-run are stubs, the release is a file:// tree built here. No network, no token.
#
# Usage: scripts/rollhook.test.sh   (exit 0 = all pass)

set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAUNCH="$HERE/rollhook.sh"
INSTALL="$HERE/rollhook-install.sh"
pass=0
fail=0
ok() { printf '  \033[32mok\033[0m   %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; [[ -n "${2:-}" ]] && printf '         %s\n' "$2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1" "expected [$2] got [$3]"; fi; }
assert_contains() { case "$3" in *"$2"*) ok "$1" ;; *) bad "$1" "[$3] does not contain [$2]" ;; esac; }
assert_not_contains() { case "$3" in *"$2"*) bad "$1" "[$3] contains [$2]" ;; *) ok "$1" ;; esac; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/rollhook-test.XXXXXX")" || exit 2
TMP="$(cd "$TMP" && pwd -P)"
trap 'rm -rf "$TMP"' EXIT
REC="$TMP/rec"
mkdir -p "$REC"

# ── launcher ───────────────────────────────────────────────────────────────────────────────────────────────────────────
cat >"$TMP/secrets-run" <<'STUB'
#!/bin/bash
printf '%s\n' "$2" >>"$REC/reads"
case "$2" in
  op://vps/config/DOMAIN) echo "example.test" ;;
  op://vps/rollhook/READ_TOKEN) echo "tok-read" ;;
  op://vps/rollhook/OPERATE_TOKEN) echo "tok-operate" ;;
  *) exit 1 ;;
esac
STUB
cat >"$TMP/bin" <<'STUB'
#!/bin/bash
printf 'args=%s url=%s token=%s\n' "$*" "${ROLLHOOK_URL:-}" "${ROLLHOOK_TOKEN:-}"
exit "${BIN_RC:-0}"
STUB
chmod +x "$TMP/secrets-run" "$TMP/bin"

run() { rm -f "$REC/reads"; REC="$REC" ROLLHOOK_BIN="$TMP/bin" ROLLHOOK_SECRETS_RUN="$TMP/secrets-run" bash "$LAUNCH" "$@"; }
reads() { cat "$REC/reads" 2>/dev/null | tr '\n' ' '; }

out="$(run status --format json)"
assert_eq "status passes its arguments, the read token and the URL" "args=status --format json url=https://rollhook.example.test token=tok-read" "$out"
out="$(run verify email-gateway --sha abc1234)"
assert_contains "verify uses the read token" "token=tok-read" "$out"
out="$(run deploy ghcr.io/x/y:1 --wait)"
assert_contains "deploy uses the operate token" "token=tok-operate" "$out"
out="$(run deploy ghcr.io/x/y:1 --dry-run)"
assert_contains "deploy --dry-run uses the read token" "token=tok-read" "$out"
out="$(run why email-gateway)"
assert_contains "why uses the read token" "token=tok-read" "$out"
out="$(run doctor)"
assert_contains "doctor uses the read token" "token=tok-read" "$out"
out="$(run status --check)"
assert_contains "status --check uses the read token" "token=tok-read" "$out"
out="$(run rollback web --dry-run)"
assert_contains "rollback uses the operate token" "token=tok-operate" "$out"
out="$(run logs 7c1e0b2a --follow)"
assert_contains "logs uses the read token" "token=tok-read" "$out"

for argv in "validate compose.yml" "version" "--version" "--help" "status --help" "deploy --help" "help" "" "frobnicate"; do
  # shellcheck disable=SC2086
  out="$(run $argv)"
  assert_eq "no secret read for [$argv]" "" "$(reads)"
  assert_not_contains "no token in the environment for [$argv]" "token=tok" "$out"
done

out="$(ROLLHOOK_TOKEN=mine ROLLHOOK_URL=https://other.test run status)"
assert_eq "a preset URL and token win and nothing is read" "args=status url=https://other.test token=mine" "$out"
assert_eq "a preset URL and token read no secret" "" "$(reads)"

BIN_RC=3 run rollback web >/dev/null
assert_eq "the CLI's exit code is the launcher's" "3" "$?"

out="$(ROLLHOOK_BIN="$TMP/bin" ROLLHOOK_SECRETS_RUN=/bin/false bash "$LAUNCH" status 2>&1)"; rc=$?
assert_eq "a secret that cannot be read exits 2" "2" "$rc"
assert_contains "and names the ref, never a value" "op://vps/config/DOMAIN" "$out"

out="$(run ship web 2>&1)"; rc=$?
assert_eq "ship without a token of the caller is refused with exit 2" "2" "$rc"
assert_eq "ship reads no secret" "" "$(reads)"
out="$(ROLLHOOK_TOKEN=mine run ship web)"
assert_eq "ship runs with the caller's token" "args=ship web url=https://rollhook.example.test token=mine" "$out"

for v in serve token; do
  out="$(run $v create --scope read 2>&1)"; rc=$?
  assert_eq "$v is refused with exit 2" "2" "$rc"
  assert_eq "$v reads no secret" "" "$(reads)"
done

out="$(ROLLHOOK_BIN="$TMP/missing" bash "$LAUNCH" status 2>&1)"; rc=$?
assert_eq "a missing binary exits 2" "2" "$rc"
assert_contains "and names the install target" "make -C ~/SourceRoot/dotfiles rollhook-install" "$out"

# ── installer ──────────────────────────────────────────────────────────────────────────────────────────────────────────
REL="$TMP/release/v9.9.9"
mkdir -p "$REL" "$TMP/pkg"
cat >"$TMP/pkg/rollhook" <<'STUB'
#!/bin/bash
[ "$1" = "version" ] && echo "rollhook 9.9.9"
STUB
chmod +x "$TMP/pkg/rollhook"
tar -C "$TMP/pkg" -czf "$REL/rollhook_darwin_arm64.tar.gz" rollhook
(cd "$REL" && shasum -a 256 rollhook_darwin_arm64.tar.gz >checksums.txt)
SUMS="$(shasum -a 256 "$REL/checksums.txt" | awk '{print $1}')"

install_run() {
  ROLLHOOK_VERSION=9.9.9 ROLLHOOK_CHECKSUMS_SHA256="$SUMS" ROLLHOOK_RELEASE_BASE="file://$TMP/release" \
    ROLLHOOK_LIBEXEC="$TMP/libexec" ROLLHOOK_PLATFORM=darwin_arm64 bash "$INSTALL" 2>&1
}

out="$(install_run)"; rc=$?
assert_eq "install succeeds" "0" "$rc"
assert_contains "install says where" "$TMP/libexec/rollhook" "$out"
assert_eq "the binary is executable" "yes" "$([ -x "$TMP/libexec/rollhook" ] && echo yes)"

out="$(ROLLHOOK_VERSION=9.9.9 ROLLHOOK_CHECKSUMS_SHA256="$SUMS" ROLLHOOK_RELEASE_BASE="file:///nonexistent" ROLLHOOK_LIBEXEC="$TMP/libexec" bash "$INSTALL" 2>&1)"
assert_contains "an installed pinned version is a no-op without the network" "already installed" "$out"

rm -rf "$TMP/libexec"
out="$(ROLLHOOK_VERSION=9.9.9 ROLLHOOK_CHECKSUMS_SHA256="$(printf 'x' | shasum -a 256 | awk '{print $1}')" ROLLHOOK_RELEASE_BASE="file://$TMP/release" ROLLHOOK_LIBEXEC="$TMP/libexec" ROLLHOOK_PLATFORM=darwin_arm64 bash "$INSTALL" 2>&1)"; rc=$?
assert_eq "a checksums.txt that differs from the pin is refused" "1" "$rc"
assert_eq "and nothing is installed" "" "$(ls "$TMP/libexec" 2>/dev/null)"

echo corrupt >>"$REL/rollhook_darwin_arm64.tar.gz"
out="$(install_run)"; rc=$?
assert_eq "an archive that differs from checksums.txt is refused" "1" "$rc"
assert_contains "and the mismatch is named" "checksum mismatch" "$out"
assert_eq "and nothing is installed after it" "" "$(ls "$TMP/libexec" 2>/dev/null)"

out="$(ROLLHOOK_VERSION=9.9.9 ROLLHOOK_CHECKSUMS_SHA256="$SUMS" ROLLHOOK_RELEASE_BASE="file://$TMP/release" ROLLHOOK_LIBEXEC="$TMP/libexec" ROLLHOOK_PLATFORM=windows_amd64 bash "$INSTALL" 2>&1)"; rc=$?
assert_eq "a platform without a build is refused" "1" "$rc"

echo
echo "rollhook: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
