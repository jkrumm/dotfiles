---
name: upgrade-deps
description: 'Upgrade dependencies — npm/bun projects (outdated check, researched majors, validation, commit) and machine updates on the MacBook and mini: Homebrew formulae and casks, third-party taps, Claude Code, herdr-core and the Herdr app, Tailscale, macOS. Use for "upgrade deps", "update both Macs", "brew upgrade".'
---

# Upgrade dependencies and machines

Read the one reference file for the ask, one level down in this directory. Each file stands alone.

| The ask | Read |
|-|-|
| Upgrade the npm or bun packages of a project | `npm.md` |
| Update a Mac or both Macs: brew formulae and casks, caddy, agent tooling, reboot, verify | `machine.md` |
| herdr-core, the Herdr app, `hc update`, a Herdr changelog | `herdr.md` |
| Tailscale on any node | `tailscale.md` |
| A `mini-brew-upgrade` or `mini-collie` drift finding, as a factory lead | `drift.md` |

"Update everything on both Macs" starts in `machine.md`, which names `herdr.md` and `tailscale.md` at their steps.

## Rules every branch needs

- **Never a bare `brew upgrade --cask`.** Casks are vendor binaries, so the release-age cooldown applies: a third-party tap or
  single-maintainer cask waits until its release is older than `minimumReleaseAge` in `~/.bunfig.toml` (3 days), and big
  vendors go now. `make update-inventory` prints each cask's verdict and the one `brew upgrade --cask --greedy <list>` line to
  run. The cooldown is overridden only on the owner's explicit ask, per command, never by editing the config or
  `scripts/brew-upgrade.sh`.
- **Drain before the mini changes.** On the owner's ask, `factory queue set drain` on the mini first; the mini's formula
  upgrade and the herdr-core update wait until no terminal there is `working` (`hc ls --json`); `factory queue set run` after
  `make doctor` is green. `machine.md` step 0 has the commands.
- **Never `ssh mini 'claude …'`.** The Max credential lives in the login keychain, which ssh cannot reach: claude comes up
  `Not logged in` and bills the API. Run it in a terminal on the mini. Every other mini command goes over ssh with `</dev/null`.
- **Never start or restart a core by hand, and never `FORCE=1`.** An agent runs `make herdr-core-update` for the mini only,
  in a quiet window; the MacBook's core is the owner's (`herdr.md`).
- **Never hand-roll a restart.** A reboot is `make planned-restart` (`machine.md` step 7), detached with `YES=1` from an agent.
- **Never upgrade a whole tree at once.** One named package at a time, with a reason (`rules/dependency-hygiene.md`), and
  never `bun update` or `npm update`.
- **Stop and hand over what needs a person:** `sudo` on the MacBook, Touch ID, a Full Disk Access grant, a prompt at a
  machine's screen, a macOS major. State it in one line and continue with the rest.
- **Compare a `make doctor` failure with its `persisted N runs` count** before blaming the upgrade.
