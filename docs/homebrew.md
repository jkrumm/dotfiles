# Homebrew — Brewfile as supply-chain audit trail, and why auto-upgrade stays off

The commands and one-line rules are in §Commands and rules at the end; the rest is the full rationale.

## Brewfile is the source of truth, not the machine

All brew-managed packages are declared in **`Brewfile`** (repo root) — the single
source of truth (full machine manifest: taps + formulae + casks). `make setup`
installs from it in one `brew bundle install` step (`_setup-packages`), so the
per-tool `brew install` lines are gone from the Makefile; each `_setup-*` step now
only *configures* (links config, runs services, wires the VM). **npm-global and
uv tools stay Makefile-managed** — they need Node/uv on PATH,
not ready that early in bootstrap — so the Brewfile is deliberately brew-native
only.

Keep it honest (the Brewfile's **git history is the supply-chain audit trail** —
nothing joins the manifest without a reviewed diff):

- `make brew-check` — verify machine == Brewfile (read-only).
- `make brew-diff` — list installed-but-undeclared packages (dry-run).
- `make brew-dump` — regenerate from machine (brew-native only; preserves the header), then **review the git diff** before committing.

Adding a brew package: `brew install X` → `make brew-dump` → review diff → commit
(or edit `Brewfile` → `brew bundle install`). Source of truth is the **file**, not
the machine.

**Hardening** lives in `config/zsh/brew.zsh`: `HOMEBREW_REQUIRE_TAP_TRUST=1`
(refuse untrusted third-party taps). `_setup-packages` auto-runs `brew trust` on exactly
the taps the Brewfile declares **before** `brew bundle` — otherwise a declared-but-untrusted
tap makes bundle refuse and abort the whole manifest on a fresh machine (this once silently
skipped colima/docker). Self-maintaining: trust follows the vetted manifest, no hardcoded list.
Other hardening: `HOMEBREW_NO_INSECURE_REDIRECT=1`, `HOMEBREW_NO_ANALYTICS=1` (also `brew analytics
off`). Auto-*update* (metadata refresh) stays on.

## Upgrading — `make brew-upgrade`

Auto-*upgrade* (unattended `brew upgrade`) stays off, but **not for the reason
this file claimed for months**. It said "auto-upgrade is the npm-style risk",
which is a dependency-hygiene rule applied to the wrong ecosystem: a
homebrew/core formula is a reviewed PR built into a bottle by Homebrew's own
CI, not a maintainer publishing a tarball straight to a registry with a
`postinstall` hook. Nothing on either machine has ever come from outside
homebrew/core, homebrew/cask, or the four vetted taps. So the cooldown
argument, which is the whole defence in npm, buys almost nothing here — while
sitting on unpatched `libssh2`/`libarchive`/`sqlite` point releases costs
something real.

**The actual hazard is silent config revert.**
Each of these has local machinery bolted on top that an upgrade destroys with
no error:

| Package | What an upgrade breaks | Visible after |
|-|-|-|
| `caddy` | replaces the xcaddy-built binary; `dns.providers.cloudflare` vanishes | ~60 days, when the wildcard cert fails to *renew* |
| `colima` | regenerates the plist, restoring the inverted `KeepAlive {SuccessfulExit=true}` and the direct `colima start -f` | only after a *dirty* shutdown, when the failed start is never retried — i.e. the power cut this setup exists to survive |
| `tcc-check` | not a package: `brew-upgrade.sh` asserts that every LaunchAgent program is still classified (`docs/tcc.md`). herdr-core is **not a brew package any more**: it is upstream's `Herdr Core.app`, installed by the official installer and updated only by `make herdr-core-update` (`docs/herdr-core.md`); a Homebrew core has no bundle identity and `hc update` refuses it | a program moved onto a versioned path or ad-hoc signed, its file-access grant silently gone |
| `1password-cli` | moves op to a new versioned Caskroom path, orphaning the TCC grants keyed on the old one | the next `make secrets-seed`, as a macOS "op möchte auf Daten aus anderen Apps zugreifen" dialog blocking the reseal |
| `container` | moves the runtime to a new Cellar path, losing its Local Network grant | published ports fail until Allow is clicked on the mini's screen |

