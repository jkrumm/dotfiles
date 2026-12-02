#!/usr/bin/env bash
# Set `network.address`, `network.mode` and `network.interface` in a colima.yaml; everything else is kept byte for byte.
# Idempotent; prints "changed" or "unchanged". Applied on the next `colima start`.
#   apply-network.sh <colima.yaml> shared|bridged <interface>
# bridged turns `address` on (a LAN address needs it); shared turns it off, which is how the VM ran before.
# Bridged mode also needs the root pieces of colima/vmnet-install.sh, or the start fails.
set -euo pipefail

yaml="${1:?colima.yaml}"
mode="${2:?shared|bridged}"
iface="${3:?interface}"
[ -f "$yaml" ] || { echo "apply-network: $yaml is missing" >&2; exit 1; }
case "$mode" in
  bridged) address=true ;;
  shared) address=false ;;
  *) echo "apply-network: mode must be shared or bridged, got '$mode'" >&2; exit 1 ;;
esac
[[ "$iface" =~ ^[a-z]+[0-9]+$ ]] || { echo "apply-network: not an interface name: $iface" >&2; exit 1; }
grep -q '^network:' "$yaml" || { echo "apply-network: $yaml has no network: block" >&2; exit 1; }

out=$(mktemp)
trap 'rm -f "$out"' EXIT
awk -v address="$address" -v mode="$mode" -v iface="$iface" '
  /^network:/ { inblock = 1; print; next }
  inblock && /^[^ \t#]/ { inblock = 0 }
  inblock && /^  address:/ { print "  address: " address; next }
  inblock && /^  mode:/ { print "  mode: " mode; next }
  inblock && /^  interface:/ { print "  interface: " iface; next }
  { print }
' "$yaml" >"$out"

if cmp -s "$out" "$yaml"; then
  echo unchanged
else
  cat "$out" >"$yaml"
  echo changed
fi
