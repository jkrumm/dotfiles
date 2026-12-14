# Tailscale

Tailscale is not part of `make brew-upgrade`: it is held on the mini, and its restart ends the ssh session doing it. Run it from
the MacBook, at home, on every machine that is behind.

1. `make tailscale-status` shows each daemon against the latest stable. Read the daemon, never the CLI: a poured package
   advances the CLI while the old daemon keeps serving.
2. `make tailscale-upgrade [HOST=homelab|vps|mini]` upgrades one node at a time, then proves the daemon answers on a fresh
   connection (8 to 12 s per node, measured 2026-11-06; containers and Funnel stay untouched). Homelab and the mini take one Touch ID
   each, so the owner is at the MacBook.
3. Reboot the mini afterwards only through `machine.md` step 7.

Linux auto-update stays on but lags a release by a week or more, which is why the daily drift check names a behind server. The
MacBook and iPhone update through the App Store, which can trail the stable feed. A macOS major is never part of this run.
The mechanism, the watchdog and the fallbacks: `docs/tailnet.md` §Updates.
