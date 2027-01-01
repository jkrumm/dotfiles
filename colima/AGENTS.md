# colima

**The mini runs no Docker VM** (owner, 2026-12-24: nothing should require it). No request starts it. `colima/docker-ondemand.py`
(job `com.jkrumm.docker-ondemand`; the name is from when it started the VM) owns `~/.colima/default/docker.sock` (a `DOCKER_HOST`
reaches it); `/var/run/docker.sock` (once the owner ran `make sudoers-install`) and the `colima` context point at its own listener,
`~/.colima/docker-front.sock`. It answers every Docker call with one line: native Postgres and the VPS are the way,
`make colima-start` starts the VM by hand, for the manual rows of vps and the work repo. A VM started by hand runs until
`make colima-stop`: nothing stops it idle, and nothing starts it after a reboot. Log: `~/Library/Logs/docker-ondemand.log`
(every start by hand and every VM up or stopped).

- **A start is `make colima-start`, never bare `colima start`:** lima binds its socket on the public path and refuses to bind over
  the daemon's link, so the `start` command moves the link aside for the start and the daemon then renames lima's socket to
  `~/.colima/default/engine.sock` and proxies to it. `make mini-ps` reads `engine.sock`; `docker-ondemand.py check` reads the state.
- **`colima stop` removes the `colima` docker context** and makes `default` current: the daemon creates it again and selects it,
  never during a start.
- **A stopped VM keeps its disk.** `~/.colima` stays as large as the last run left it, and the disk sweep only names it (`docs/disk.md`). Pruning it takes a start by hand: `make colima-start`, the prune, `colima ssh -- sudo fstrim -a` (or `scripts/disk-sweep.sh colima-trim`), then `make colima-stop`. Named volumes are data: list them with `docker volume ls` before any prune, and remove none without the owner.

`make colima-{start,stop,restart,status}`. On the MacBook the VM stays always-on under the supervised brew service: never bare
`colima stop` or `brew services restart colima` there.
`colima-restart` applies `COLIMA_CPU`/`COLIMA_MEMORY` (mini **4/5/60**, MacBook **2/4/30**; ceilings; disk grows only via
recreate; the mini's 5 GiB is the Memory budget in `docs/devhost-health.md`, applied by `make colima-restart`, never by hand). On
the mini the VM mounts only `colima/mounts.mini.txt` (not `$HOME`): a new bind mount elsewhere shows an empty directory, so add its
path there first. Run `colima-restart` from the main checkout: the plist records the checkout it ran from. The default VM's
resolver is **derived at every start** (`colima/vm-dns-guest.sh`, an `after-boot` provision step written by
`colima/apply-provision.sh`; `colima/vm-dns.sh apply|check` on a running VM; the heartbeat's `colima` probe fails when no name
resolves in it; the guest runs that step with its `sh` (dash), so keep it POSIX: `make colima-dns-test` runs the embedded copy under dash). The probe also fails when the running VM's mounts differ from `colima/mounts.mini.txt` (`colima/mounts-check.sh`):
a list change lands at the next VM start. An out-of-memory kill in the guest is never answered by a second Colima VM
(`docs/devhost-health.md` §Colima revert signal says which kills count; the VPN has its own Apple `container` VM,
`rules/run-on-mini.md`). **Network:** the VM is on Colima's shared (NAT) network, with no LAN address of its own: the host reaches
containers through Colima's loopback forwards, so a container that needs the home's mDNS or layer 2 segment does not work in it.
kiri and Apple's `container` were tried beside Colima and rejected (`docs/kiri-trial.md`, with what would reopen it).
`com.colima.docker-socket`, and the MacBook's supervised boot path (the inverted `KeepAlive` repair, the `sh.brew.*` rename):
`docs/remote-dev.md` → *launchd on the dev host*.
