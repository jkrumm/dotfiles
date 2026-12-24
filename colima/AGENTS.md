# colima

**The mini runs its one Colima VM on demand** (`colima/docker-ondemand.py`, job `com.jkrumm.docker-ondemand`): the activator owns
`~/.colima/default/docker.sock` (a `DOCKER_HOST` reaches it), and `/var/run/docker.sock` (once the owner ran `make sudoers-install`) plus the `colima` context point at its own listener, `~/.colima/docker-front.sock`, which a start never removes. It starts the VM on
the first request and stops it after 15 minutes with no running container and no use. A stopped VM is healthy; a
failed start answers the client, fails the heartbeat's `colima` probe and backs off 10 minutes after the third time. Log:
`~/Library/Logs/docker-ondemand.log` (a cold start names the command that woke it).

- **A read that must not wake the VM or count as use** connects to `~/.colima/default/engine.sock` (lima's own socket, renamed),
  as `make mini-ps` does; `docker-ondemand.py check` reads the state without connecting at all. A stopped VM answers a plain listing (`docker ps`) empty, since no container runs, and `/_ping` and `/version` from the engine's last answers; it starts for nothing else. A connection that sent only GET and HEAD is not use; a VM a read started stops 2 minutes after its last read (`DOCKER_ONDEMAND_READ_IDLE_SECONDS`).
- **`colima stop` removes the `colima` docker context**, and makes `default` current (the CLI can also fail on `context not found`
  without touching a socket): the activator creates it again and selects it, never during a start, pointed at its own `~/.colima/docker-front.sock`, which a start does
  not take away. A check of the activator goes through the CLI, not only `curl`.
- **A start takes the public path away for its whole run:** lima binds its socket there and refuses to bind over the activator's
  link, so the link steps aside until `colima start` returns (about 25 s cold); a client that connects then finds no socket
  at `~/.colima/default/docker.sock` (a `DOCKER_HOST` pointed there). `/var/run/docker.sock` and the context point at the front socket, which waits for the VM instead.
- **Restart policies:** an idle stop happens with no container running. After a reboot or a VM crash with containers running, the
  activator starts the VM again by itself.

`make colima-{start,stop,restart,status}`. On the MacBook the VM stays always-on under the supervised brew service: never bare
`colima stop` or `brew services restart colima` there.
`colima-restart` applies `COLIMA_CPU`/`COLIMA_MEMORY` (mini **4/5/60**, MacBook **2/4/30**; ceilings; disk grows only via
recreate; the mini's 5 GiB is the Memory budget in `docs/devhost-health.md`, applied by `make colima-restart`, never by hand). On
the mini the VM mounts only `colima/mounts.mini.txt` (not `$HOME`): a new bind mount elsewhere shows an empty directory, so add its
path there first. Run `colima-restart` from the main checkout: the plist records the checkout it ran from. The default VM's
resolver is **derived at every start** (`colima/vm-dns-guest.sh`, an `after-boot` provision step written by
`colima/apply-provision.sh`; `colima/vm-dns.sh apply|check` on a running VM; the heartbeat's `colima` probe fails when no name
resolves in it). The probe also fails when the running VM's mounts differ from `colima/mounts.mini.txt` (`colima/mounts-check.sh`):
a list change lands at the next VM start. An out-of-memory kill in the guest is never answered by a second Colima VM
(`docs/devhost-health.md` §Colima revert signal says which kills count; the VPN has its own Apple `container` VM,
`rules/run-on-mini.md`). **Network:** the VM is on Colima's shared (NAT) network, with no LAN address of its own: the host reaches
containers through Colima's loopback forwards, so a container that needs the home's mDNS or layer 2 segment does not work in it.
`com.colima.docker-socket`, and the MacBook's supervised boot path (the inverted `KeepAlive` repair, the `sh.brew.*` rename):
`docs/remote-dev.md` → *launchd on the dev host*.