For op, re-add
`/opt/homebrew/Caskroom/1password-cli/<ver>/op` to Full Disk Access by hand
(`open -R` the path, drag it into the pane). FDA supersedes the
`SystemPolicyAppData` check op's desktop-app handshake trips, so one grant
covers it — and the assertion reports *unassertable* rather than *missing*
when it cannot read the TCC databases, which is what happens whenever the
upgrade is driven from an agent session instead of a terminal.

`scripts/secrets-seed.sh` prints this same instruction (the resolved `op` path) and
**aborts at the first access failure** instead of falling back to per-ref reads —
every extra `op` process would raise its own dialog, and Allow does not persist.
Only a real ref error falls back per-ref. Design: dotfiles-private `docs/design.md` D5.

Homebrew 6 also **renames** what it regenerates — `homebrew.mxcl.<name>` →
`sh.brew.<name>`, written on the next `brew services start|restart` (the old file
is deleted then, not at upgrade time). Both names are therefore live across the
two Macs, so nothing here hardcodes one: `scripts/lib/brew-service.sh` resolves
plist/label/launchctl-target by service name and `brew-upgrade.sh`'s colima assertions go through it. The `tcc-check` assertion makes no `hc` call (which would auto-start a stray core). A hardcoded old path does not error — it reports
"not registered here — skipping", which is the invariant silently unasserted.

**A pin needs its dependencies pinned too, or it rots**: `mosh` sat pinned at a
working version while `protobuf` upgraded underneath it and the dylib link broke,
which is why it was deleted rather than re-pinned. Pinned: `blueutil`, `caddy`, `container` and `tailscale` (`make tailscale-upgrade`, `docs/tailnet.md` §Updates).

`container` stays pinned and is upgraded only by `make brew-upgrade-container` (below): its upgrade also stops container services, and the replacement runtime needs a Local Network grant on the mini's screen. The stable-looking `/opt/homebrew/opt/container` and `/opt/homebrew/bin/container` are symlinks into the versioned Cellar, not stable runtime binary paths; they do not preserve the grant across the move.

**`colima` is asserted but deliberately not pinned.** Pinning caddy costs
nothing — it is stable and its local machinery is rebuilt by a named target.
colima is the Docker runtime and holds the VM; pinning it means sitting on an
unpatched hypervisor to protect a two-key plist that `make colima-restart`
re-converges anyway. It gets the post-upgrade assertion and a 5-minute health
check instead — the same trade with the failure made loud rather than prevented.

**`brew pin` is the enforcement, not a hold list some script knows about.**
`brew upgrade` skips pinned formulae and refuses a named `brew upgrade caddy`
outright, so the guard holds for a bare command typed by hand six months from
now. `_setup-packages` converges the pins on every `make setup`, so a fresh
machine is protected before `caddy-dns-build` has run even once.

| Command | Does |
|-|-|
| `make brew-upgrade` | Converge pins, upgrade outdated **homebrew/core formulae**, then assert the invariants above |
| `make brew-upgrade-dry` | True no-op preview — reports what *would* be pinned/upgraded and touches nothing |
| `make brew-upgrade-container` | The one upgrade of the held `container` formula (§Upgrading container) |

A real `make brew-upgrade` takes a pid lock (`~/.local/state/brew-upgrade/lock`) and refuses
a second concurrent run, naming the holder; `--dry-run` and `--pins-only` ignore it. The
upgrade itself runs under an idle watchdog: no output and no write under
`~/Library/Logs/Homebrew` for `BREW_UPGRADE_IDLE_SECS` (default 20 min) kills the whole
brew process tree and fails the run, instead of holding the brew lock for hours (a source
build wedged 2h40m on 2026-09-20 right after brew warned of a pending Command Line Tools
update; the message names that cause when brew printed the warning). Install the pending
CLT/macOS update (`make mini-macos-update`), then re-run.

Casks and third-party-tap formulae are **reported, never auto-upgraded** —
casks are vendor binaries (Homebrew ships the metadata, the bits come from the
vendor), which is where the release-age cooldown genuinely applies. Those go
through `/upgrade-deps`. An outdated held package is reported with its deliberate
follow-up.

