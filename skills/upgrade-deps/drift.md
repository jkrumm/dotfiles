# A mini-drift finding (factory lead)

A `mini-brew-upgrade` or `mini-collie` finding (`make drift-findings`, the weekly hygiene probe) names its fix in the evidence.

1. Run that command on the mini.
2. Run `make doctor` on the mini and compare its failures with their `persisted N runs` count.
3. Stop. This overrides `machine.md` steps 7 and 8 for these findings: a reboot the upgrade needs goes in the Issue, never
   `planned-restart` from a lead.

Tailscale, macOS, the Herdr core and the caddy pins are never filed as findings: they stay report-only on the Kuma monitor.
