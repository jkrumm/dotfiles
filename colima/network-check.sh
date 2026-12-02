#!/usr/bin/env bash
# Prove the default VM's bridged network: the guest has its own address on the host's LAN segment, and multicast reaches a
# container with host networking (a one-shot browse for AirPlay players, run-and-exit). Read-only; exit 1 names what is missing.
#   network-check.sh [--address-only] [<compose.yaml>]   the image to browse with is the one the compose file pins; --address-only
#   stops after the address check (what `make music-up` gates on: players asleep must not keep the service down)
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
address_only=0
if [ "${1:-}" = --address-only ]; then address_only=1; shift; fi
compose="${1:-$here/../config/mini/music-assistant/compose.yaml}"
iface="${COLIMA_NETWORK_IF:-en0}"
image=$(sed -n 's/^ *image: *//p' "$compose" | head -1)
[ -n "$image" ] || { echo "network-check: no image in $compose" >&2; exit 1; }

host_ip=$(ipconfig getifaddr "$iface" 2>/dev/null || true)
[ -n "$host_ip" ] || { echo "  ✗ the host has no address on $iface" >&2; exit 1; }
vm_ip=$(colima ssh -- ip -4 -o addr show col0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1)
[ -n "$vm_ip" ] || { echo "  ✗ the VM has no col0 interface: not bridged (colima/AGENTS.md §Network)" >&2; exit 1; }
if [ "${host_ip%.*}" != "${vm_ip%.*}" ]; then
  echo "  ✗ the VM address $vm_ip is not on the host's segment ($host_ip on $iface)" >&2
  exit 1
fi
echo "  ✓ the VM has $vm_ip on the segment of $iface ($host_ip)"
[ "$address_only" -eq 0 ] || exit 0

found=$(docker run --rm -i --network host --entrypoint python3 "$image" - <<'PY'
import time
from zeroconf import ServiceBrowser, Zeroconf

found = set()

class Listener:
    def add_service(self, zc, type_, name):
        found.add(name)
    def update_service(self, zc, type_, name):
        pass
    def remove_service(self, zc, type_, name):
        pass

zc = Zeroconf()
ServiceBrowser(zc, ["_airplay._tcp.local.", "_raop._tcp.local."], Listener())
time.sleep(8)
zc.close()
print("\n".join(sorted(found)))
PY
)
if [ -z "$found" ]; then
  echo "  ✗ no AirPlay player answered mDNS in a host-network container" >&2
  exit 1
fi
echo "  ✓ a host-network container sees the players:"
echo "$found" | sed 's/^/      /'
