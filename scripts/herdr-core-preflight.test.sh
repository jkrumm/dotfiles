#!/bin/bash
# Hermetic test for herdr-core-preflight.sh's live-agent step: a failed or unreadable `hc ls` refuses the update
# (FORCE or not), a working agent exits 5, an idle core passes. Stubs for hc, curl, codesign, spctl and uname.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fail() { echo "herdr-core-preflight.test.sh: FAIL: $*" >&2; exit 1; }

mkdir -p "$T/bin" "$T/pkg/Herdr Core.app"
tar -czf "$T/core.tgz" -C "$T/pkg" "Herdr Core.app"
sha=$(shasum -a 256 "$T/core.tgz" | cut -d' ' -f1)
printf '{"version":"9.9.9","targets":{"macos-aarch64":{"url":"https://x.test/core.tgz","sha256":"%s"}}}\n' "$sha" >"$T/latest.json"

cat >"$T/bin/curl" <<'S'
#!/bin/bash
out=""; url=""
while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift ;; -*) ;; *) url="$1" ;; esac; shift; done
case "$url" in
  *latest.json) cat "$T/latest.json" ;;
  *core.tgz) cp "$T/core.tgz" "$out" ;;
  *) exit 1 ;;
esac
S
cat >"$T/bin/hc" <<'S'
#!/bin/bash
[ "$1" = --version ] && { echo "hc 0.1.0"; exit 0; }
printf '%s' "$LS_OUT"; exit "${LS_RC:-0}"
S
cat >"$T/bin/codesign" <<'S'
#!/bin/bash
[ "$1" = -dr ] && echo 'designated => identifier "x"'
exit 0
S
printf '#!/bin/bash\nexit 0\n' >"$T/bin/spctl"
printf '#!/bin/bash\necho arm64\n' >"$T/bin/uname"
chmod +x "$T/bin/"*

export T
run() { # LS_OUT [LS_RC] [FORCE]
  msg=$(LS_OUT="$1" LS_RC="${2:-0}" FORCE="${3:-0}" PATH="$T/bin:$PATH" HC_BIN="$T/bin/hc" CURL_BIN="$T/bin/curl" \
    LATEST_URL=https://x.test/latest.json APP_PATH="$T/pkg/Herdr Core.app" \
    bash "$HERE/herdr-core-preflight.sh" 2>&1); rc=$?
}

run '{"terminals":[{"address":"t1","status":"idle"}]}'
[ "$rc" = 0 ] || fail "idle core must pass: rc=$rc $msg"
case "$msg" in *"no agent mid-turn"*) ;; *) fail "idle message: $msg" ;; esac
run '{"terminals":[{"address":"t1","status":"working"}]}'
[ "$rc" = 5 ] || fail "working agent must exit 5: rc=$rc $msg"

refused() { # label
  [ "$rc" != 0 ] || fail "$1 must refuse: $msg"
  case "$msg" in *"no agent mid-turn"*) fail "$1 read as idle: $msg" ;; esac
  case "$msg" in *'`hc ls`'*) ;; *) fail "$1 must name the command: $msg" ;; esac
}
run '' 1; refused "a failed hc ls"
run '' 1 1; refused "a failed hc ls under FORCE=1"
run 'not json'; refused "unreadable JSON"
run ''; refused "an empty answer"
run '{"error":{"kind":"x"}}'; refused "an answer with no terminal list"

echo "herdr-core-preflight.test.sh: ok"
