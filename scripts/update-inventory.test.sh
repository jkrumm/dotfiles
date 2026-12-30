#!/bin/bash
# Hermetic suite for update-inventory.sh's cask report: a held cask is named as held and never offered for upgrade.
# Stubbed brew, curl, gh, hc and factory first on PATH, a temporary HOME, --local; never the network or the mini.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/home/.config/secrets"
printf 'x' > "$TMP/home/.config/secrets/backend"   # neither Mac: no app or factory sections

pass=0; fail=0
assert_eq() { if [ "$2" = "$3" ]; then echo "  ok  $1"; pass=$((pass + 1)); else echo "  FAIL $1 (expected [$2], got [$3])"; fail=$((fail + 1)); fi; }

# stub brew: `outdated --cask` reports the casks in $OUTDATED; every cask downloads from a vendor host (verdict `go (vendor)`)
cat > "$TMP/bin/brew" <<'STUB'
#!/bin/sh
case "$1 ${2:-}" in
  "outdated --cask")
    sep=""; printf '{"casks":['
    for c in $OUTDATED; do
      printf '%s{"name":"%s","installed_versions":["1.0"],"current_version":"2.0"}' "$sep" "$c"; sep=,
    done
    printf ']}\n' ;;
  "info --cask") echo '{"casks":[{"url":"https://example.com/app.dmg"}]}' ;;
esac
STUB
printf '#!/bin/sh\necho "{\\"version\\":\\"1.0.0\\"}"\n' > "$TMP/bin/curl"
printf '#!/bin/sh\necho "hc 1.0.0"\n' > "$TMP/bin/hc"
for c in gh factory ssh; do printf '#!/bin/sh\nexit 1\n' > "$TMP/bin/$c"; done
chmod +x "$TMP/bin/"*

casks() {
  env PATH="$TMP/bin:$PATH" HOME="$TMP/home" XDG_CONFIG_HOME="$TMP/home/.config" HC_BIN="$TMP/bin/hc" CURL_BIN=curl \
    OUTDATED="$1" bash "$HERE/update-inventory.sh" --local | sed -n '/^-- casks$/,/^-- claude code$/p'
}

out=$(casks "tinycast other")
assert_eq "held cask: named with its reason" "  tinycast 1.0 -> 2.0  held: until its native extensions are released" "$(printf '%s\n' "$out" | grep '^  tinycast ')"
assert_eq "held cask: not in the upgrade line, the other one still is" "  upgrade now: brew upgrade --cask --greedy other" "$(printf '%s\n' "$out" | grep 'upgrade now:')"

out=$(casks "tinycast")
assert_eq "only held casks: nothing ready" "  nothing ready" "$(printf '%s\n' "$out" | grep 'nothing ready')"

echo "  $pass passed, $fail failed"
[ "$fail" -eq 0 ]
