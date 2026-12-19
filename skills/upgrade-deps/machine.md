# Machine mode: update both Macs

`make brew-upgrade` upgrades homebrew/core formulae only and reports the rest. This runbook is everything else, on **both** Macs.
Skip the project phases. The mini is reached with `ssh mini '<cmd>' </dev/null`: a cask upgrade that reads stdin hangs
headless, and `factory` needs `PATH=$HOME/.local/bin:/opt/homebrew/bin:$PATH` in front of it there.

0. **Converge, inventory and drain.**
   - Bring the MacBook's checkout level first: `git -C ~/SourceRoot/dotfiles pull --rebase`, then `make setup` when new
     LaunchAgents or links came in (a stale checkout fails `make doctor` on architecture-map drift).
   - `make update-inventory` on the MacBook prints both Macs, read-only (`--local` for one Mac). It refreshes the brew index
     and gives each cask a verdict (step 2), the Claude Code versions and the mini's `working terminals:` line.
   - On the owner's update ask, drain the mini's factory first: `factory queue set drain --until <iso, a few hours ahead>
     --reason "<why>"` on the mini.
   - Casks and the MacBook go now. The mini's formula upgrade and the herdr-core update wait until no terminal on the mini is
     `working`: `hc ls --json` there, `.terminals[] | select(.status=="working")`, which is the inventory's line. Do not read
     the factory's `working` count: it also counts Issues waiting on a timer. Go earlier only for the leads the owner accepts.
   - After step 8, `factory queue set run` on the mini.
1. **Formulae first:** `make brew-upgrade-dry`, then `make brew-upgrade`. A `brew link` failure aborts the assertions:
   `brew link --overwrite --dry-run X` names the conflict, a stray non-brew file (a vendor installer binary, pip leftovers in
   `site-packages`). Move it aside, `brew link --overwrite X`, and re-run `make brew-upgrade` until it prints its assertions.
2. **Cooldown, per cask.** The inventory prints each cask's verdict (`go`, `go (vendor)`, `wait until <date>`, `check by hand`)
   and one `brew upgrade --cask --greedy <list>` line for the `go` ones: run that line. Big vendors (1Password, OpenAI,
   Spotify, Zed, …) go now. A third-party tap or single-maintainer cask waits until its release is older than
   `minimumReleaseAge` in `~/.bunfig.toml` (3 days); the `oven-sh/bun` tap formula too, and it moves only through the Bun step in 6. Never a bare `brew upgrade --cask`.
3. **Fixups after casks:**
   - `1password-cli` moves op to a new versioned path: re-add it to Full Disk Access **by hand** on the MacBook
     (`docs/homebrew.md` has the path and the steps).
   - Obsidian on the mini: `pgrep -x Obsidian || open -a Obsidian`; it is an agent door.
   - A checksum mismatch: never `--no-quarantine` or skip the check; retry later.
   - A cask whose app is gone and that the Brewfile does not declare: `brew uninstall --cask --force X`, which also
     autoremoves orphaned deps.
   - A cask whose `/Applications` bundle is root-owned needs `sudo`: hand it to the human; the MacBook has no passwordless
     sudo.
4. **Held formulae** print their own follow-up. caddy on the mini needs sudo: `brew unpin caddy && brew upgrade caddy
   </dev/null` over ssh, then `op read "op://Private/mac-mini-server/password" --account tkrumm | ssh mini 'cd
   ~/SourceRoot/dotfiles && make caddy-dns-build'`, then `brew pin caddy`.
