#!/usr/bin/env bash
# Hermetic test for colima/apply-network.sh: a temp colima.yaml, never the live one.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
fail=0
ok() { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }

cat >"$t/colima.yaml" <<'EOF'
cpu: 4
network:
  # Assign reachable IP address to the virtual machine.
  address: false

  # Network mode for the virtual machine (shared, bridged).
  mode: shared

  interface: en0
  preferredRoute: false
  dnsHosts: {}

# a top-level comment after the block
mode: untouched
address: untouched
EOF

[ "$("$here/apply-network.sh" "$t/colima.yaml" bridged en0)" = changed ] && ok "bridged changes" || bad "bridged changes"
grep -q '^  address: true' "$t/colima.yaml" && grep -q '^  mode: bridged' "$t/colima.yaml" && ok "address on, mode bridged" || bad "address on, mode bridged"
grep -q '^mode: untouched' "$t/colima.yaml" && grep -q '^address: untouched' "$t/colima.yaml" && ok "keys outside the block kept" || bad "keys outside the block kept"
grep -q '^  preferredRoute: false' "$t/colima.yaml" && grep -q '^# a top-level comment' "$t/colima.yaml" && ok "other lines kept" || bad "other lines kept"
cp "$t/colima.yaml" "$t/before"
[ "$("$here/apply-network.sh" "$t/colima.yaml" bridged en0)" = unchanged ] && cmp -s "$t/before" "$t/colima.yaml" && ok "second run is a no-op" || bad "second run is a no-op"
"$here/apply-network.sh" "$t/colima.yaml" shared en0 >/dev/null
grep -q '^  address: false' "$t/colima.yaml" && grep -q '^  mode: shared' "$t/colima.yaml" && ok "shared turns address off" || bad "shared turns address off"
"$here/apply-network.sh" "$t/colima.yaml" ring en0 >/dev/null 2>&1 && bad "a bad mode is refused" || ok "a bad mode is refused"
"$here/apply-network.sh" "$t/colima.yaml" bridged 'en0;x' >/dev/null 2>&1 && bad "a bad interface is refused" || ok "a bad interface is refused"
exit "$fail"
