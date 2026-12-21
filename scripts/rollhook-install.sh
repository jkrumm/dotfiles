#!/usr/bin/env bash
# Pinned-release installer for the `rollhook` CLI into ~/.local/libexec/rollhook. The binary is the rollhook server's own
# (`rollhook serve` runs it, every other verb is the client). The launcher scripts/rollhook.sh, linked as
# ~/.local/bin/rollhook, adds the server URL and a token. Same discipline as the other pinned-release installers:
# the release's checksums.txt must match ROLLHOOK_CHECKSUMS_SHA256 (so a replaced release is refused), the archive must
# match its line in that file, and only then is anything written. Bump ROLLHOOK_VERSION and ROLLHOOK_CHECKSUMS_SHA256
# together after reading the release notes (the sha256 of checksums.txt is the release asset's `digest` in
# `gh release view v<version> -R jkrumm/rollhook --json assets`). Idempotent: a no-op once the pinned version is installed.
#
# Test seams (tests only): ROLLHOOK_RELEASE_BASE (a file:// or http URL in place of GitHub), ROLLHOOK_LIBEXEC,
# ROLLHOOK_PLATFORM (darwin_arm64, linux_amd64, linux_arm64).
set -euo pipefail

ROLLHOOK_VERSION="${ROLLHOOK_VERSION:-1.30.0}"
ROLLHOOK_CHECKSUMS_SHA256="${ROLLHOOK_CHECKSUMS_SHA256:-5026dc0d06144c8175843d54d493080e69ab333eaf95df21376869a84c51654d}"
BASE="${ROLLHOOK_RELEASE_BASE:-https://github.com/jkrumm/rollhook/releases/download}"
DEST_DIR="${ROLLHOOK_LIBEXEC:-$HOME/.local/libexec/rollhook}"
DEST="$DEST_DIR/rollhook"

sha256() { shasum -a 256 "$1" | awk '{print $1}'; }
fail() { echo "    ✗ rollhook $ROLLHOOK_VERSION: $1" >&2; exit 1; }

platform="${ROLLHOOK_PLATFORM:-}"
if [ -z "$platform" ]; then
  case "$(uname -m)" in
    arm64 | aarch64) arch=arm64 ;;
    x86_64) arch=amd64 ;;
    *) fail "no release build for $(uname -m)" ;;
  esac
  platform="$(uname -s | tr '[:upper:]' '[:lower:]')_$arch"
fi
case "$platform" in
  darwin_arm64 | linux_amd64 | linux_arm64) ;;
  *) fail "no release build for $platform" ;;
esac

if [ -x "$DEST" ] && [ "$("$DEST" version --format plain 2>/dev/null || true)" = "rollhook $ROLLHOOK_VERSION" ]; then
  echo "    ✓ rollhook $ROLLHOOK_VERSION already installed"
  exit 0
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
tag="v$ROLLHOOK_VERSION"
archive="rollhook_$platform.tar.gz"
curl -fsSL -o "$TMP/checksums.txt" "$BASE/$tag/checksums.txt" || fail "cannot download checksums.txt"
curl -fsSL -o "$TMP/$archive" "$BASE/$tag/$archive" || fail "cannot download $archive"

actual="$(sha256 "$TMP/checksums.txt")"
[ "$actual" = "$ROLLHOOK_CHECKSUMS_SHA256" ] || fail "checksums.txt does not match the pin (expected $ROLLHOOK_CHECKSUMS_SHA256, got $actual)"
want="$(awk -v f="$archive" '$2 == f || $2 == "*" f {print $1}' "$TMP/checksums.txt")"
[ -n "$want" ] || fail "checksums.txt has no line for $archive"
actual="$(sha256 "$TMP/$archive")"
[ "$actual" = "$want" ] || fail "$archive checksum mismatch (expected $want, got $actual)"

mkdir "$TMP/out"
tar -xzf "$TMP/$archive" -C "$TMP/out" rollhook
chmod 0755 "$TMP/out/rollhook"
# The binary of another platform cannot be run here, so a cross-install trusts the checksum alone.
if [ -z "${ROLLHOOK_PLATFORM:-}" ]; then
  got="$("$TMP/out/rollhook" version --format plain 2>/dev/null || true)"
  [ "$got" = "rollhook $ROLLHOOK_VERSION" ] || fail "the binary reports '$got'"
fi

mkdir -p "$DEST_DIR"
install -m 0755 "$TMP/out/rollhook" "$DEST.new"
mv "$DEST.new" "$DEST"
echo "    ✓ rollhook $ROLLHOOK_VERSION installed to $DEST"