5. **Tailscale, every machine:** read `tailscale.md`. A macOS major is never unattended on the mini.
6. **Agent tooling, and what is running.** Installed is not running; check both.
   - **Claude Code** self-updates on both Macs (`autoUpdatesChannel`). The inventory compares `~/.local/bin/claude --version`
     with npm latest; when behind, run `claude update` on that Mac. On the mini, run it in a terminal there, never `ssh mini
     'claude …'`: the login keychain is out of reach over ssh.
   - **Cooldown override** only on the owner's explicit ask for "recent agent tooling", per command (`brew upgrade --cask
     <name>`), never by editing `minimumReleaseAge` or `brew-upgrade.sh`.
   - **Hermes: never a bare `hermes update`.** It autostashes the local patches and restarts the gateway unpatched. Run the
     `hermes-update` skill (in the `hermes-agent` repo) through an agent in the mini's `hermes-agent` workspace
     (`rd work hermes-agent` + `rd say`); `make patch-check` there must end green.
   - **herdr-core and the Herdr app:** read `herdr.md`.
   - **collie:** `make collie-upgrade` on the mini. Read the scope it prints; unattended needs `COLLIE_UPGRADE_YES=1`. A phone
     refused after the upgrade re-pairs with `make collie-pair`.
   - **Pinned npm and binary tools** (`FALLOW_VERSION` in the Makefile): bump the pin, `make _setup-tools` on the mini, install
     the same version on the MacBook.
   - **Bun (the system formula, `oven-sh/bun/bun`), both Macs, in this order.** A plain `brew upgrade` cleans up and deletes
     the old Cellar path under running services (`process.execPath` spawns then fail with ENOENT), so never a bare one.
     1. `make bun-upgrade`: that formula only, cleanup off, no restart; it prints both versions and the bun processes
        still on the old path.
     2. Set `.bun-version` to the new version (the doctor's pin; the `bun` section fails on any other).
     3. Restart each service through its own deploy (`make deploy` of its repo; `make deploy` here for the LaunchAgents).
     4. Proofs: `make bun-upgrade` again prints "no bun process on an old path", and `make doctor` is green. On the mini,
        macOS asks again for **Removable Volumes** for the new `bun` (`docs/external-ssd.md` §TCC): a click at its screen
        (Errand, need hands), proven by `external volume present` in `~/Library/Logs/devhost-health.log`.
     5. `make bun-cleanup`: removes `~/.bun/bin/bun` and `bunx`, then `brew cleanup oven-sh/bun/bun`. It refuses, naming
        them, while a process runs from an old path or a plist in `~/Library/LaunchAgents` names `~/.bun/bin/bun`.
     - Way back before step 5: `brew install oven-sh/bun/bun@<old> && brew unlink bun && brew link --overwrite bun@<old>`.
   - **Bun services:** in agent-workflows on the mini, `make install-opencode` (the pinned OpenCode), then `make deploy`
     (rolls the LaunchAgents to the new release).
   - **macOS:** majors are held by policy; drift-check reports them as info. Same-major companions (CLT, Safari) install with
     the exact label from `softwareupdate -l` (e.g. `Command Line Tools for Xcode 27.0-27.0`); the mini's pending macOS update
     is applied through step 7.
7. **Reboot the mini** when the upgrades need one (node, llvm, postgis, Safari, Tailscale) and no macOS update is pending:
   `REASON=maintenance make planned-restart`, `DRY_RUN=1` first, in a quiet hour from `factory read flow`. It drains the
   queue, tells the leads, waits for merge windows and deploys, snapshots the resume labels, reboots, waits for
   `recovery-check` to read 0 waiting and puts the queue back. Never hand-roll those steps (`docs/recovery-drill.md` §4). A
   pending macOS update uses the same target without `REASON`, from the MacBook.
   - From the MacBook the one run does it all.
   - On the mini itself, run it with `YES=1` in the background: the after-boot half is `com.jkrumm.restart-resume`. Not from
     a factory lead, whose token may not set the queue.
   - An agent session has no tty, so the run refuses unattended without `YES=1`, even from the MacBook. After the dry run,
     detach it: `nohup make -C ~/SourceRoot/dotfiles planned-restart REASON=maintenance YES=1 >
     ~/Library/Logs/planned-restart-<stamp>.log 2>&1 &`. It runs 10+ minutes, past a tool timeout; follow that log.
8. **Verify:** `make doctor` from the MacBook (it recurses into the mini). Compare each failure with its `persisted N runs`
   count before blaming the upgrade.
