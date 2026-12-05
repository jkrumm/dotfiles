# colima

`make colima-{start,stop,restart,status}` — never bare `colima stop` or `brew
services restart colima`, both fight the supervised boot path.
`colima-restart` applies `COLIMA_CPU`/`COLIMA_MEMORY` (mini **4/3.5/60**, MacBook
**2/4/30**; ceilings; disk grows only via recreate; the mini's 3.5 GiB is the Memory budget in
`docs/devhost-health.md`, applied by `make colima-restart`, never by hand). On the mini the VM mounts
only `colima/mounts.mini.txt` (not `$HOME`): a new bind mount elsewhere shows an empty directory, so add its path there
first. Run `colima-restart` from the main checkout: the plist records the checkout it ran from. The default VM's
resolver is **derived at every start** (`colima/vm-dns-guest.sh`, an `after-boot` provision step written by
`colima/apply-provision.sh`; `colima/vm-dns.sh apply|check` on a running VM; the heartbeat's `colima` probe fails when no name
resolves in it). The heartbeat's probe also fails when the running VM's mounts differ from `colima/mounts.mini.txt` (`colima/mounts-check.sh`): a list change lands at the next VM start only. **The mini runs one Colima VM, always on** (the import dashboard's nightly sandbox and test containers share it; an out-of-memory kill in the guest means `COLIMA_MEMORY=4`, never a second Colima VM, and `docs/devhost-health.md` §Colima revert signal says which kills count; the VPN has its own Apple `container` VM, `rules/run-on-mini.md`), and `make colima-restart` returns before the VM is down. **Network (mini):** the VM is **bridged** on `en0` (`COLIMA_NETWORK_MODE`, applied by `colima/apply-network.sh` in `colima-restart`), so it has its own LAN address on interface `col0` beside the NAT one (`eth0`, the default route and the resolver stay there). That is what lets a container with `network_mode: host` (Music Assistant, `make music-up`) see mDNS players. Colima fixes `network.mode` at creation and discards a change, so `apply-network.sh` also writes `~/.colima/_lima/colima/colima.yaml`, the file it reads back. Bridged mode runs `socket_vmnet` as root: the owner installs it once per colima upgrade with `colima/vmnet-install.sh` (`stage`, then `install` under sudo; it pins colima's own files by hash, and `colima-restart` refuses to start bridged without it, `vmnet-install.sh check`). The sudoers text is colima's and has a wildcard (`socket_vmnet --vmnet-mode bridged … *` as root for the login user); `scripts/sudoers.sh` does not own it. `make colima-network-check` proves the LAN address and that multicast reaches a host-network container. The host and other LAN machines both reach the VM's address (ping measured); doors still use Colima's loopback forwards. Back to NAT: `COLIMA_NETWORK_MODE=shared make colima-restart`. Full model — the inverted
`KeepAlive` repair, brew silently regenerating the plist on every `brew
services start/restart`/`brew upgrade colima`, the `sh.brew.*` rename,
`kickstart -k` not re-reading the plist, `com.colima.docker-socket` for the
Raycast Docker extension: `docs/remote-dev.md` → *launchd on the dev host*.