**That cask exclusion is a preference, not a guarantee — unlike the caddy pin.** A bare `brew upgrade` upgrades casks too (it says so: *"Homebrew will
now attempt to upgrade casks with `auto_updates true`"*), and casks are
deliberately left unpinned. Pinning them all would mean hand-maintaining a list
that silently stops receiving security updates — a worse trade than a soft
preference honoured by the command you normally reach for. caddy is pinned
because *its* failure mode is silent config revert, which no amount of care at
the keyboard catches after the fact.

**It asserts rather than assumes the pin protected anything** — a dependency
upgrade can relink a dependent, so after upgrading it re-checks the caddy DNS
module directly (dev-host-gated on the `cache` backend marker, the same gate
`caddy-dns-build` uses) and re-checks that every held package is still pinned. `--dry-run` deliberately does *not* converge pins: a `-dry` target that
mutates machine state is the surprise `makefile-conventions.md` exists to
prevent, and it is the command you reach for precisely because you are not ready
to touch anything.

### Upgrading `container`

Run `make brew-upgrade-container` only when someone can get to the mini's screen right after: the formula's
`post_install` runs `ensure-container-stopped.sh -a`, which boots every container service out of its launchd domains, so
the VPN sidecar colleagues use goes down with it. It takes the same lock as `make brew-upgrade` (neither starts while the
other runs), unpins, upgrades `container` alone and pins it again on success, failure and Ctrl-C. It then waits up to 5 min
(`BREW_UPGRADE_SIDECAR_WAIT_SECS`) for the sidecar its supervisor restarts, if one was running before (or `container list` could not say). When nothing is
outdated it touches nothing.

It is not finished when it exits: at the mini's screen click *Allow* for Local Network (or System Settings → Privacy &
Security → Local Network → `container-runtime-linux`), then prove it with
`make -C ~/IuRoot/epos-tool-athena/vpn doctor`.

A `kill -9` or a power cut during the upgrade can leave the pin off. Every real `make brew-upgrade` and `make setup` pins
the held formulae before anything upgrades, and `make doctor` warns on the missing pin.

## Mac upkeep — `mole` and `stats`

`mole` is the free GPL CLI behind mole.fit, not the paid $19 GUI app, and it
replaces AppCleaner. `mo uninstall <app>` removes an app with its leftovers;
`mo clean --dry-run` previews cache and leftover cleanup (run it without `-n`
only after reading the preview); `mo analyze` is the disk treemap. `stats` stays
the menu-bar monitor — `mo status` is a TUI, so it is an alternative to opening
Stats, not a replacement for the bar.

## Commands and rules (moved from the root AGENTS.md)

`Brewfile` (repo root) is the single source of truth — taps + formulae + casks —
and **its git history is the supply-chain audit trail**. `make setup` installs it
in one `brew bundle install`; npm-global and uv tools stay Makefile-managed.

| Command | Does |
|-|-|
| `make brew-check` | Verify machine == Brewfile (read-only) |
| `make brew-diff` | List installed-but-undeclared packages (dry-run) |
| `make brew-dump` | Regenerate from machine — then **review the git diff** |
| `make brew-upgrade` | Converge pins, upgrade outdated homebrew/core formulae, assert the invariants |
| `make brew-upgrade-dry` | True no-op preview — touches nothing, does not converge pins |
| `make brew-upgrade-container` | Deliberate upgrade of the held `container` formula (§Upgrading `container`) |

Adding a package: `brew install X` → `make brew-dump` → review diff → commit.
Hardening (`config/zsh/brew.zsh`): `HOMEBREW_REQUIRE_TAP_TRUST=1` (setup trusts
exactly the Brewfile's declared taps *before* bundling, or an untrusted tap aborts
the whole install), plus `NO_INSECURE_REDIRECT` / `NO_ANALYTICS`. Auto-*update*
(metadata) stays on.

**Auto-upgrade stays off because of silent config revert, not supply chain**: caddy's DNS module, colima's plist and
op's TCC grant each revert on an unrelated brew upgrade, invisible until the failure it caused; `make brew-upgrade`
asserts them. Pins: **`blueutil`**, **`caddy`** (its dependencies too), **`container`**, and **`tailscale`** (`make tailscale-upgrade`, `config/AGENTS.md` §Codex, OpenCode, tailnet); `colima` is unpinned on purpose. herdr-core is not a brew package. Casks and third-party taps are reported,
never auto-upgraded — route them through `/upgrade-deps`. Invariants: `docs/homebrew.md`.
