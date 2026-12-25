# Make targets: setup, status, doctor, check

| Command | Does |
|-|-|
| `make setup` | Converge this machine onto the tracked config. Idempotent, safe to re-run. Refuses inside a linked worktree, as do every `*-setup` and `_link` / `_render-plists` (the Makefile's top guard, `scripts/deploy-guard.sh <dir> <goal>`): run them as `make -C` the main checkout. |
| `make status` | Prerequisites + symlink health, then `doctor --local`. |
| `make doctor` | Read-only health. Self-routes on the backend marker (`scripts/AGENTS.md` §Secrets). Last line: `N passed, M info — clean.` only with zero failures **and** zero warnings, else `N passed, M warnings, …`; `--json` makes it one `{"passed","failed","warnings","info"}` line. Exit 1 on a failure only. Info lines (a pending-update count the Drift monitor pages, a section that does not apply here) never count. |
| `make help` | Every target, one line each. |
| `make host-churn [MINUTES=60]` | What file churn costs the host over the last MINUTES: system CPU share, `fseventsd` cores, the busiest processes. `make host-churn-setup` (the dev host's `make setup` and the MacBook's `runner-mode-setup`) records one row every 600 s. `docs/remote-dev.md` §File churn. |
| `make vps-steps-trim [ARGS=--dry-run]` | Empty the VPS's step bun cache now if its disk is over 75 % and no bun runs; `vps-steps-trim-setup` (in the dev host's `make setup`) runs it hourly. |
| `make steps-host-check` | MacBook, read-only: Spotlight off on the volume of `~/.factory-steps`, the steps VM's disk, the folder's size; `runner-mode-setup` ends with it. |
| `make check` | The Linux-safe suites (`LINUX_SUITES`) run as the factory's step `linux` (`scripts/check-linux.sh`: a step host when one takes it, else the mini; the ones whose inputs changed, all with `ALL=1`), beside the targets in `CHECK_SERIAL` and `CHECK_SLOW` in the Makefile whose recorded inputs changed since their last green run, all of them with `ALL=1` or in CI (`docs/check-selection.md`) (`scripts/check-run.sh` runs them; the serial suites run four at a time, `CHECK_JOBS=<n>` sets the width, each suite's output printed whole when it finishes; a suite that fails beside another and cannot be made hermetic goes into `CHECK_ALONE` and runs alone after the pool drains and `CHECK_SLOW` has finished): hermetic suites only (secrets lint, hook tests, script and bun tests, the architecture-check generator test). No side effects, no live probes; the live architecture-map assertion runs in `make doctor` and, softened, in `make verify`. |
| `make check-record` | Every suite one at a time in a private clone of HEAD, recording what each reads, the input of `make check`'s selection (`docs/check-selection.md`; `SUITES="a-test b-test"` for some). Nightly as `com.jkrumm.check-record` (`-setup`, `-teardown`). |
| `make check-slow` | The `CHECK_SLOW` suites (the Makefile lists them) in parallel, each suite's output replayed whole, red ones last. `make check` runs the same lane in the background beside the `CHECK_SERIAL` suites (`scripts/check-run.sh`), so its wall time is the longer lane, not the sum. A new suite is wired with `CHECK_SERIAL += <target>`. |
| `make -k check` | `check` ends at the first red suite and stops what is still running; `-k` runs every selected suite and lists all failures (`ALL=1` for every suite). The next run starts the serial suites that were red (kept in the checkout's git dir as `check-last-red`), then those named like a changed file, then the rest quickest first (the seconds of each suite's last green finish, kept in the repo's common git dir as `check-suite-seconds`, shared by every worktree), so a re-run after a fix meets the same failure first and a first red is found early; this ordering never changes which suites run. |
| `make check-linux` | The Linux-safe subset (shellcheck over every tracked bash script + the portable suites, `LINUX_SUITES`): what `.github/workflows/check.yml` runs on a hosted ubuntu runner for every PR and master push. A suite joins it only after it passes there. `make check-linux-step` runs the suites named in `LINUX_RUN`: the step `linux` of `project.yaml`, whose image is `scripts/linux-step.Dockerfile`. |
| `make planned-restart` | MacBook (a maintenance restart also from the mini, resumed after boot by `com.jkrumm.restart-resume`): the macOS-update restart as a procedure (drain the factory queue, tell the leads, wait for merge windows and deploys, `mini-macos-update`, `recovery-check` = 0 waiting, queue run); `REASON=maintenance` is the plain reboot with no update pending (`mini-reboot` in place of `mini-macos-update`); `DRY_RUN=1` prints the steps. Automatic macOS install stays off (drift-check asserts it): `docs/devhost-health.md` §Update policy, `docs/recovery-drill.md` §4. |
| `make pg-top-statements` | Mini, reads the server only (keeps counter copies in `~/.local/state/pg-statements/`): the three statements with the most total execution time per database over the last week (`docs/postgres.md` §Statement statistics). |
| `make bun-upgrade` / `make bun-cleanup` | Both Macs: move the system Bun (`oven-sh/bun/bun`) without breaking the services on it. `bun-upgrade` upgrades that formula only (install cleanup off, no restart) and lists the bun processes still on the old path; `bun-cleanup` refuses, naming them, while one runs from an old Cellar path or `~/.bun/bin/bun` or a LaunchAgent plist names it, else removes `~/.bun/bin/bun` and `bunx` and runs `brew cleanup oven-sh/bun/bun`. `.bun-version` is the doctor's pin (`bun` section). `docs/homebrew.md`, `skills/upgrade-deps/machine.md`. |
| `make host-ready` | Read-only, sub-second: exit 0 when a launchd-born herdr-core answers, else one line with why and the fix. The factory's admission gate (`project.yaml` `doctor`); deliberately not `make doctor`, which takes minutes and fails on drift other leads own. |
| `make verify` | `make doctor --verify`, the repo-contract name the factory's Watch runs: fails only on what a change to this repo can break; host conditions and other leads' drift (an unmapped or unregistered agent of another owner, a stale map row, an unclassified TCC program, a DOWN Kuma monitor) are WARN. `make doctor` fails all of it. |
| `make forklift-setup` / `forklift-off` | MacBook: ForkLift as the file viewer (Reveal in Finder, folder opens) and `forklift-zed` on PATH; `-off` hands both back to Finder. In `make setup`, a no-op on the mini. `docs/macbook.md` §ForkLift. |
| `make storage-status` | Shares, mounts, free space, keepalive grade, external volume, mirror and restic age; `ARGS=--json` is the contract in `docs/storage.md` §Status. Read-only, bounded; `make doctor` WARNs from it. |
| `make logs` | Bounded tail of `~/Library/Logs/{devhost-health,…}.log`, then exits. |
| `make mini-prune` | Mini: lists, with `ARGS=--apply` removes, the plist of every disabled job and every stopped container no registry row names (`docs/mini-registry.md`). |
| `make deploy` | `make setup` under the repo-contract name; prints what it does. Refuses inside a linked worktree (`scripts/deploy-guard.sh`): the plists it renders embed the checkout path, so run it as `make -C` the main checkout. |
| `make worktree-audit` / `worktree-prune` | List / reclaim clean, fully-merged git worktrees (untouched for two days, never a factory lead's) across `~/SourceRoot` + `~/IuRoot` — they pile up in four different parent dirs (repo-local, `.claude/worktrees/`, `~/IuRoot/worktrees/`, `~/IuRoot/.wt/`), so it asks git rather than assuming a location. |

`make doctor` on **both** machines: LaunchAgent grading, the architecture-map
assertion, the brew report, a worktree-audit nudge (not in `make verify`). **Mini** adds drift (no push)
and names the heartbeat rather than running it (it always pushes). **MacBook** adds the remote path
(Tailscale, ssh, the core link `hc machine ls`, GitHub credential), Kuma monitor states, then recurses into the
mini's doctor over ssh — `--local` skips that. Read-only by construction.

**Exit codes are graded.** `78` (EX_CONFIG) always fails — the job can never
start, so KeepAlive retries forever with nothing reporting it. Any other non-zero
exit fails only if the plist sets `KeepAlive` **and** the job is not running
(`db-tunnel` exits `255` on every lid-close while healthy). Also flags `/tmp`
logs, missing programs and plaintext credentials.


### Heartbeat targets (mini only)

| Command | Purpose |
|-|-|
| `make devhost-health-setup` / `-check` / `-teardown` | The 300 s composite heartbeat. `-check` runs it once, per-component. |
| `make mini-apps-setup` / `-restart` / `-teardown` / `-check` / `-test` | The apps page control endpoint (`mini-apps/`, `com.jkrumm.mini-apps`, `127.0.0.1:7797`) and the 120 s idle stop (`com.jkrumm.mini-apps-idle`): start, stop and wake of registry services; `docs/mini-registry.md` §Apps page |
| `make mail-core-setup` | On the dev host, writes `~/.mail-core/env.tpl` (mode 600: the Bridge address, the documents root (`~/HomeLab/SSD/Dokumente`, where the attachment export writes `Eingang/Mail`) and the `op://` references (the one Bridge login and its addresses, the Gmail account, Google OAuth client, the per-consumer bearers incl. the owner-session one and the `writer` and `verify` write keys named by `MAIL_CORE_WRITE_KEYS=writer,verify`) the mail core's `launch.sh` reads its credentials through) keeps the `mail-core` line of the inference gateway's door-token file equal to `op://mini/mail-core/GATEWAY_DOOR_TOKEN` (`scripts/door-token.sh`; the classifier's `LLM_API_KEY`, the gateway reads the file at its next start), writes `~/.mail-core/cli.env.tpl` (mode 600: the read-only `agent` key reference argo's CLI falls back to for `argo mail`), and installs the `com.jkrumm.mail-core` plist, never loads it: the argo deploy creates `~/.mail-core/current` and loads the label |
| `make argo-cli-setup` | On the dev host, writes `~/.config/argo/cli.env.tpl` (mode 600, directory 700): references only, `ARGO_TOKEN=op://common/api/SECRET` (the API's shared bearer) and `FIN_TOKEN=op://mini/finances-service/cli-token` (fin serve's write-scoped `cli` token; rotate it together with the `cli:` entry of `finances-service/tokens`). `argo` reads the file through `secrets-run` when neither the token variable nor its `_REF` is set; Hermes sets its own |
| `make argo-door-setup` | On the dev host, keeps the `argo` line of the inference gateway's door-token file equal to `op://mini/argo/GATEWAY_DOOR_TOKEN` (`scripts/door-token.sh`; Argo's coach call, counted apart from mail-core). The value is made once with `secrets-run put --generate`; the gateway reads the file at its next start (`make -C ~/SourceRoot/agent-workflows deploy`). Runs from `make setup` |
| `make basalt-reference-setup` | On the dev host, writes `~/.basalt-reference/env.tpl` (mode 600, the reference the app's `launch.sh` reads `API_TOKEN` through) and installs the `com.jkrumm.basalt-reference` plist for basalt-server's reference app, never loads it: the basalt-server deploy creates `~/.basalt-reference/current` and loads the label |
| `make kuma-door-setup` / `-restart` / `-teardown` / `-gen` / `-check` | The Kuma door (`kuma-door/AGENTS.md`): one tailnet port Kuma pulls service health through; `-gen` writes the monitors from the registry |
| `make drift-check-setup` / `-teardown` | Retires the old drift agent (run by `make setup`); drift is now a daily bounded side job of the heartbeat |
| `make sudoers-install` / `sudoers-check` | The mini's root commands that need no password (`scripts/sudoers.d/factory-host`); install is the owner's, check is read-only and in the doctor. `docs/global-reference.md` §Root commands without a password |
| `make disk-images-restart` | The mini: end a hung `hdiutil` or `diskutil` call, without a password. `docs/global-reference.md` §Root commands without a password |
| `make agent-setup` / `agent-reload` / `agent-status` / `agent-uninstall` | Both machines (`make setup` calls `agent-setup`): build and install the pinned host-agent collector (`agent/`), load `com.jkrumm.host-agent` and `com.jkrumm.mactop`, which it scrapes (`agent-reload`: the same without the 1Password read); status is the doctor's host-agent section. `docs/host-agent.md` |
| `make doctor` | The on-demand read-only view, including drift without pushing |

### MacBook app settings

| Command | Purpose |
|-|-|
| `make libreget-settings` | MacBook only: merge the LibreGet download settings from `dotfiles-private/libreget/download.json` into the app; `docs/macbook.md` §LibreGet |
| `make runner-mode-setup` / `-teardown` / `-test` | MacBook only: runner mode, the agent that keeps it awake and offers factory step slots; the suite is hermetic and in `make check`; `docs/macbook.md` §Runner mode |
