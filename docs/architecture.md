---
type: Reference
title: Architecture — the whole environment on one page
tags:
  - engineering
  - infrastructure
timestamp: 2026-09-07
description: The whole personal environment on one page — the owner's mental model (what each machine and surface is FOR), then the asserted reference tables — machines, repos, launchd jobs and their owner repos, inbound doors, secrets flow, monitoring. Lives in dotfiles/docs and is symlinked into the brain vault.
---

# Architecture — the whole environment on one page

> The map: every machine, every repo on it, every launchd job and its owner repo,
> every inbound door, the secrets flow, and what monitors what. The rule it
> enforces — **anything running on a machine appears here or gets deleted** — is
> asserted by `scripts/architecture-check.sh` (run by `make doctor`): a launchd
> label loaded or on disk with no row here exits 1.

## The mental model

Six boxes, each with one job; the *why* only — depth lives behind the links.

- **Mac mini — the always-on dev host.** Every agent and LaunchAgent runs here. It never sleeps and has no UI of its own.
- **MacBook and iPhone — the UI layer.** No durable state. The MacBook runs the Herdr app (a window on the mini's core) plus biometric 1Password; the iPhone runs Herdr mobile and talks to Hermes. Closing the lid ends a *connection*, never the work.
- **Windows onto the mini.** The Herdr app (live terminals), Slack `#agents` (Hermes's channel), Argo `/agents` (the durable record), the brain reader, Herdr mobile (the phone surface).
- **VPS — the mature production stack.** Traefik-fronted apps, ClickStack/HyperDX, its own crons. Nothing there depends on the mini; reached over Tailscale SSH.
- **HomeLab — his own container world**, plus the single Uptime Kuma every push monitor reports to.
- **Gateways — outsourced work** as submit-then-poll HTTP services: email-gateway. Detail: brain `gateways`.

**The agent platform** — one engine (agent-workflows),
one front door (Hermes), one cockpit (the Herdr app over herdr-core), the lanes (factory Issue, `@implementer`), one repo contract —
is specified in [`agent-platform.md`](agent-platform.md), which wins over any
older doc on that topic. This map only places its parts on machines.

## Diagrams

No diagram is current. The estate, agent-platform, dispatch-path and episode-lifecycle diagrams
described the warden-era platform; the warden-era diagrams are in git history; the text above and
[`agent-platform.md`](agent-platform.md) are the current map. A new one is a self-contained HTML
compiled from a `.json` spec with the vendored `archify` skill
(`node skills/archify/bin/archify.mjs deliver <type> <spec.json> <out.html> --quality showcase`),
which validates geometry before it delivers.

## Repos

### On both machines (sanctioned set)

| Repo | Purpose |
|-|-|
| `dotfiles` | Claude config, hooks, skills, machine bootstrap. Source of truth. |
| `dotfiles-private` | Secrets data half: refs lists, tailscale ACL + serve declarations. |
| `brain` | Obsidian vault — the deliberate second checkout, reconciled by brain-sync. |
| `paper` | Scanner, printer and the document inbox behind one CLI, `paper` (private repo; skill `documents`). The code is `apps/paper` in `argo`: the mini runs it from Argo's live release (Argo's deploy links it), the MacBook from a checkout of `argo` (`make paper-link`); the scanner state lives on the mini and the MacBook forwards `scan`, `inbox` and `docs` there |

### Mini-only (`~/SourceRoot`)

| Repo | Purpose | Notes |
|-|-|-|
| `argo` | Personal API + dashboard, the agent backbone | hosts the `/agents` overview + narratives feed; runs natively here since 2026-10-30 (`com.jkrumm.argo`, `~/.argo/releases/<sha>`, `make deploy` in the repo), shared Postgres database `shared` (schema `argo`, reads `usage`); still served at `argo.jkrumm.com`. The VPS containers are stopped (rollback kept) |
| `hermes-agent` | Hermes gateway — the narrate / answer / route front door (`docs/agent-platform.md`); files work as a GitHub issue (nothing works it automatically), 5-job cron layer | see [[agent-platform]] |
| `warden` | **Switched off 2026-10-27** (agent-workflows P0) — reference only. Was the autonomous triage/remediation loop and the only ledger (`~/.warden/warden.db`, final backup in `homelab:hdd/backups/warden-final/`). No LaunchAgent, no port, no caller; alerts go straight to Slack. Docs: `warden/DESIGN.md`, `warden/STATE.md`. Unattended work is a factory Issue |
| `agent-workflows` | The agent platform (public repo; concept in its `docs/concept.md`). Three processes: the host (HTTP on `127.0.0.1:7791`) and the audio process (`:7792`) from one release dir, and the inference gateway (`:7794`, own bundle). `GET /health` is unauthenticated (200 `ok` / 503 `degraded`), everything else bearer-gated. The gateway holds every provider key on the mini; agw itself holds none (§Secrets flow) | runs natively here from a release dir `~/.agent-workflows/releases/<sha>` (`current` symlink; origin/master exported by `make deploy`, never the main checkout) — `com.jkrumm.agent-workflows-host` and `com.jkrumm.agent-workflows-audio` run from it, the host via its `scripts/launch.sh` (zsh wrapper, `secrets-run`, `bun packages/host/src/main.ts`); store is Postgres database `agent_workflows` (journal schema `agw`) on the mini's maintained instance; CLI `~/.local/bin/agw` → `~/.agent-workflows/current/packages/cli/bin/agw.ts` |
| `iris` | Voice-memo server: a phone memo is uploaded as segments, transcribed, routed to Hermes, summarized and notified. Swift apps follow under `apple/` | runs natively here (`com.jkrumm.iris{,-deploy}`, deploy clone `~/.iris/app`, data `~/.iris/data`, `iris.mini.jkrumm.com`) |
| `walkingpad-mac` | Go host daemon for the KingSmith WalkingPad P1 (BLE to the pad, loopback API on `127.0.0.1:7706` for the Kuma probe; a token-guarded remote listener on `127.0.0.1:7708` behind the tailnet door `https://walkingpad.mini.jkrumm.com` (`config/Caddyfile`), SQLite, sessions synced to Argo). Its planned client is a Swift menu bar app for the MacBook that talks to the host over the same API (proposal in its `docs/spec.md`, not built) | the factory project `walkingpad-mac`; `make deploy` installs the host into `/Applications` and restarts `com.jkrumm.walkingpad` |
| `ntfy-mac` | Native macOS client for ntfy servers, a public product (Swift, CLI-first). A factory project, `deploy.mode none`: users get it from its manual Release workflow | no server here; the mini builds it, the owner runs it on the MacBook (`make install-macbook`) |
| `shutterflow` | The photography app (Tauri desktop app on a Rust core, plus the share server at `shutterflow.app`); photo-flow is discontinued. A factory project | developed, gated and released here, with a lab of sample photos in `~/ShutterflowLab`; the owner's library and his installed app live on the MacBook only (shutterflow `docs/decisions/0059`, `docs/engineering/dev-host.md`) |
| `email-gateway` | The gateway for all personal mail — Proton via the homelab's Bridge, Resend, later Gmail; send, sync, classify, read. Renamed from `bun-email-api` 2026-09-27; target in its `docs/vision.md` | container on the VPS (RollHook) |
| `basalt-ui-obsidian` | Obsidian plugin building the brain reader | |
| `basalt-ui-mail` | Mail client frontend on basalt-ui (public npm package, demo on invented mail); argo mounts it over its mail core. A factory project | no server here |
| `home` | Apple Home control + diagnostics via HomeClaw (`homeclaw-cli`), plus TVs and audio. See the [home skill](../skills/home/SKILL.md) for commands. | HomeClaw in `/Applications` must run in the GUI session; MacBook reaches it over SSH |
| `free-planning-poker`, `jkrumm.com`, `kobo-mods`, `rollhook`, `rollhook-action`, `modelpick`, `rb`, `usage-tracker`, `linewatch` | see each repo's own `AGENTS.md` | |
| `weatherorb` | weather/wave service, 11 templated LaunchAgents + 2 mother agents (legacy pattern, retired at weatherorb's next wave boundary) | the 11 are templated in `weatherorb/ops`, `make launchd-install` (idempotent; `FORCE=1` bounces all) |
| `dispatch-scratch` | disposable dispatch test target | by design |
| `homelab`, `homelab-private`, `vps` | server stacks, reached over Tailscale SSH | |

### MacBook-only

| Repo | Purpose |
|-|-|
| `image-gateway` | the Tauri studio — a GUI app belongs on the machine with a human at it; it generates through agw's image door on the mini (the VPS gateway is retired) |
| `basalt-server` | Public monorepo for the backend standard: the npm packages `basalt-config` and `basalt-server` and a reference app. A factory project shipped by pull request; nothing published or deployed yet |
| `basalt-ui` | followed image-gateway when the studio consumed it as a `file:` dependency; every consumer now pins the published npm version, so this placement is convenience, not a requirement |
| `tinycast-extensions` | the personal Tinycast extension (TickTick, Claude usage, Netgear M2) — Tinycast and the router's LAN both live here |

## LaunchAgents — mini (gui/501 unless noted)

Every label here is asserted by `scripts/architecture-check.sh`, and a short fixed list of
boot-critical labels (six of about 25 KeepAlive jobs; the list is in `check_boot_path`) also by the heartbeat. Homebrew 6 writes
`sh.brew.<name>` on the next start/restart and deletes `homebrew.mxcl.<name>`
(both still `homebrew.mxcl.*` on the mini today); both names map to the same
row and `scripts/lib/brew-service.sh` resolves whichever exists.

### dotfiles

| Label | Schedule | What |
|-|-|-|
| `com.jkrumm.docker-ondemand` | KeepAlive | owns the docker socket and answers every call that the mini runs no Docker VM; the Colima VM starts by hand only (`colima/AGENTS.md`) |
| `com.colima.docker-socket` | daemon (root) | `/var/run/docker.sock` symlink at boot |
| `com.jkrumm.maxvnodes` | daemon (root), RunAtLoad one-shot | `sysctl -w kern.maxvnodes=526336` (2x stock) at boot — the issue 1059 trial, see §kern.maxvnodes trial; `make maxvnodes-status`, rollback `make maxvnodes-teardown` |
| `sh.brew.caddy` | daemon (root) | local HTTPS + tailnet doors |
| `sh.brew.dnsmasq` | daemon (root) | `*.test` DNS |
| `sh.brew.tailscale` | daemon (root) | tailnet |
| `sh.brew.postgresql@18` | KeepAlive | the mini's one Postgres on 127.0.0.1:5432 and two sockets (since the cutover of 2026-11-14: shared, agent_workflows, weatherorb, athena and the rest), declared in `config/postgres/cluster.yaml` — `docs/postgres.md` |
| `sh.brew.sleepwatcher` | KeepAlive | runs `~/.wakeup` |
| `com.jkrumm.brain-sync` | 300s | vault reconcile via GitHub |
| `com.jkrumm.brain-backup` | 03:30 daily | vault backup |
| `com.jkrumm.brain-web-refresh` | 300s | brain-web rebuild |
| `com.jkrumm.devhost-health` | 300s | the composite heartbeat → Kuma, under `jobrun --timeout 270` (bounded); also pushes the factory and secrets monitors, runs the daily drift sweep and `ask-human reap` (an Errand's end reaches its asker) as side jobs, appends the rolling pre-hang snapshot (`~/Library/Logs/devhost-snapshots.jsonl`, rotated by `log-rotate`), and pushes one ntfy message per new kernel-panic report (`docs/devhost-health.md` §Forensics: the rolling snapshot and the panic push) |
| `com.jkrumm.mactop` | KeepAlive | both Macs: `mactop --headless` (brew) serving Apple Silicon power, SoC and GPU temperature, thermal state, memory pressure and core and GPU usage as Prometheus metrics on 127.0.0.1:9101 for host-agent to scrape every 30 s; loaded by `make agent-setup`, log `~/Library/Logs/mactop.err`, `docs/host-agent.md` §mactop |
| `com.jkrumm.host-agent` | KeepAlive | slim OpenTelemetry Collector (`agent/`, both machines): host metrics every 30/60 s plus an OTLP receiver on 127.0.0.1:4416 (gRPC) / :4417 (HTTP), exported with a disk queue to the authed ClickStack (also `jobrun`'s span and metrics per job run), and the scrape of `com.jkrumm.mactop` (below); `make agent-setup` / `agent-status` / `agent-uninstall`, log `~/Library/Logs/host-agent.{log,err}`, `docs/host-agent.md` |
| `com.jkrumm.lock-at-boot` | RunAtLoad | screen lock at login |
| `com.jkrumm.log-rotate` | 900s | copytruncate, 16 MB cap; list derived from our plists; Chrome clone sweep bounded on one clock from script start (background priority, lsof 90 s, removal budget 300 s, `--timeout 840`) after rc=124 under load (issue 870) |
| `com.jkrumm.fseventsd-watch` | hourly at :10 | restarts a leaking `fseventsd` (memory > 1.5 GB, or CPU >= 150 % for 10 min) with `sudo -n killall fseventsd`, one line of the passwordless root list the owner installs (`make sudoers-install`); `make fseventsd-watch-dry` names what it would do |
| `com.jkrumm.host-churn` | 60 s | records one row a minute of system CPU share, `fseventsd` cores and the busiest processes with their parents (`scripts/host-churn.sh`, `~/Library/Logs/host-churn.tsv`); `make host-churn MINUTES=60` reads it; the before and after of every file-churn change (`docs/remote-dev.md` §File churn) |
| `com.jkrumm.vps-steps-trim` | hourly | one ssh to the VPS (`scripts/vps-steps-trim.sh`): empties `~/factory-steps/.cache/bun` there when its disk is over 75 % and no bun runs; `make vps-steps-trim ARGS=--dry-run` |
| `com.jkrumm.photos-analysis-stop` | 300s | holds Photos analysis stopped: SIGSTOP on a running `mediaanalysisd` (`host-waste-check.sh stop-mediaanalysisd`), because `launchctl disable` applies only at the next login and a killed daemon respawns; installed by `make photos-analysis-off`, `docs/host-waste.md` §mediaanalysisd |
| `com.jkrumm.smb-keepalive` | 60 s + network change | mounts and heals the HomeLab Samba shares at `~/HomeLab/<share>` (`docs/macbook.md` §HomeLab Samba); HomeLab down = skipped, exit 0 |
| `com.jkrumm.sccache` | KeepAlive | the one sccache compiler-cache server (`scripts/com.jkrumm.sccache.plist.template`, `make sccache-setup`): `sccache` in the foreground on 127.0.0.1:4226 (the default port), Interactive priority, 15 GiB cap, 65536 open files (launchd's default is 256), never idle, a clean environment; the Rust builds of every repo reach it through `RUSTC_WRAPPER`; log `~/Library/Logs/sccache.log` |
| `com.jkrumm.disk-sweep` | 04:40 daily | bounds what regrows: Docker (build cache 5 GB cap, dangling and 48 h-old unused images, anonymous volumes), Colima fstrim, stale `$TMPDIR` and `/private/tmp` entries, bun's abandoned extractions, package caches, Lima IPSW downloads, old simulator runtimes, stale cargo seeds, closed Issues' and idle `~/cache` scratch, dependency dirs of idle `~/IuRoot` worktrees (steps: `docs/disk.md` §Sweeps) |
| `com.jkrumm.check-record` | 02:30 nightly | runs every `make check` suite one at a time in a private clone of the main checkout's HEAD, records what each reads (the input of `make check`'s selection) and files one factory signal when a suite is red, marked a selection fault when a check skipped it (`docs/check-selection.md`, `make check-record`, log `~/Library/Logs/check-record.log`) |
| `com.jkrumm.agent-history` | 07:30 daily | packs transcripts untouched for 24 h (`~/.claude/projects`, the factory's archive), work repos left out, slimmed and redacted, into `homelab:hdd/inbox/agent-history` (`scripts/agent-history.ts`, `docs/storage.md` §Agent history) |
| `com.jkrumm.disk-budget` | 06:15 daily | measures every row of the disk budget (`config/mini/disk-budget.yaml`; `du -xk`, build rows with each APFS clone family counted once), writes `~/.local/state/disk-budget/status.json` and files one factory signal per row over its cap (and per path over 5 GiB no row covers) on the row's owner; fails when the table over-commits the volume, a signal is refused or the herdr core is down (`du` below `~` runs through it) (`docs/disk.md`, `make disk-budget-run`) |
| `com.jkrumm.ui-sdk-watch` | Mon 06:30 weekly | reads npm's `dist-tags.latest` of `@ui-sdk/react` and the default `base` in shadcn's `apps/v4/registry/config.ts`, keeps `~/.local/state/ui-sdk-watch/state.json`, and files one factory signal on `basalt-ui` per trigger (`latest` loses its prerelease part, shadcn defaults to `ui-sdk`, or a moved tag once basalt-ui pins the package); a source in another shape fails the run (`scripts/ui-sdk-watch.ts`, `make ui-sdk-watch-run`, log `~/Library/Logs/ui-sdk-watch.log`) |
| `com.jkrumm.presence-sync` | 05:50 daily | writes `factory about list --figures` and its schema into `src/data/registry/` of jkrumm.com (commit and push, which deploys, only on a change), runs that repo's `bun run figures` and `bun run activity` and commits their two files (`src/data/figures.json`, `token-activity.json`; same push), and sets each shown repo's GitHub description, homepage and topics where they differ; refuses a checkout off master, with those four files modified or with a foreign unpushed commit (`scripts/presence-sync`, `--verify` reads every surface and flags figures older than 48 h, `make presence-sync-run`, log `~/Library/Logs/presence-sync.log`) |
| `com.jkrumm.door-check` | 06:30 daily | runs the status command of every agent door in `config/doors.yaml` (vault, documents, scanner, files, finance, mail, calendar, tasks, Argo), keeps exit codes and a stderr excerpt, never stdout; a door red on its probe and on one retry (30 s later) fails the run, which jobs-grade files on dotfiles (`make door-check-run`, log `~/Library/Logs/door-check.log`) |
| `com.jkrumm.doctor` | 06:45 daily | runs `scripts/doctor.sh` (`scripts/doctor-signals.ts`) and files one factory signal per FAIL, `Doctor: <section>: <subject>`, on the owner repo; spools what the factory does not take (`docs/ops-signals.md`, `make doctor-signals-run`, log `~/Library/Logs/doctor.log`) |
| `com.jkrumm.disk-sweep-fstrim` | every 4 h at :15 | the sweep's `colima-trim`, `bun-tmp`, `ktrace` and `node-cache` steps, between the daily runs: abandoned bun extractions pile up in `$TMPDIR` under a busy pack test, and the Colima data disk regrows 20+ GiB within hours of a trim (`docs/disk.md`); `make disk-sweep-fstrim-setup` |
| `com.jkrumm.external-volume-unlock` | 120s + on mount | unlocks the external volume when it is present but locked, from the passphrase ref in `config/external-volume.json`; silent otherwise; installed by `make setup` (step `_setup-external-volume`) once the volume is attached (`docs/external-ssd.md`) |
| `com.jkrumm.ext-mirror` | 05:00 daily, hourly to 22:00 while skipped or red | the second local copy of the HomeLab's `ssd`, `hdd/fuji` and `hdd/Videos` in `<volume>/mirror/{ssd,fuji,videos}` (`scripts/ext-mirror.py`): `hl` (S3) pulls, behind the volume gate (absent, locked or unreadable = one `skipped` line, exit 3, never green; a clean copy makes a trigger a no-op), changed and deleted files go to `mirror/.deleted/<date>/` for 30 days, a monthly sample `rclone check --download`; `mirror/.status.json`, a local stamp per share and the heartbeat's 36 h FAIL (`scripts/ext-mirror-check.sh`), `make ext-mirror-setup`, log `~/Library/Logs/ext-mirror.log`, `docs/storage.md` §EXT mirror |
| `com.jkrumm.hl-manifest` | 05:30 daily | lists every file of the HomeLab's `ssd` and `hdd` buckets (`scripts/hl manifest`, S3) into `~/.local/state/hl/manifest.tsv`, which `hl find` reads; a manifest more than 10 % shorter is refused and the last one kept (exit 1); mini only, `make hl-manifest-setup`, log `~/Library/Logs/hl-manifest.log` |
| `com.jkrumm.macwhisper-export` | every 10 minutes; rung by MacWhisper's custom webhook, polled every 10 minutes as backstop | MacWhisper's recorded meetings on the MacBook into the vault's `Records/Meetings/<yyyy>/` (`scripts/macwhisper-export.ts`: read-only `sqlite3` queries over `ssh iumac` on the live database, nothing copied; a due meeting is one not edited for 10 minutes, or for 60 s when the bell came after its last edit; a meeting with no finished MacWhisper session is due once it has a duration and both audio tracks (its last edit is the recording's end), and its note is the speaker flow's and says `session: none` (a failed flow writes no note; the next run retries, and after `MAX_FLOW_ATTEMPTS` (3) failures one flow a day does); **a recording with no transcript gets no bell and is left to the poll** (unless another transcript's bell runs first): MacWhisper (16.3, checked 2026-12-16) calls its webhooks only for a finished transcription or AI summary and has none for a recording that ends; its Auto Export writes the audio into a folder but calls nothing; a note MacWhisper gave no title takes the flow record's `title` when agw returns one; a session's failed speaker flow leaves MacWhisper's note as `speakers: pending`, which later runs retry while nobody has edited it, up to `MAX_FLOW_ATTEMPTS` (3) flows in all (the count is in the folder's `meta.json`); **a note is written once**: a meeting counts as exported when its `source:` line is in the vault's git history, so a deleted note stays deleted and no later session, track or voice-library change redoes it (only a `speakers: pending` note is redone, by the scheduled retry above; a run killed between a redo's write and its commit is restored and redone by the next); one note each (frontmatter `start` (UTC instant), `durationMin`, `unnamed`, `app`, `people`, `tags`, `joined`, `attendees`, `record`, `source`, `speakers`, `session`; `~/.local/state/macwhisper-export/reached` is the time the MacBook last answered), one commit through `agw vault write`; the owner is the mic track, named by `MEETING_OWNER_NAME` (default `Johannes`) and sent as the flow's `--owner`, and left out of `people` with the default labels `Attendees`, `Microphone`, `Speaker N`; the flow's `--people` are the voice-library names of who joined the meeting's Teams call, read from Microsoft 365 with `epx teams calls` on the mini (the window is the recording plus 10 minutes each side; the call is the one the owner is in that covers at least half the recording; `~/.local/state/macwhisper-export/people.json` maps the Teams display names it does not match; no covering call or a failing `epx` is no flag and logs `joined: none found (<reason>)`, or keeps the folder's earlier names and logs `kept the earlier names`), kept as `joined:` in the note; everyone in that call is listed as `attendees:` (library name where one maps, else display name), and the call's subject titles a meeting that has no user, MacWhisper or calendar title, before MacWhisper's AI title; its two audio tracks are fetched with `macbook-file get` into `~/.local/state/macwhisper-export/meetings/<meeting-id>/` (mode 700) and sent through `agw audio meeting` for named, interleaved speaker turns: the mic file goes right after, the app track and the flow JSON stay 14 days after the export, named or not; `fix <meeting-id> [--absent A,B] [--present C,D] [--label X=Name]` is the only manual redo: it stores who is in the meeting (`exclude` becomes `--exclude`, `people` becomes `--people` in place of the Teams call's people), enrolls the labels given and redoes the note from the kept audio, fully named or not, unless the owner edited it by hand; `name <meeting-id> <label> <name>` is `fix --label`); an unreachable MacBook is `skipped`, exit 0; mini only, `make macwhisper-export-setup`, log `~/Library/Logs/macwhisper-export.log` |
| `com.jkrumm.browser-reap` | 1800s | ends orphaned test-browser Chrome trees (`scripts/browser-reap.py`): temp `--user-data-dir` `playwright_chromiumdev_profile-*` / `puppeteer_dev_chrome_profile-*`, every root's parent launchd, older than 30 min; never the owner's Chrome, a persistent profile or a tree with a live launcher; kills by pid, `make browser-reap-setup`, log `~/Library/Logs/browser-reap.log` |
| `com.jkrumm.shared-chrome` | on demand (`shared-chrome ensure`) | the supervisor of the one headless Chrome the browse path shares (`scripts/shared-chrome.ts`): DevTools on `127.0.0.1:9223`, own profile under `~/.local/share/shared-chrome`, one isolated context per agent; closes a context idle 15 min and stops Chrome 60 s after the last, and with it the chrome-devtools CLI daemon it started for the browser agent (`shared-chrome devtools`; a daemon attached elsewhere is never touched); loaded, not running, until the first `ensure` (`make shared-chrome-status`) |
| `com.jkrumm.jobrun-canary` | 300s | end-to-end probe for the job → ntfy chain; exits 1 unless `config/jobrun-canary.json` is healthy |
| `com.jkrumm.hc-events` | KeepAlive | the herdr-core event record: `events.subscribe` via `hc connect` (only while `lib/core-up.sh` says a launchd-born core answers: `hc connect` would start a core) into the same `~/.local/share/herdr-events/YYYY-MM-DD.jsonl` (data: never rotated); `recorder.snapshot` lines carry the terminal roster, `recorder.gap` lines (stream ended, `missed`, unparseable line, silence) mark holes; records only; `make hc-events-setup`, log `~/Library/Logs/hc-events.log` |
| `com.jkrumm.hc-resume` | KeepAlive | Claude session resume on herdr-core: subscribes via `hc connect` (only while `lib/core-up.sh` says a launchd-born core answers: `hc connect` would start a core) and types `claude --resume <id>` into the login shell of a kept terminal whose program was lost, from the `jk.claude.*` labels `hooks/hc-session-label.ts` sets (60 s late where the session told the core to resume it itself, `scripts/hc-core-resume.sh`), and types a tab's own `jk.resume.cmd` label (opt-in, never without it); it also logs `not restorable` for a program a reboot lost in a named tab (state `~/.local/state/hc-resume/programs.json`); `make hc-resume-setup`, log `~/Library/Logs/hc-resume.log`, `docs/herdr-core.md` §Resume |
| `com.jkrumm.herdr-core` | RunAtLoad (starter, mini only) | a starter, not the core: runs `Herdr Core.app/Contents/MacOS/herdr-core serve` (the official bundle, installed by upstream's installer under `~/.local/share/herdr-core/`) once at login, which detaches into upstream's own one-shot launchd job and exits 0; that detached process is the core, in the GUI session (keychain reach for Claude), attributed to `Herdr Core.app` (the Full Disk Access grant lives on the bundle). The MacBook has no such job: the Herdr app starts its core and connects to the mini as `hc machine` `mini`. Graded by the heartbeat's `core` component and `doctor.sh` (`scripts/lib/core-health.sh`: `lib/core-up.sh` = socket answers AND launchd-born core, `hc server status`, `scripts/hc-responsible.py`, version parity); `make herdr-core-setup`, `make herdr-core-update`, `docs/herdr-core.md`, `docs/tcc.md` |
| `com.jkrumm.mini-apps` | KeepAlive | the apps page control endpoint on `127.0.0.1:7797`: status, start and stop of a registry service, the wake of a stopped door and MacWhisper's webhook doorbell (`mini-apps/app.ts`, `docs/mini-registry.md` §Apps page) |
| `com.jkrumm.mini-apps-idle` | 120s | stops an on-demand dev server whose door had no request for its idle window, from Caddy's door log (`mini-apps/idle.ts`) |
| `com.jkrumm.kuma-door` | KeepAlive | the Kuma door: `GET /h/<name>` on `127.0.0.1:8795` relays the loopback health URLs in `kuma-door/registry.json` for the homelab's Uptime Kuma (log `~/Library/Logs/kuma-door.{out,err}.log`) |
| `com.jkrumm.home-climate` | 600s | Eve Room climate → ntfy topic `home` (humidity, cold, heat, silent sensor; urgent when the dog is alone); owner repo `home`, `make climate-setup` |
| `com.jkrumm.home-nacht` | KeepAlive | follows the Homebridge `Nacht` switch: mirrors it into Do Not Disturb (`shortcuts run`), pushes the day's weather on the first morning off; owner repo `home` (`tools/climate/watch.ts`, via `secrets-run`) |
| `com.jkrumm.soloist-speaker` | KeepAlive | connects the Bluetooth speaker whenever the mini plays audio (Soloist or AirPlay); owner repo `home`, `make audio-setup` |
| `com.jkrumm.restart-resume` | RunAtLoad + 900s | the after-boot half of a planned restart started on the mini (`scripts/restart-resume.sh`): without the restart's marker a no-op; with it, waits for `recovery-check` to read 0 waiting, then sets the factory queue back (unclean: stays drained, exit 1); `make restart-resume-setup`, log `~/Library/Logs/restart-resume.log`, `docs/recovery-drill.md` §4 |
| `com.jkrumm.hc-reap` | 1800s | the herdr-core janitor (`rd reap`, `scripts/hc-reap.py` over `hc connect`, only while the core runs): the janitor rules on `terminal.list` — closes (`terminal.kill` + `rm`) finished agents with a clean, pushed checkout (`REAP_IDLE_H`, 12; idle age from the `jk.claude.session` label's transcript) (never a terminal without a `factory.key` label or a `plan:<repo>` one, a working agent, a dirty/unpushed tree or a terminal with live children), messages dirty ones, closes orphan shells, stops `claude --bg` leftovers > 24 h; `make hc-reap-setup`, actions in `~/Library/Logs/hc-reap.log` |
| `com.jkrumm.claude-accounts-poll` | KeepAlive (also on the MacBook) | quota poller + login keepalive: `claude-account poll --daemon` (the factory accounts package, `docs/claude-accounts.md` §Package) samples an account a session feeds every 10 min, an idle one every 30 min (±20 %, 429 backoff), and every 60 min renews and verifies logins like `refresh --all` (0 tokens); feeds the quota cache; log `~/Library/Logs/claude-accounts-poll.log` |
| `com.jkrumm.obsidian-autostart` | RunAtLoad | Obsidian app |

### hermes-agent

| Label | Schedule | What |
|-|-|-|
| `ai.hermes.gateway` | KeepAlive | Hermes gateway (plist generated by hermes_cli) |
| `com.jkrumm.hermes-backup` | 03:00 daily | backup |
| `com.jkrumm.hermes-liveness` | 300s | Kuma push monitor |

**The launchd row above is not the whole of Hermes.** `ai.hermes.gateway` also
runs an in-process cron layer — one live job (the usage weekly report; the
agents-overview digest was paused 2026-09-08) registered with `hermes cron`,
invisible to launchd and to `architecture-check.sh` because it never leaves the
gateway process. Registry: `hermes-agent/docs/scheduled-jobs.md`; model:
[[agent-platform]]
(superseded on the dispatch mechanics — see its own banner).

### modelpick

| Label | Schedule | What |
|-|-|-|
| `com.jkrumm.modelpick-refresh` | 06:00 daily | bun run refresh: catalog → probe → collect → release alerts (ntfy `models`) (make refresh-setup) |
| `com.jkrumm.modelpick-web` | KeepAlive | data server for Argo `/models` (`/api/efficiency`) and the TTS playground on :7727 behind the Caddy `modelpick.test` entry; a LaunchAgent, not a container, because its SQLite file is shared with host-side writers (`make web-setup`) |

### weatherorb

| Label | Schedule | What |
|-|-|-|
| `com.jkrumm.orb.capture-relay` | 6 h | relay of the capture ledgers and files between the VPS and the HomeLab (Issue 1400), `make capture-relay-install` from the default-branch checkout; tier manual in the registry |
| `com.jkrumm.orb.clocks-audit` | weekly (Mon 07:05) | audit of every loaded job on the mini, the VPS and the HomeLab (Issue 1285), `make clocks-install HOST=mini` from the default-branch checkout; tier manual in the registry |
| `com.jkrumm.orb.site-record` | 3 h | V2 site record (replaces the daily `corpus-extend`), `make v2-corpus-install JOB=sites` from the default-branch checkout; tier manual in the registry |

The nine V1 service agents (`serve`, `tileserver`, `public`, `sync`, `watchdog`, `retention`, `verify`, `worker-ingest`,
`worker-round`) were disabled since V1 froze (2026-11-14) and their plists were removed by `make mini-prune` on
2026-11-15: a disabled registry row is a leftover, not a state. Reviving V1 is `make launchd-install` in `weatherorb`,
which writes them again, with their registry rows and map rows.

The 1200s/900s/hourly/daily/3 h timers that used to ingest, log, archive,
backfill and run blend rounds (`obs`, `fcstlog`, `archive`, `backfill`, `round`) are
DBOS schedules inside the two workers now, not launchd jobs.

The last two are not templated in `weatherorb/ops` — installed by hand, owned by
the weatherorb session workflow.

### others

| Label | Owner | Schedule |
|-|-|-|
| `com.jkrumm.linewatch-collector-agent` | linewatch | KeepAlive |
| `com.jkrumm.linewatch-watchdog` | linewatch | KeepAlive |
| `com.jkrumm.linewatch-app` | linewatch | KeepAlive (:7731, loopback) — the API, Ookla and router poller, native since Issue 1219 (was the Colima container); door `linewatch.test`; `make -C ~/SourceRoot/linewatch app-stop` stops it |
| `com.jkrumm.linewatch-heartbeat` | linewatch | 60s |
| `com.jkrumm.rb` | rb | KeepAlive (127.0.0.1:4050, health `/api/health`) — rb native since Issue 1184 (was the Colima containers), from a release dir `~/.rb/releases/<sha>` through its `scripts/launch.sh`; tier core, always reachable; doors `rb.test` and `tailscale serve` on :7730; its headless Chrome runs only during a fetch run (about 0.4 GiB, stopped after 180 s idle) |
| `com.jkrumm.basalt-native-lab-outbox` | basalt-native-lab | 600s — `jobrun` runs `scripts/mac-deploy.sh flush`: pushes the Mac zips a deploy left in the outbox once the MacBook answers; only the newest version of each arm is kept; log `~/Library/Logs/basalt-native-lab-outbox.log` |
| `com.jkrumm.basalt-reference` | basalt-server | KeepAlive (127.0.0.1:7741, `ThrottleInterval` 60) — basalt-server's reference app, from a release dir `~/.basalt-reference/releases/<sha>` through its `scripts/launch.sh`; tier core; tailnet-only door `basalt-reference.test`; database `basalt_reference` (peer login) in the mini's Postgres. Dotfiles installs the plist without loading it and writes `~/.basalt-reference/env.tpl`, where `launch.sh` gets its `API_TOKEN` reference (`make basalt-reference-setup`); the basalt-server deploy loads it |
| `com.jkrumm.mail-core` | argo | KeepAlive (127.0.0.1:7742, `ThrottleInterval` 60) — the mail core (row mail-core builds it; this host side is row mail-host): every mail account synced into database `mail` of the mini's Postgres and served as one API for agents and Argo, from a release dir `~/.mail-core/releases/<sha>` through `apps/mail-core/scripts/launch.sh`; tier core; tailnet-only doors `mail.test`, `mail.mini.jkrumm.com` and `mail.jkrumm.com` (extra FQDN door, the Google OAuth redirect host; DNS moves to the mini at row mail-core's cutover); roles `mail` (service) and `mail_read` (views), both peer login. Dotfiles installs the plist without loading it and writes `~/.mail-core/env.tpl` (Bridge address, the documents root the attachment export writes `Eingang/Mail` below, the one Bridge login that serves every Proton address (combined mode) and the Google OAuth client from `op://mini/google-mail-oauth`; `make mail-core-setup`; every mail secret and its reader: `docs/mail-secrets.md`); the argo deploy loads it. Classifies the mail no rule decides on Haiku through the inference gateway on loopback (`LLM_WIRE=anthropic`, caller `mail-core`, its door token `op://mini/mail-core/GATEWAY_DOOR_TOKEN`, written into the gateway's file by `make mail-core-setup`; billed to the Claude API credit). Reads Proton Bridge on the homelab over `tcp:1143` (ACL `tag:devhost → tag:homelab`); the send door stays on the VPS container. The VPS app's cleanup page reaches the API through a `tailscale serve` door on `:8797` (ACL `tag:vps → tag:devhost`, `tcp:8797`) and authenticates with the owner-session bearer `op://mini/mail-core/SESSION_TOKEN` (`MAIL_CORE_TOKEN_SESSION` in `env.tpl`, the caller named `session`); the write routes (drafts, labels, flags, calendar events) answer 403 to every other key unless `MAIL_CORE_WRITE_KEYS` in `env.tpl` names it: `writer,verify` (`MAIL_CORE_TOKEN_WRITER`, `op://mini/mail-core/WRITER_TOKEN`; `MAIL_CORE_TOKEN_VERIFY`, `op://mini/mail-core/TOKEN_VERIFY`, for argo's `make verify-mail-core-writes`) |
| `com.jkrumm.usage-tracker` | usage-tracker | 900s |
| `com.jkrumm.usage-tracker-prices` | usage-tracker | 04:20 daily — `prices-sync` under `jobrun`: refreshes the model price catalog behind `usage.compute_cost` |
| `com.jkrumm.usage-tracker-quota` | usage-tracker | 60s — `quota-sample` under `jobrun`: stores Claude account quota into `usage.quota_samples` |
| `com.jkrumm.usage-tracker-report` | usage-tracker | Monday 07:00 — `report weekly` under `jobrun`: writes the weekly "where the window went" report that Hermes posts at 07:30 |
| `com.jkrumm.walkingpad` | walkingpad-mac | KeepAlive |
| `com.jkrumm.agent-workflows-host` | agent-workflows | KeepAlive (:7791, loopback) |
| `com.jkrumm.argo` | argo | KeepAlive (:7737, loopback) — the live Argo since 2026-10-30, from `~/.argo/releases/<sha>`, crons on; Caddy doors `argo-live.test` and `argo.jkrumm.com` (extra FQDN door); health for Kuma through the Kuma door `/h/argo` |
| `com.jkrumm.agent-workflows-audio` | agent-workflows | KeepAlive (:7792; audio process, same release dir as the host) |
| `com.jkrumm.agent-workflows-gateway` | agent-workflows | KeepAlive (:7794, loopback) — the inference gateway (`packages/gateway`, `gateway/<build>/` under `~/.agent-workflows`, not the release dir; restarted by a deploy only when its build changed). The one process that holds provider keys: the personal IU key and one API key per Claude Console org (`iu`, `me`, `me2`, from `config/claude-accounts.json` `platform` blocks, `docs/claude-accounts.md`). Callers present a door token from `~/.agent-workflows/data/door-tokens`; its own SQLite ledger is the outbox for `usage.records`. Claude Code stays outside it |
| `com.jkrumm.research-chrome` | agent-workflows | KeepAlive — headed Chrome with DevTools on loopback `:9222` and its own profile under `~/.local/share/research-chrome`; the browser `agw web fetch` falls back to for pages a plain client cannot read (`make research-chrome` in agent-workflows) |
| `com.jkrumm.iris` | iris | KeepAlive (:7730, loopback) |
| `com.jkrumm.iris-backup` | iris | 03:10 daily, under `jobrun`: `scripts/db-backup.ts` from the deploy clone writes a `VACUUM INTO` dump of `iris.db` to `~/.iris/backups` (14 kept) and rsyncs it to `HDD/backups/iris` |
| `com.jkrumm.iris-deploy` | iris | 120s — deploy-on-push poller (CI-green and idle gated) |
| `com.jkrumm.iris-testflight-crashes` | iris | 3600s — `scripts/testflight-crashes.ts` from the deploy clone under `jobrun`: reads new TestFlight crash reports from App Store Connect and files one factory Issue per crash signature (`factory issue new --repo iris`) |
| `com.jkrumm.finances` | argo | KeepAlive — `apps/finances` of the release `~/.finances/current`, started through its `scripts/launch.sh`; the four finances plists are `launchd/` here, installed once by `make finances-setup` (the argo deploy swaps the release) |
| `com.jkrumm.finances-market` | argo | 86400s — `jobrun` runs `bin/fin.ts market sync --json` from `~/.finances/current/apps/finances`, log `~/Library/Logs/finances-market.log` |
| `com.jkrumm.epos-import-dashboard-athena-publish` | epos-import-dashboard-athena | 04:00 and 06:00 daily — `jobrun` runs the import-dashboard nightly runner from `~/.local/libexec/import-dashboard-nightly`, log `~/Library/Logs/epos-import-dashboard-athena-publish.log`; tier on-demand, registered in the repo's `mini-services.yaml` (row `import-dashboard-publish`) |
| `com.jkrumm.soloist` | home | KeepAlive — the audio tool `tools/audio/soloist.sh` under `secrets-run` |
| `com.jkrumm.soloist-oben` | home | KeepAlive — the second Soloist instance (Spotify device Oben), same script with `SOLOIST_INSTANCE=oben` |
| `com.jkrumm.home-hub` | home | KeepAlive (:7745, loopback) — the home hub HTTP API over `bin/home` (`home/docs/hub.md`), behind `johome.test` and its tailnet twin |
| `com.jkrumm.home-tunnel` | home | KeepAlive (metrics :7749, loopback) — cloudflared for the tunnel `mini`, the guests' public door: it routes `johome.jkrumm.com` to the hub guest listener `127.0.0.1:7747` and nothing else; `make tunnel-setup` in the home repo (`home/docs/hub.md` §Guests), token `op://mini/cloudflare-tunnel/TOKEN` |
| `com.jkrumm.software-factory` | software-factory | KeepAlive (:7793, loopback; the Console on :7795, loopback, same process — read-only plus the owner's answer verbs, never starts a session; the marks listener on :7796, loopback, same process — the owner's marks on running pages, reached only through a dev server's /marks pass-through and the Console listener's, no door of its own; door `factory.test` / `https://factory.<DEV_DOMAIN>`, `config/Caddyfile`) — the factory server (`factory` CLI) from a release dir `~/.software-factory/releases/<sha>`, started through its `scripts/launch.sh` (`secrets-run`, fails closed) |
| `com.jkrumm.homebridge` | home | KeepAlive — Homebridge for Apple Home, installed by `make homebridge` in the home repo |
| `com.jkrumm.factory-door` | software-factory | KeepAlive (:8796, loopback, tailscale serve in front) — the alert door, same release dir as the factory server; files Issues over the socket, holds no token of the factory |
| `com.jkrumm.software-factory-drill` | software-factory | Sunday 04:30 — `jobrun` (`--every 604800 --timeout 7200`) runs `make drill` in the software-factory main checkout: five failure cases on the scratch project, some of which kill and roll back the live factory server; a failed case files a signal (`software-factory/docs/operations.md` §The weekly drill). Installed by its `make drill-setup`, log `~/Library/Logs/software-factory-drill.log` |
| `com.jkrumm.vps-pg-backup` | vps | 03:15 daily — mini Postgres to the HomeLab, ends with a restore drill (`vps/docs/mini-postgres.md`) |
| `com.iu.prometheus-epos-token` | IuRoot (epos-tool-athena) | 300s |
| `com.iu.prometheus-conduktor-token` | IuRoot | 21600s |
| `com.iu.prometheus-vpn-watcher` | IuRoot | KeepAlive |
| `com.iu.prometheus-dashboard-autodeploy` | IuRoot | 600s — deploys the public dashboard from origin/main |
| `com.iu.tool-checkout-follow` | IuRoot (epos-tool-athena) | 300s — `bash/tool-checkout.sh`: fetch plus detached checkout of origin/main for the tool-checkout dashboard worktree |
| `com.iu.athena-repo-sync` | IuRoot (epos-tool-athena) | 600s — `bash/repo-sync.sh run`: keeps epos-tool-athena and epos-knowledge-athena current, pushes committed knowledge notes |
| `com.iu.athena-sprint-ensure` | IuRoot (prometheus-dashboard) | 07:30 daily — `analysis/with-heartbeat.sh sprint-ensure`, which runs `epx jira sprint-ensure --commit`; logs to `/tmp` (the gap below) |
| `com.jkrumm.agent-workflows-shop-watch` | agent-workflows | 21600s — `jobrun` runs `agw shop watch --commit`, log `~/Library/Logs/agent-workflows-shop-watch.log` |
| `com.jkrumm.agent-workflows-vault-steward` | agent-workflows | Sunday 05:00 weekly — `jobrun` (`--every 604800 --timeout 14400`) runs `agw vault-steward --commit --wait 14400`, log `~/Library/Logs/agent-workflows-vault-steward.log` |
| `com.jkrumm.epos-import-dashboard-athena-refresh` | epos-import-dashboard-athena | 300s — `jobrun` runs `refresh.py poll` from `~/.local/libexec/import-dashboard-nightly` (the nightly publish row's sibling) |
| `com.jkrumm.home-guard` | home | 3600s, RunAtLoad — `jobrun` runs `tools/guard/run.ts` under `secrets-run`, log `~/Library/Logs/home-guard.log` |
| `com.jkrumm.home-av` | home | KeepAlive, RunAtLoad — `uv run --script tools/av/av.py serve` from the home repo, log `~/Library/Logs/home-av-daemon.log` |
| `com.jkrumm.orb.build` | weatherorb | RunAtLoad, restarted on failure — `orb daemon run build` from `~/orb/current`, data on `/Volumes/orb-data` |
| `com.jkrumm.orb.serve` | weatherorb | KeepAlive, RunAtLoad — `orb serve` from `~/orb/current` |
| `com.jkrumm.vps-gh-actions-telemetry` | vps | 60s — `jobrun` runs `scripts/gh-actions-telemetry.py` under `secrets-run`, log `~/Library/Logs/vps-gh-actions-telemetry.log` |
| `com.jkrumm.finances-etf` | argo | Sunday 06:30 — `jobrun` runs `bin/fin.ts etf sync --json` from the release dir `~/.finances/current/apps/finances`, log `~/Library/Logs/finances-etf.log` |
| `com.jkrumm.paper-inbox` | argo | 300s — `jobrun` runs `scripts/inbox-job.sh` of `apps/paper` from the live Argo release, log `~/Library/Logs/paper-inbox.log` |
| `com.jkrumm.finances-freshness` | argo | 07:30 daily — `jobrun` (`--timeout 900`) runs `scripts/freshness-job.sh` from the release dir `~/.finances/current/apps/finances`, log `~/Library/Logs/finances-freshness.log` |
| `com.jkrumm.paper-inbox-eval` | argo | Monday 06:15 weekly — `jobrun` (`--every 604800 --timeout 900`) runs `scripts/inbox-eval-job.sh` of `apps/paper` from the live Argo release, log `~/Library/Logs/paper-inbox-eval.log` |

Two of the four IU jobs (`epos-token`, `conduktor-token`) log to `/tmp` — a known gap, owned by `epos-tool-athena`,
not fixed here because IuRoot repos are out of this map's write scope, and one
that bites on a schedule: macOS sweeps `/tmp` files untouched for three days,
and launchd opens its stdio once at spawn, so a swept log leaves the job writing
into an unlinked inode. `vpn-watcher` logs correctly under the repo's own
`vpn/state/`. `com.iu.athena-sprint-ensure` (IuRoot prometheus-dashboard) logs to `/tmp` the same way.

`com.1password.1password-launcher` is a vendor LaunchAgent, not owned by any
repo above. `com.radiosilenceapp.agent` used to sit beside it in
`/Library/LaunchAgents` looping on exit 78 with no app installed; it was removed
2026-09-08. `architecture-check.sh` now scans that directory too, so the next
such stray fails the assertion instead of hiding from it.

## LaunchAgents — MacBook

**Parked while at home (van gear):** the 60 s netgear-watchdog and the 15 min van-sampler
(both `jobrun`, owner `tinycast-extensions`). Back in the van: `make watchdog-setup
van-sampler-setup` there (the sampler is gated on a passing Bluetooth spike), restore both
rows to the list below (original text: this file's git history), and un-hide the `netgear` / `van-power` Tinycast extensions.

`com.jkrumm.appearance-sync` (WatchPaths, Herdr app light/dark) ·
`com.jkrumm.batt-reset` (09:00) · `com.jkrumm.brain-sync` (5 min) ·
`com.jkrumm.claude-accounts-poll` (KeepAlive, the same poller as on the mini) ·
`com.jkrumm.db-tunnel` (KeepAlive) ·
`com.jkrumm.host-agent` (KeepAlive, the mini's collector with `host.name=macbook`; `make agent-setup`, reloaded by `dotfiles-sync`, `docs/host-agent.md`) ·
`com.jkrumm.mactop` (KeepAlive, `mactop --headless` for that collector, as on the mini) ·
`com.jkrumm.basalt-lab-install` (WatchPaths on `~/Inbox/mini/basalt-lab`, every 300 s: installs pushed Basalt Lab apps, tools and rating sets; `docs/macbook.md` §Basalt Lab delivery) ·
`com.jkrumm.runner-mode` (KeepAlive, 10 s tick: keeps the MacBook awake and offers factory step slots at home on mains or when switched on, and posts its state to host-agent every 30 s; `docs/macbook.md` §Runner mode) ·
`com.jkrumm.opbackup` (hourly guard; runs through `~/.local/libexec/herdr-core-launcher`, the Full Disk Access umbrella for `op`) ·
`com.jkrumm.smb-keepalive` (60 s +
network change, `jobrun`, remounts a stale HomeLab Samba share) · `com.jkrumm.tailnet-sshd`
(KeepAlive, :2222 door) · `com.jkrumm.docker-ondemand` · `sh.brew.sleepwatcher` ·
`sh.brew.ntfy-mac` (push notifications) · `cc.chlc.batt` (root daemon, the
charge limiter). The machine is MDM-managed — Jamf, Okta, Adobe and the cancom
hardening daemons are corporate, not mapped; `architecture-check.sh` asserts only
the `com.jkrumm.` / `sh.brew.` / `homebrew.mxcl.` / `cc.chlc.` prefixes there.
Rationale for every one of these: `docs/macbook.md`.

## Service registry and tiers

`config/mini/services.yaml` lists every launchd job, container, VM and dev-server door on the mini with its owner repo,
tier, memory budget and start/stop verbs; a repo adds its own in a `mini-services.yaml` at its root. The mini has two
VMs: Colima's `default`, and the VPN's Apple `container` micro-VM, run by `com.iu.prometheus-vpn-watcher`. `make mini-ps` shows
tier, state and footprint against budget, plus drift (an unregistered loaded job, a program inside a worktree). Format,
verbs and grading: [`mini-registry.md`](mini-registry.md).

| Tier | Rule | Members |
|-|-|-|
| `core` | always on | herdr-core, the factory, agent-workflows, Postgres, Caddy, hermes, the home jobs, iris, argo, finances, modelpick, linewatch, rb, the schedules |
| `on-demand` | starts on the first request, stops after an idle window | dev servers behind `.test` doors, `shared-chrome`; `research-chrome` has the tier but always runs |
| `manual` | started and stopped as a profile | `work` (student-enrolment containers), `dev-db` (mariadb, redis, clickstack) |

The tier is recorded here and enforced by nothing yet; the rows that make `on-demand` and `manual` real are in
`docs/plan.yaml`. `make doctor` and the heartbeat component `check_registry` fail on a loaded job the registry does not know.

## Doors (inbound)

Every dev app's own `<name>.test` / `<name>.mini.jkrumm.com` door (23 of them —
argo, weatherorb, rollhook, …) is one row in `config/Caddyfile`, the single
registry — not repeated here. This table is everything else: the fixed,
non-Caddy doors.

The agent-workflows audio process (`:7792`) has a Caddy door too, `audio.test` and its tailnet twin, so Mac clients (MacWhisper) reach the OpenAI-compatible STT/TTS endpoint over the tailnet with their per-caller bearer token. It forwards only `/v1/audio/*` and `/audio/*`; everything else on that port (`/health`, `/api/*`) is a 404 at Caddy. The generator carries the restriction into the tailnet door (`scripts/lib/caddy-registry.py` → `scripts/caddy-tailnet.sh`).

The agent-workflows host (`:7791`) has the same kind of door for the image studio, `agw-image.test` and its tailnet twin: it forwards only `/door/image/*` (generate, edit, enhance) with a per-caller bearer token; `/health`, `/workflows/*` and every other path on that port are a 404 at Caddy.

| Door | Terminates at | Scope |
|-|-|-|
| `*.test` HTTPS | mini Caddy (`bind 127.0.0.1`) | local machine only |
| `https://<app>.mini.jkrumm.com` | mini Caddy wildcard block | tailnet, ACL `tag:devhost → tag:mac/tag:phone/tag:tablet` on 443 |
| `https://argo.jkrumm.com` | mini Caddy extra FQDN door (machine-local `~/.config/caddy-tailnet.hosts`, `docs/remote-dev.md`) → 127.0.0.1:7737 | tailnet, DNS-only A record → the mini's tailnet IP; `tag:mac/tag:phone/tag:tablet` on 443; the homelab and VPS get 403 from the source guard |
| `https://mail.jkrumm.com` | mini Caddy extra FQDN door (`~/.config/caddy-tailnet.hosts`) → 127.0.0.1:7742 | tailnet; `tag:mac/tag:phone/tag:tablet` on 443; the homelab and VPS get 403 from the source guard; 502 until the mail core is deployed. Its DNS-only A record still points at the VPS container's door (email-gateway's `/app`, `/api`, `/mcp`, `MAIL_HOST` gate): row mail-core repoints it to the mini's tailnet IP at the cutover; until then the mini's door answers at `mail.mini.jkrumm.com` |
| `:7730` (`rb`) | `tailscale serve` → 127.0.0.1:4050 | tailnet only |
| `:8081` (weatherorb tiles) | `tailscale serve` → 127.0.0.1:8081 | tailnet only |
| `:8795` (Kuma door) | `tailscale serve` → 127.0.0.1:8795 | tailnet, ACL `tag:homelab → tag:devhost` on `tcp:8795`; GET `/h/<name>` only, registry-mapped health URLs |
| `tcp:22` → mini | OpenSSH, key-only | tailnet `tag:mac → tag:mac` |
| `tcp:5900` → mini | macOS Screen Sharing (VNC) | tailnet `tag:mac → tag:mac`, MacBook → mini only |
| `tcp:8642` → mini | Hermes's OpenAI-compatible API (iris is its consumer; Argo's chat route was removed 2026-10-30 with its `tag:vps → tag:mac` grant) | no tailnet grant — the API server is currently off, port closed |
| `tcp:2222` → `<peer-host>` | userland sshd behind `tailscale serve --tcp` | tailnet `tag:mac → tag:mac` |
| `ssh homelab` / `ssh vps` | Tailscale SSH (keyless) | tailnet ACL |
| `tcp:445` (SMB `~/Shuttle`) | macOS smbd | tailnet `tag:mac → tag:mac` |
| `https://s3.jkrumm.com` (HomeLab files, S3) | homelab Caddy → VersityGW over existing folders (`homelab/docs/s3.md`); agents via `hl` | tailnet, `tag:mac` on 443 |
| `smb://samba.jkrumm.com` (`SSD`, `HDD`) | homelab Samba, bound to its Tailscale IP; mounted from the mini by `smb-keepalive` | tailnet, `tag:mac` + `tag:phone` on 445 |
| `https://johome.jkrumm.com` (guests) | Cloudflare tunnel `mini` (cloudflared, LaunchAgent `com.jkrumm.home-tunnel`) → the hub guest listener `127.0.0.1:7747`; the tunnel's only route | **public internet**, the mini's only public surface (no Funnel port is on), the guests' door: every request needs a card key behind the gate, deny by default. The Wi-Fi leg stays off: home's `make guest-teardown` removed its pf gate and Caddy site. Details: home `docs/hub.md` §Guests |

Live rows: `dotfiles-private/tailscale-serve.mini.conf` (serve/funnel) and
`tailscale-acl.jsonc` (grants) — this table is a snapshot, that repo is the
source of truth.

## Secrets flow

1Password → biometric seed (`make secrets-seed`) → SOPS+age cache on the mini →
`secrets-run` resolves `op://` refs at runtime, in memory. Full model, tiering
and the reseed trigger: `dotfiles-private/docs/design.md`.

**IU and Anthropic keys.** The personal IU key and the three Claude Console API keys
(`op://mini/claude-platform/`) resolve through `secrets-run` into the inference gateway's
process (agent-workflows' `scripts/launch-gateway.sh`). agw, its OpenCode server, Hermes,
`oc` and modelpick hold no provider key: each reaches every model through the gateway
(`127.0.0.1:7794`) with its own door token from `~/.agent-workflows/data/door-tokens`
(mode 0600, a caller per line, never in a repo or a log). `~/.config/agw/iu.env` is no
longer read. Claude Code (subscription logins)
never passes through it. Money flow and pool picking: agent-workflows `docs/gateway.md`;
the registry the pools come from: `docs/claude-accounts.md` §Platform.

## Watchers

One table of everything that watches something. Alert paths and the "nothing auto-heals"
rule: `docs/ops-signals.md`. Its one exception: the heartbeat restarts a factory server that is alive but does not answer
`GET /health` (`docs/ops-signals.md` §The one auto-heal). Kuma alerts post to Slack today; job failures go to ntfy topic `alerts`.

| Watcher | Mechanism | Watches | Alerts to | Who acts | Owner repo | Verdict |
|-|-|-|-|-|-|-|
| `com.jkrumm.devhost-health` liveness (`MacMini Dev Host - Push`) | push, **first** act of the run | the dead-machine checks only: tailnet Running, sshd listening, herdr-core socket answering (~15 s). Slow or hung components, swap pressure and a spent budget are WARN text, never DOWN | Kuma, Slack `Slack - Alerts` | the owner: the mini is unreachable or its core is dead | dotfiles | kept; reordered by issue 870 after nine false DOWNs in 48 h |
| `com.jkrumm.devhost-health` detail (`MacMini Dev Host Detail - Push`, opt-in URL file) | push, second | the 23 components (services, disk, memory, auth, jobs WARN, the service registry, quota, ...) | Kuma → the factory door, not the owner | a lead, through the door | dotfiles | kept; bounded (`jobrun --timeout 270`, per-component timeouts, 200 s budget) |
| Heartbeat side monitors: `MacMini Secret Seed - Push`, factory monitor | push (same scheduler, own monitors, pushed before the composite) | secrets-cache freshness, the factory's `GET /health` relay (tick and queue movement) | Kuma, Slack | the owner | dotfiles / software-factory (the `/health` source) | kept |
| `MacMini Drift - Push` | push | pins, brew-upgrade recency, pending macOS update, the Herdr core | Kuma, Slack (2-day interval) | the owner applies by hand (`make brew-upgrade`, `make mini-macos-update`); `make herdr-core-update` in a quiet window (an agent may run it) | dotfiles | merged into the heartbeat as a daily bounded side job, 2026-11-06 (`com.jkrumm.drift-check` retired) |
| Kuma door monitors (`Local / Mac mini door`) | pull (Kuma through `:8795`) | mini service health: agent-workflows host, audio and gateway, brain-web, walkingpad, argo, ... from `kuma-door/registry.json` | Kuma, Slack | the owner | dotfiles (door, registry) / homelab (monitors) | kept; replaces the heartbeat's four duplicated service probes (agw host/audio, brain-web, walkingpad), retired 2026-11-06; the audio-vs-host version-mismatch comparison was dropped with them on purpose (the door proves liveness only; agent-workflows' own `make verify` covers release parity) |
| Host agent (`com.jkrumm.host-agent`) | push (OTLP/HTTP, outbound) | mini CPU, memory, load, paging, network, disk, filesystem, process counts; power, SoC and GPU temperature, thermal state, memory pressure, GPU and core usage (from mactop) | ClickStack on the VPS (dashboards and the "host silent" alert live in the vps repo) | the vps lead, through the factory door | dotfiles (agent), vps (registry, alerts) | new 2026-11-17; replaced Beszel on 2026-11-19 (Issue 2101); runs beside the heartbeat |
| `jobrun` + `jobs-grade` | in-process record, then grading; each run also a span and metrics to ClickStack (`docs/background-jobs.md` §Telemetry) | every `jobrun` job: failure, absence, flapping, unloaded | a factory signal on the job's owner repo after 2 consecutive not-ok grades (once a day per job at most); ntfy topic `alerts` at priority 3 only when `factory` is unreachable; a WARN in the detail message; MacBook: a native notification on wake | a lead fixes it; nothing auto-heals | dotfiles | kept; the only grader |
| `com.jkrumm.jobrun-canary` | in-process probe | the job, then signal chain, end to end | jobs-grade, so a signal on dotfiles | a lead | dotfiles | kept |
| `make doctor` | on demand, and daily on the mini (`com.jkrumm.doctor`) | LaunchAgents, architecture map, service registry, brew, drift (no push), remote path | the terminal; the daily run files one factory signal per FAIL, never a page | whoever runs it; for a signal, a lead on the owner repo | dotfiles | kept; read-only (the daily run wraps it) |
| `com.jkrumm.factory-door` | alert door (inbound, `:8796`) | receives alerts from outside | files a factory Issue over the socket | the factory's lead is the Issue consumer; ops-signals.md does not cover it, so the exact flow is unspecified here | software-factory | kept |
| `brain-sync`, `brain-backup` own pushes (`Brain Sync - Push`, `Brain Backup - Push`) | push (dead-man) | vault reconcile, nightly vault backup | Kuma, Slack | the owner (backup failures are tickets, not pages) | dotfiles | kept; both jobs now under a `jobrun` deadline |
| `1Password Backup - Push` (opbackup, MacBook) | push | the weekly backup left the box | Kuma, Slack | the owner | dotfiles | kept |
| `com.jkrumm.hermes-liveness`, `Hermes Backup - Push` | push | Hermes gateway (and the inference gateway door token), the 03:00 backup | Kuma, Slack | the owner | hermes-agent | kept; see Open below |
| `com.jkrumm.linewatch-watchdog`, `com.jkrumm.linewatch-heartbeat` | push (`Home Line - Push`, `Home Line - Watchdog` latch) | the home internet line, the collector | Kuma, Slack | the owner | linewatch | kept; see Open below |
| `com.iu.prometheus-vpn-watcher` | in-process self-heal ladder (IuRoot, read-only mention) | the VPN | a desktop notification per the retired warden-era background-jobs note (git history) | unspecified | IuRoot | not reviewed here |

**`fseventsd` leak (2026-11-06):** the system daemon (pid 551, up 5 days) grew to 61 GiB, 55 GiB compressed, filled the 64 GiB swap and held `MacMini Dev Host - Push` DOWN. The heartbeat's memory component now names it above 10 GiB (WARN). The restart is `sudo killall fseventsd` (launchd respawns it at a few MiB; run it through `ask-human`, the mini's sudo password is MacBook-only). `launchctl kickstart -k system/com.apple.fseventsd` does **not** work: SIP refuses it. It recurred (2026-11-12: 2.1 GB, 260 % CPU, 5 days up, swapouts 5 GB per 300 s), so `com.jkrumm.fseventsd-watch` now restarts it hourly when its memory is above 1.5 GB or its CPU stays at 150 % for 10 min, through its line of the passwordless root list (`scripts/sudoers.d/factory-host`, installed by the owner with `make sudoers-install`: every line, who runs it and what it grants in `docs/global-reference.md` §Root commands without a password; until it is installed the job logs that and exits 0). Whether worktree churn feeds the leak is unproven: only 6 worktrees exist now, too few to implicate them.

**kern.maxvnodes trial (issue 1059, 2026-11-14):** `kern.num_vnodes` sat at its ceiling, 263168 of 263168, on the 32 GiB mini (~760 processes, 20+ worktrees, bun test, Playwright, two Colima VMs on virtiofs mounts of `$HOME`); every new file open then recycles a vnode, which shows up as kernel CPU, not memory: factory class `system` 1.82 cores, 6538 CPU s over the previous hour, the largest class. The trial raises the ceiling to 526336 (2x) through the root daemon `com.jkrumm.maxvnodes` (`launchd/com.jkrumm.maxvnodes.plist.template`, `make maxvnodes-install` through `ask-human`; deliberately not in `make setup`). Judged on the same 24 h before and after: class `system` cores and footprint, host CPU idle p50, pressure minutes, and `make maxvnodes-status` showing `num_vnodes` below its ceiling. Keep it only if the measure improves; roll back (`make maxvnodes-teardown`, same route) if the `system` footprint grows by more than the CPU falls. Before: `num_vnodes` 263168 = `maxvnodes` 263168 (100 %), class `system` 1.82 cores.

Not a watcher: `com.jkrumm.hc-reap` is the janitor. It closes finished factory agent terminals and messages a dirty one; it grades nothing.

**Open: other repos' pushers** (their scripts run without a bounded wrapper; not fixable from dotfiles, owner-repo follow-ups):
- `hermes-liveness` (hermes-agent)
- the weatherorb watchdog (weatherorb)
- the linewatch heartbeat and watchdog (linewatch)

## Monitoring (Uptime Kuma on homelab)

Push for the composite and the jobs — the ACL grants `tag:homelab → tag:vps` but
not `→ tag:mac`. Service health is pulled through the Kuma door (`:8795`, the one
narrow grant `tag:homelab → tag:devhost`), with monitors generated from
`kuma-door/registry.json`. Full rationale: [[mac-host-monitoring]],
`docs/devhost-health.md`.

The mini and the MacBook report host metrics to the estate's ClickStack through `com.jkrumm.host-agent` (`docs/host-agent.md`). The mini's disk, memory and host-silent alerts are ClickStack's (`docs/host-agent.md` §Alerts); Beszel was retired on 2026-11-19 (Issue 2101).

| Monitor | Pusher | Cadence |
|-|-|-|
| `Local / Mac mini door` (group, one `<service> - Door` monitor each) | Kuma **pulls** `https://<mini MagicDNS host>:8795/h/<name>`; generated by `make kuma-door-gen` | 120 s, 2 retries |
| `MacMini Dev Host - Push` | `devhost-health-check.sh` liveness (tailnet, sshd, core socket; first push of the run, ~15 s). The 23 slow components (herdr-core `hc`, Max quota, kernel panics, ...) follow in a second push (WARN text) and on the opt-in `MacMini Dev Host Detail - Push`; bounded, 270 s `jobrun` deadline | 10 min, 1 retry |
| `MacMini Secret Seed - Push` | cache-freshness check | 8 days, 1 retry |
| `MacMini Drift - Push` | `drift-check.sh`, a daily side job of the heartbeat (no agent of its own) | 2 days, no retry |
| `Brain Sync - Push` | brain-sync agent | 4 h backstop, 1 retry |
| `Brain Backup - Push` | brain-backup agent | 25 h |
| `Hermes Agent - Push` | hermes-liveness | 6 min |
| `Hermes Backup - Push` | hermes-backup agent | 25 h |
| `WeatherOrb Watchdog - Push` | weatherorb watchdog | 35 min |
| `WeatherOrb Watchdog - Degraded` | weatherorb watchdog (degraded-state beat) | 35 min |
| `Home Line - Push` | linewatch | 4 min |
| `Home Line - Watchdog` | linewatch watchdog latch | 10 min, 2 retries |
| `1Password Backup - Push` | opbackup (MacBook) | weekly |

Every push monitor has `maxretries: 1` with `retry_interval = min(interval, 1 h)`, so a flake does not page and time-to-DOWN stays ≈ interval. Three are exceptions, listed in `homelab/uptime-kuma/AGENTS.md`: `MacMini Drift - Push` (`maxretries: 0`, a once-a-day verdict push with no second beat in the retry window, so a `down` must page at once with its own message), `Software Factory - Push` (`maxretries: 0`) and `Home Line - Watchdog` (`maxretries: 2`). Backstops (Brain Sync) run at a 4 h interval.

Declarative source: `homelab/uptime-kuma/monitors.yaml` (`make uk-sync`).

**The inference gateway has no Kuma monitor of its own.** agent-workflows' `make verify`
probes it (its `/health` at the deployed build, then real Haiku calls through it with
their `source='gateway'` rows); `/health` also reports the ledger (unsynced,
quarantined), each pool's meter and its last reconcile error. Hermes' liveness check
(`scripts/inference-gateway-check.sh`) withholds its heartbeat when the gateway's
`/health` is not ok or its `hermes` door token is refused, and Hermes' `make verify`
checks both: a gateway outage turns the `Hermes Agent - Push` monitor red.

## Pinning policy

`caddy` is pinned (its dependencies too, or the pin rots); `colima` is
deliberately unpinned and asserted instead. Full rationale: `docs/homebrew.md`.

Related: [[remote-dev-stack]] · [[mac-host-monitoring]] · [[agent-overview-loop]] · [[agent-platform]]
