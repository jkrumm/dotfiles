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
- **Windows onto the mini.** The Herdr app (live terminals), the Iris chats (Hermes's channel), Argo `/agents` (the durable record), the brain reader, Herdr mobile (the phone surface).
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
| `hermes-agent` | Hermes gateway — the narrate / answer / route front door (`docs/agent-platform.md`); files work as a GitHub issue (nothing works it automatically) and runs a cron layer | see [[agent-platform]] |
| `warden` | **Switched off** — reference only, no LaunchAgent, port or caller. Unattended work is a factory Issue | docs: `warden/DESIGN.md`, `warden/STATE.md`; final ledger backup in `homelab:hdd/backups/warden-final/` |
| `agent-workflows` | The agent platform (public repo; concept in its `docs/concept.md`): host (`127.0.0.1:7791`), audio process (`:7792`) and inference gateway (`:7794`). `GET /health` is unauthenticated (200 `ok` / 503 `degraded`), everything else bearer-gated; only the gateway holds provider keys (§Secrets flow) | runs natively from a release dir `~/.agent-workflows/releases/<sha>` (`make deploy`, never the main checkout); Postgres database `agent_workflows`; CLI `~/.local/bin/agw` |
| `iris` | Voice-memo server: a phone memo is uploaded as segments, transcribed, routed to Hermes, summarized and notified. The Swift apps (iPhone and Mac) are under `apple/` | runs natively here (`com.jkrumm.iris{,-deploy}`, deploy clone `~/.iris/app`, data `~/.iris/data`, `iris.mini.jkrumm.com`) |
| `walkingpad-mac` | Go host daemon for the KingSmith WalkingPad P1 (BLE to the pad, loopback API on `127.0.0.1:7706` for the Kuma probe; a token-guarded remote listener on `127.0.0.1:7708` behind the tailnet door `https://walkingpad.mini.jkrumm.com` (`config/Caddyfile`), SQLite, sessions synced to Argo). Its client is the Swift menu bar app `WalkingPad.app` (`apple/`) on the MacBook, which talks to the host over the same API (install: its `docs/app-install.md`) | the factory project `walkingpad-mac`; `make deploy` installs the host into `/Applications` and restarts `com.jkrumm.walkingpad` |
| `ntfy-mac` | Native macOS client for ntfy servers, a public product (Swift, CLI-first). A factory project, `deploy.mode none`: users get it from its manual Release workflow | no server here; the mini builds it, the owner runs it on the MacBook (`make install-macbook`) |
| `basalt-swift` | The basalt look for his Swift apps (public Swift package, tokens generated from basalt-ui); iris, `ntfy-mac` and `walkingpad-mac` pin it by commit. A factory project, `deploy.mode none` | no server here |
| `shutterflow` | The photography app (Tauri desktop app on a Rust core, plus the share server at `shutterflow.app`); photo-flow is discontinued. A factory project | developed, gated and released here, with a lab of sample photos in `~/ShutterflowLab`; the owner's library and his installed app live on the MacBook only (shutterflow `docs/decisions/0059`, `docs/engineering/dev-host.md`) |
| `email-gateway` | The gateway for all personal mail — Proton via the homelab's Bridge, Resend, later Gmail; send, sync, classify, read. Renamed from `bun-email-api` 2026-09-27; target in its `docs/vision.md` | container on the VPS (RollHook) |
| `basalt-ui-obsidian` | Obsidian plugin building the brain reader | |
| `basalt-ui-mail` | Mail client frontend on basalt-ui (public npm package, demo on invented mail); argo mounts it over its mail core. A factory project | no server here |
| `home` | Apple Home control + diagnostics via HomeClaw (`homeclaw-cli`), plus TVs and audio. See the [home skill](../skills/home/SKILL.md) for commands. | HomeClaw in `/Applications` must run in the GUI session; MacBook reaches it over SSH |
| `free-planning-poker`, `jkrumm.com`, `kobo-mods`, `rollhook`, `rollhook-action`, `modelpick`, `rb`, `usage-tracker`, `linewatch`, `basalt-native-lab`, `basalt-ui-draw`, `sy-serendipity`, `jkrumm`, `mother-website`, `confluence-toolbelt` | see each repo's own `AGENTS.md` (`confluence-toolbelt`: `README.md`) | `finances` is archived: its code is `apps/finances` in `argo` |
| `weatherorb` | weather/wave service; its jobs are declared in its `mini-services.yaml` and listed below | |
| `dispatch-scratch`, `factory-gameday` | disposable dispatch test target and factory drills | by design |
| `homelab`, `homelab-private`, `vps` | server stacks, reached over Tailscale SSH | |
| `software-factory` | The factory: server, `factory` CLI, Console and alert door | runs natively here (`com.jkrumm.software-factory`, `com.jkrumm.factory-door`) from `~/.software-factory/releases/<sha>` |
| `basalt-server` | Public monorepo for the backend standard: the npm packages `basalt-config` and `basalt-server` (published by CI through `make release`) and a reference app, deployed on the mini as `com.jkrumm.basalt-reference`. A factory project shipped by pull request | |
| `basalt-ui` | The design system for his React apps, a public npm package; every consumer pins the published version | dev doors `basalt.test` and `basalt-playground.test` |

### Run on the MacBook (checkout on the mini too)

| Repo | Purpose |
|-|-|
| `image-gateway` | the Tauri studio — a GUI app belongs on the machine with a human at it; it generates through agw's image door on the mini (the VPS gateway is retired) |
| `tinycast-extensions` | the personal Tinycast extension (TickTick, Claude usage, Netgear M2) — Tinycast and the router's LAN both live here |

## LaunchAgents — mini (gui/501 unless noted)

Every label here is asserted by `scripts/architecture-check.sh`, and a short fixed list of
boot-critical labels (`LAUNCHD_KEEPALIVE` in `scripts/devhost-health-check.sh`) also by the heartbeat. Homebrew 6 writes
`sh.brew.<name>` on the next start/restart and deletes `homebrew.mxcl.<name>`
(both still `homebrew.mxcl.*` on the mini today); both names map to the same
row and `scripts/lib/brew-service.sh` resolves whichever exists.

### dotfiles

| Label | Schedule | What |
|-|-|-|
| `com.jkrumm.docker-ondemand` | KeepAlive | owns the docker socket and answers every call that the mini runs no Docker VM; the Colima VM starts by hand only (`colima/AGENTS.md`) |
| `com.colima.docker-socket` | daemon (root) | `/var/run/docker.sock` symlink at boot |
| `com.jkrumm.maxvnodes` | daemon (root), RunAtLoad one-shot | raises `kern.maxvnodes` to 526336 (2x stock) at boot; `make maxvnodes-status`, rollback `make maxvnodes-teardown`; §kern.maxvnodes trial |
| `sh.brew.caddy` | daemon (root) | local HTTPS + tailnet doors |
| `sh.brew.dnsmasq` | daemon (root) | `*.test` DNS |
| `sh.brew.tailscale` | daemon (root) | tailnet |
| `sh.brew.postgresql@18` | KeepAlive | the mini's one Postgres on 127.0.0.1:5432 and two sockets declared in `config/postgres/cluster.yaml` — `docs/postgres.md` |
| `sh.brew.sleepwatcher` | KeepAlive | runs `~/.wakeup` |
| `com.jkrumm.brain-sync` | 300s | vault reconcile via GitHub |
| `com.jkrumm.brain-backup` | 03:30 daily | vault backup |
| `com.jkrumm.brain-web-refresh` | 300s | brain-web rebuild |
| `com.jkrumm.devhost-health` | 300s | the composite heartbeat → Kuma, plus side jobs (factory and secrets monitors, drift sweep, `ask-human reap`, pre-hang snapshot, kernel-panic push); `docs/devhost-health.md` |
| `com.jkrumm.mactop` | KeepAlive | both Macs: `mactop --headless` serving Apple Silicon metrics on 127.0.0.1:9101 for host-agent; `docs/host-agent.md` §mactop |
| `com.jkrumm.host-agent` | KeepAlive | both Macs: OpenTelemetry Collector (`agent/`), host metrics plus OTLP on 127.0.0.1:4416/:4417 (also `jobrun`'s spans) to ClickStack; `make agent-setup`, `docs/host-agent.md` |
| `com.jkrumm.lock-at-boot` | RunAtLoad | screen lock at login |
| `com.jkrumm.log-rotate` | 900s | copytruncate at 16 MB, list derived from our plists, plus the bounded Chrome clone sweep (`scripts/log-rotate.sh`) |
| `com.jkrumm.fseventsd-watch` | hourly at :10 | restarts a leaking `fseventsd` (memory > 1.5 GB, or CPU >= 150 % for 10 min) through the passwordless root list (`make sudoers-install`); `make fseventsd-watch-dry` |
| `com.jkrumm.host-churn` | 600 s | one row every 10 min of CPU share, `fseventsd` cores and busiest processes (`scripts/host-churn.sh`, `make host-churn`, `docs/remote-dev.md` §File churn) |
| `com.jkrumm.photos-analysis-stop` | 300s | holds Photos analysis stopped (SIGSTOP on `mediaanalysisd`); `make photos-analysis-off`, `docs/host-waste.md` §mediaanalysisd |
| `com.jkrumm.smb-keepalive` | 60 s + network change | mounts and heals the HomeLab Samba shares (`docs/macbook.md` §HomeLab Samba) |
| `com.jkrumm.sccache` | KeepAlive | the one sccache server on 127.0.0.1:4226, reached through `RUSTC_WRAPPER`; limits and why in `scripts/com.jkrumm.sccache.plist.template`, `make sccache-setup` |
| `com.jkrumm.disk-sweep` | 04:40 daily | bounds what regrows: caches, temp dirs, scratch and idle dependency dirs (`docs/disk.md` §Sweeps) |
| `com.jkrumm.check-record` | 02:30 nightly | runs every `make check` suite, records what each reads and signals a red one (`docs/check-selection.md`) |
| `com.jkrumm.agent-history` | 07:30 daily | packs old transcripts, redacted and without work repos, to the HomeLab (`docs/storage.md` §Agent history) |
| `com.jkrumm.disk-budget` | 06:15 daily | measures the disk budget (`config/mini/disk-budget.yaml`) and signals each row over its cap (`docs/disk.md`) |
| `com.jkrumm.ui-sdk-watch` | Mon 06:30 weekly | watches `@ui-sdk/react` and shadcn's default base, one factory signal on `basalt-ui` per trigger (`scripts/ui-sdk-watch.ts`) |
| `com.jkrumm.presence-sync` | 05:50 daily | publishes factory figures into jkrumm.com (commit and push deploys; a registry the site's test refuses is not pushed and files a signal for jkrumm.com) and syncs GitHub repo metadata (`scripts/presence-sync`, `make presence-sync-run`) |
| `com.jkrumm.door-check` | 06:30 daily | runs the status command of every agent door in `config/doors.yaml`; a door red twice fails the run (`make door-check-run`) |
| `com.jkrumm.ntfy-mac-health` | 09:30 daily | reads `ntfy-mac doctor` on the MacBook (`ssh iumac report ntfy-mac-doctor`); a new fault fails the run, a MacBook that does not answer does not |
| `com.jkrumm.doctor` | 06:45 daily | one factory signal per `make doctor` FAIL (`scripts/doctor-signals.ts`, `docs/ops-signals.md`) |
| `com.jkrumm.disk-sweep-fstrim` | every 4 h at :15 | the sweep's trim and temp-cache steps between the daily runs (`docs/disk.md`) |
| `com.jkrumm.external-volume-unlock` | 120s + on mount | unlocks the external volume when present but locked (`docs/external-ssd.md`) |
| `com.jkrumm.ext-mirror` | 05:00 daily, hourly to 22:00 while skipped or red | second local copy of HomeLab data on the external volume (`scripts/ext-mirror.py`, `docs/storage.md` §EXT mirror) |
| `com.jkrumm.hl-manifest` | 05:30 daily | file list of the HomeLab S3 buckets for `hl find` (`scripts/hl manifest`; a listing over 10 % shorter is refused) |
| `com.jkrumm.macwhisper-export` | every 10 minutes, rung early by MacWhisper's webhook | MacWhisper meetings on the MacBook into the vault's `Records/Meetings/`; a recording with no transcript gets no webhook and waits for the poll; rules in the header of `scripts/macwhisper-export.ts` |
| `com.jkrumm.browser-reap` | 1800s | ends orphaned test-browser Chrome trees, never the owner's Chrome or a persistent profile (`scripts/browser-reap.py`) |
| `com.jkrumm.shared-chrome` | on demand (`shared-chrome ensure`) | the one headless Chrome of the browse path, DevTools on `127.0.0.1:9223` (`scripts/shared-chrome.ts`, `make shared-chrome-status`) |
| `com.jkrumm.jobrun-canary` | 300s | end-to-end probe for the job → factory signal chain; exits 1 unless `config/jobrun-canary.json` is healthy |
| `com.jkrumm.hc-events` | KeepAlive | herdr-core event record into `~/.local/share/herdr-events/` (data: never rotated); `make hc-events-setup` |
| `com.jkrumm.hc-resume` | KeepAlive | restores Claude sessions and `jk.resume.cmd` tabs in kept terminals (header of `scripts/hc-resume.ts`, `docs/herdr-core.md`) |
| `com.jkrumm.herdr-core` | RunAtLoad (starter, mini only) | a starter, not the core: `scripts/herdr-core-start.sh` starts `Herdr Core.app`, whose detached one-shot job is the core, in the GUI session, and replaces a stray that runs no program; `make herdr-core-setup` / `herdr-core-update`, `docs/herdr-core.md`, `docs/tcc.md` |
| `com.jkrumm.mini-apps` | KeepAlive | apps page control on `127.0.0.1:7797` and MacWhisper's doorbell (`docs/mini-registry.md` §Apps page) |
| `com.jkrumm.mini-apps-idle` | 120s | stops an on-demand dev server whose door had no request for its idle window, from Caddy's door log (`mini-apps/idle.ts`) |
| `com.jkrumm.kuma-door` | KeepAlive | the Kuma door: `GET /h/<name>` on `127.0.0.1:8795` relays the loopback health URLs in `kuma-door/registry.json` for the homelab's Uptime Kuma (log `~/Library/Logs/kuma-door.{out,err}.log`) |
| `com.jkrumm.home-climate` | 600s | Eve Room climate → ntfy topic `home` (humidity, cold, heat, silent sensor; urgent when the dog is alone); owner repo `home`, `make climate-setup` |
| `com.jkrumm.home-nacht` | KeepAlive | follows the Homebridge `Nacht` switch: mirrors it into Do Not Disturb (`shortcuts run`), pushes the day's weather on the first morning off; owner repo `home` (`tools/climate/watch.ts`, via `secrets-run`) |
| `com.jkrumm.soloist-speaker` | KeepAlive | connects the Bluetooth speaker whenever the mini plays audio (Soloist or AirPlay); owner repo `home`, `make audio-setup` |
| `com.jkrumm.restart-resume` | RunAtLoad + 900s | after-boot half of a planned restart; without its marker a no-op (`docs/recovery-drill.md` §4) |
| `com.jkrumm.hc-reap` | 1800s | herdr-core janitor (`rd reap`): closes finished factory agent terminals, never the owner's (`docs/remote-dev.md` §Janitor rules) |
| `com.jkrumm.claude-accounts-poll` | KeepAlive (also on the MacBook) | Claude account quota poller and login keepalive (`docs/claude-accounts.md` §Package) |
| `com.jkrumm.obsidian-autostart` | RunAtLoad | Obsidian app |

### hermes-agent

| Label | Schedule | What |
|-|-|-|
| `ai.hermes.gateway` | KeepAlive | Hermes gateway (plist generated by hermes_cli) |
| `com.jkrumm.hermes-backup` | 03:00 daily | backup |
| `com.jkrumm.hermes-gc` | 04:00 daily | `hermes pm gc` (`hermes-agent/scripts/hermes-gc.sh`): drops superseded dependency environments so `~/.hermes` stays under its disk budget; jobrun grades it, no Kuma push |
| `com.jkrumm.hermes-liveness` | 300s | Kuma push monitor |

**The launchd row above is not the whole of Hermes.** `ai.hermes.gateway` also
runs an in-process cron layer, invisible to launchd and to `architecture-check.sh`.
Registry: `hermes-agent/docs/scheduled-jobs.md`; model: [[agent-platform]].

Hermes also registers one transient launchd job per gateway run, `com.nousresearch.hermes.runtime.<hash>` (`hermes_cli/gateway_launchd_runtime.py`). Hermes removes the finished ones at its next start, so no row names one; `architecture-check.sh` exempts that prefix.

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

### others

| Label | Owner | Schedule |
|-|-|-|
| `com.jkrumm.linewatch-collector-agent` | linewatch | KeepAlive |
| `com.jkrumm.linewatch-watchdog` | linewatch | KeepAlive |
| `com.jkrumm.linewatch-app` | linewatch | KeepAlive (:7731, loopback) — API and pollers; door `linewatch.test`; `make -C ~/SourceRoot/linewatch app-stop` |
| `com.jkrumm.linewatch-heartbeat` | linewatch | 60s |
| `com.jkrumm.rb` | rb | KeepAlive (127.0.0.1:4050, health `/api/health`), release dir `~/.rb/releases/<sha>`; tier core; doors `rb.test` and `tailscale serve` :7730 |
| `com.jkrumm.startpage` | basalt-ui-startpage | KeepAlive (127.0.0.1:7750) — start page server, release dir `~/.startpage/releases/<sha>`; tailnet-only door `start.test`, whose names its `env.tpl` allows (comment in `config/Caddyfile`) |
| `com.jkrumm.basalt-native-lab-outbox` | basalt-native-lab | 600s — pushes Mac zips left in the deploy outbox once the MacBook answers (`basalt-native-lab/docs/delivery.md`) |
| `com.jkrumm.basalt-reference` | basalt-server | KeepAlive (127.0.0.1:7741) — reference app; door `basalt-reference.test`; plist installed unloaded by `make basalt-reference-setup`, the basalt-server deploy loads it |
| `com.jkrumm.mail-core` | argo | KeepAlive (127.0.0.1:7742) — mail core; doors `mail.test`, `mail.mini.jkrumm.com`, `mail.jkrumm.com`, `tailscale serve` :8797 for the VPS; plist installed unloaded, the argo deploy loads it (comment above `MAIL_CORE_ENV` in the Makefile, `docs/mail-secrets.md`) |
| `com.jkrumm.usage-tracker` | usage-tracker | 900s |
| `com.jkrumm.usage-tracker-prices` | usage-tracker | 04:20 daily — `prices-sync` under `jobrun`: refreshes the model price catalog behind `usage.compute_cost` |
| `com.jkrumm.usage-tracker-quota` | usage-tracker | 60s — `quota-sample` under `jobrun`: stores Claude account quota into `usage.quota_samples` |
| `com.jkrumm.usage-tracker-report` | usage-tracker | Monday 07:00 — `report weekly` under `jobrun`: writes the weekly "where the window went" report that Hermes posts at 07:30 |
| `com.jkrumm.walkingpad` | walkingpad-mac | KeepAlive |
| `com.jkrumm.agent-workflows-host` | agent-workflows | KeepAlive (:7791, loopback) |
| `com.jkrumm.argo` | argo | KeepAlive (:7737, loopback), from `~/.argo/releases/<sha>`, crons on; doors `argo-live.test` and `argo.jkrumm.com`; Kuma door `/h/argo` |
| `com.jkrumm.agent-workflows-audio` | agent-workflows | KeepAlive (:7792; audio process, same release dir as the host) |
| `com.jkrumm.agent-workflows-gateway` | agent-workflows | KeepAlive (:7794, loopback) — inference gateway, the one process holding provider keys (§Secrets flow; agent-workflows `docs/gateway.md`) |
| `com.jkrumm.research-chrome` | agent-workflows | KeepAlive — headed Chrome, DevTools on loopback :9222, the fallback of `agw web fetch` |
| `com.jkrumm.iris` | iris | KeepAlive (:7730, loopback) |
| `com.jkrumm.iris-backup` | iris | 03:10 daily, under `jobrun`: `scripts/db-backup.ts` from the deploy clone writes a `VACUUM INTO` dump of `iris.db` to `~/.iris/backups` (14 kept) and rsyncs it to `HDD/backups/iris` |
| `com.jkrumm.iris-deploy` | iris | 120s — deploy-on-push poller (CI-green and idle gated) |
| `com.jkrumm.iris-testflight-crashes` | iris | 3600s — `scripts/testflight-crashes.ts` from the deploy clone under `jobrun`: reads new TestFlight crash reports from App Store Connect and files one factory Issue per crash signature (`factory issue new --repo iris`) |
| `com.jkrumm.finances` | argo | KeepAlive — `apps/finances` of the release `~/.finances/current`, started through its `scripts/launch.sh`; the four finances plists are `launchd/` here, installed once by `make finances-setup` (the argo deploy swaps the release) |
| `com.jkrumm.finances-market` | argo | 22:15 and 07:00 daily — `jobrun` runs `bin/fin.ts market sync --json` from `~/.finances/current/apps/finances`, log `~/Library/Logs/finances-market.log` |
| `com.jkrumm.epos-import-dashboard-athena-publish` | epos-import-dashboard-athena | 04:00 and 06:00 daily — `jobrun` runs the import-dashboard nightly runner from `~/.local/libexec/import-dashboard-nightly`, log `~/Library/Logs/epos-import-dashboard-athena-publish.log`; tier on-demand, registered in the repo's `mini-services.yaml` (row `import-dashboard-publish`) |
| `com.jkrumm.soloist` | home | KeepAlive — the audio tool `tools/audio/soloist.sh` under `secrets-run` |
| `com.jkrumm.soloist-oben` | home | KeepAlive — the second Soloist instance (Spotify device Oben), same script with `SOLOIST_INSTANCE=oben` |
| `com.jkrumm.home-hub` | home | KeepAlive (:7745, loopback) — the home hub HTTP API over `bin/home` (`home/docs/hub.md`), behind `johome.test` and its tailnet twin |
| `com.jkrumm.home-tunnel` | home | KeepAlive (metrics :7749) — cloudflared for the guests' public door (§Doors; `home/docs/hub.md` §Guests) |
| `com.jkrumm.software-factory` | software-factory | KeepAlive (:7793; Console :7795, marks listener :7796, all loopback) — factory server from `~/.software-factory/releases/<sha>`; door `factory.test` (`config/Caddyfile`) |
| `com.jkrumm.homebridge` | home | KeepAlive — Homebridge for Apple Home, installed by `make homebridge` in the home repo |
| `com.jkrumm.factory-door` | software-factory | KeepAlive (:8796, loopback, tailscale serve in front) — the alert door, same release dir as the factory server; files Issues over the socket, holds no token of the factory |
| `com.jkrumm.startpage-paint` | basalt-ui-startpage | 04:40 daily — `jobrun` runs `scripts/paint-nightly.sh` of the live release (named by `~/.startpage/deployed-sha`), log `~/Library/Logs/startpage-paint.log`; registered in the repo's `mini-services.yaml` |
| `com.jkrumm.shutterflow-release-due` | shutterflow | hourly — `jobrun` runs `make release-on-ship` in the shutterflow checkout: starts the daily release that waited for its day (`make release-job-setup`); registered in the repo's `mini-services.yaml` |
| `com.jkrumm.software-factory-drill` | software-factory | Sunday 04:30 — `make drill`, which kills and rolls back the live factory server (`software-factory/docs/operations.md` §The weekly drill) |
| `com.jkrumm.vps-pg-backup` | vps | 03:15 daily — mini Postgres to the HomeLab, ends with a restore drill (`vps/docs/mini-postgres.md`) |
| `com.jkrumm.vps-factory-dump` | vps | 07:15, 11:15, 15:15, 19:15, 23:15 (4 h by day) — `jobrun` runs `vps/scripts/backup-factory-schema.sh`, the factory schema to the HomeLab; log `~/Library/Logs/vps-factory-dump.log` |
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
| `com.jkrumm.orb.build` | weatherorb | stopped on purpose since 2026-12-31 (disabled with launchctl, `.retired` marker): was RunAtLoad, restarted on failure — `orb daemon run build` from `~/orb/current`, data on `/Volumes/orb-data` |
| `com.jkrumm.orb.serve` | weatherorb | stopped on purpose since 2026-12-31 (disabled with launchctl, `.retired` marker): was KeepAlive, RunAtLoad — `orb serve` from `~/orb/current` |
| `com.jkrumm.vps-gh-actions-telemetry` | vps | 60s — `jobrun` runs `scripts/gh-actions-telemetry.py` under `secrets-run`, log `~/Library/Logs/vps-gh-actions-telemetry.log` |
| `com.jkrumm.finances-etf` | argo | Sunday 06:30 — `jobrun` runs `bin/fin.ts etf sync --json` from the release dir `~/.finances/current/apps/finances`, log `~/Library/Logs/finances-etf.log` |
| `com.jkrumm.paper-inbox` | argo | 300s — `jobrun` runs `scripts/inbox-job.sh` of `apps/paper` from the live Argo release, log `~/Library/Logs/paper-inbox.log` |
| `com.jkrumm.finances-freshness` | argo | 07:30 daily — `jobrun` (`--timeout 900`) runs `scripts/freshness-job.sh` from the release dir `~/.finances/current/apps/finances`, log `~/Library/Logs/finances-freshness.log` |
| `com.jkrumm.paper-inbox-eval` | argo | Monday 06:15 weekly — `jobrun` (`--every 604800 --timeout 900`) runs `scripts/inbox-eval-job.sh` of `apps/paper` from the live Argo release, log `~/Library/Logs/paper-inbox-eval.log` |

Two of the four IU jobs (`epos-token`, `conduktor-token`) and `com.iu.athena-sprint-ensure` log to `/tmp` — a known
gap owned by the IuRoot repos, not fixed here: macOS sweeps `/tmp` files untouched for three days, and launchd
opens stdio once at spawn, so a swept log leaves the job writing into an unlinked inode. `vpn-watcher` logs under
the repo's own `vpn/state/`.

`com.1password.1password-launcher` is a vendor LaunchAgent, not owned by any repo above. `architecture-check.sh`
also scans `/Library/LaunchAgents`, so a stray there fails the assertion.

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
`com.jkrumm.runner-mode` (KeepAlive, 10 s tick: keeps the MacBook awake and offers factory step slots at home, on mains or above a battery floor, or when switched on, and posts its state to host-agent every 30 s; `docs/macbook.md` §Runner mode) ·
`com.jkrumm.opbackup` (hourly guard; runs through `~/.local/libexec/herdr-core-launcher`, the Full Disk Access umbrella for `op`) ·
`com.jkrumm.smb-keepalive` (60 s +
network change, `jobrun`, remounts a stale HomeLab Samba share) · `com.jkrumm.tailnet-sshd`
(KeepAlive, :2222 door) · `sh.brew.colima` (the always-on Docker VM, `colima/AGENTS.md`) · `sh.brew.sleepwatcher` ·
`cc.chlc.batt` (root daemon, the
charge limiter). The machine is MDM-managed — Jamf, Okta, Adobe and the cancom
hardening daemons are corporate, not mapped; `architecture-check.sh` asserts only
the `com.jkrumm.` / `sh.brew.` / `homebrew.mxcl.` / `cc.chlc.` prefixes there.
Rationale for every one of these: `docs/macbook.md`.

## Service registry and tiers

`config/mini/services.yaml` lists every launchd job, container, VM and dev-server door on the mini with its owner repo,
tier, memory budget and start/stop verbs; a repo adds its own in a `mini-services.yaml` at its root. The mini has two
VMs: Colima's `default`, and the VPN's Apple `container` micro-VM, run by `com.iu.prometheus-vpn-watcher`. `make mini-ps` shows
tier, state and footprint against budget, plus drift (an unregistered loaded job, a program inside a worktree). Format,
verbs and grading: [`mini-registry.md`](mini-registry.md). A third kind of VM is no service and runs on both Macs: the
throwaway macOS guest of one GUI check, `mac-guest` ([`mac-guest.md`](mac-guest.md)).

| Tier | Rule | Members |
|-|-|-|
| `core` | always on | herdr-core, the factory, agent-workflows, Postgres, Caddy, hermes, the home jobs, iris, argo, finances, modelpick, linewatch, rb, the schedules |
| `on-demand` | starts on the first request, stops after an idle window | dev servers behind `.test` doors, `shared-chrome`; `research-chrome` has the tier but always runs |
| `manual` | started and stopped as a profile | `work` (student-enrolment containers), `dev-db` (mariadb, redis, clickstack) |

`com.jkrumm.mini-apps-idle` stops idle on-demand dev servers (`docs/mini-registry.md`). `make doctor` and the
heartbeat component `check_registry` fail on a loaded job the registry does not know.

## Doors (inbound)

Every dev app's own `<name>.test` / `<name>.mini.jkrumm.com` door (
argo, weatherorb, rollhook, …) is one row in `config/Caddyfile`, the single
registry — not repeated here. This table is everything else: the fixed,
non-Caddy doors.

The agent-workflows audio process (`:7792`) has a Caddy door too, `audio.test` and its tailnet twin, so Mac clients (MacWhisper) reach the OpenAI-compatible STT/TTS endpoint over the tailnet with their per-caller bearer token. It forwards only `/v1/audio/*` and `/audio/*`; everything else on that port (`/health`, `/api/*`) is a 404 at Caddy. The generator carries the restriction into the tailnet door (`scripts/lib/caddy-registry.py` → `scripts/caddy-tailnet.sh`).

The agent-workflows host (`:7791`) has the same kind of door for the image studio, `agw-image.test` and its tailnet twin: it forwards only `/door/image/*` (generate, edit, enhance) and `/door/youtube/*` (the video summaries of a browser extension) with a per-caller bearer token; `/health`, `/workflows/*` and every other path on that port are a 404 at Caddy.

| Door | Terminates at | Scope |
|-|-|-|
| `*.test` HTTPS | mini Caddy (`bind 127.0.0.1`) | local machine only |
| `https://<app>.mini.jkrumm.com` | mini Caddy wildcard block | tailnet, ACL `tag:devhost → tag:mac/tag:phone/tag:tablet` on 443 |
| `https://argo.jkrumm.com` | mini Caddy extra FQDN door (machine-local `~/.config/caddy-tailnet.hosts`, `docs/remote-dev.md`) → 127.0.0.1:7737 | tailnet, DNS-only A record → the mini's tailnet IP; `tag:mac/tag:phone/tag:tablet` on 443; the homelab and VPS get 403 from the source guard |
| `https://mail.jkrumm.com` | mini Caddy extra FQDN door (`~/.config/caddy-tailnet.hosts`) → 127.0.0.1:7742 | tailnet; `tag:mac/tag:phone/tag:tablet` on 443; the homelab and VPS get 403 from the source guard; 502 until the mail core is deployed. Its DNS-only A record still points at the VPS container's door (email-gateway's `/app`, `/api`, `/mcp`, `MAIL_HOST` gate): row mail-core repoints it to the mini's tailnet IP at the cutover; until then the mini's door answers at `mail.mini.jkrumm.com` |
| `:7730` (`rb`) | `tailscale serve` → 127.0.0.1:4050 | tailnet only |
| `:8082` (weatherorb public app) | `tailscale serve` → 127.0.0.1:8082 | tailnet, ACL `tag:vps → tag:devhost` on `tcp:8082` |
| `:8796` (factory door) | `tailscale serve` → 127.0.0.1:8796 | tailnet, ACL `tag:homelab`, `tag:vps` → `tag:devhost` on `tcp:8796`; POST only, a bearer token per source |
| `:8797` (mail core) | `tailscale serve` → 127.0.0.1:7742 | tailnet, ACL `tag:vps → tag:devhost` on `tcp:8797`; a bearer per caller |
| `:8795` (Kuma door) | `tailscale serve` → 127.0.0.1:8795 | tailnet, ACL `tag:homelab → tag:devhost` on `tcp:8795`; GET `/h/<name>` only, registry-mapped health URLs |
| `tcp:22` → mini | OpenSSH, key-only | tailnet `tag:mac → tag:mac`, and `tag:phone → tag:devhost` (Herdr on the phone) |
| `tcp:5900` → mini | macOS Screen Sharing (VNC) | tailnet `tag:mac → tag:mac`, MacBook → mini only |
| `tcp:8642` → mini | Hermes's OpenAI-compatible API (iris is its consumer; Argo's chat route was removed 2026-10-30 with its `tag:vps → tag:mac` grant) | no tailnet grant: it binds the mini's tailnet IP, bearer-gated, and its only consumer (iris) runs on the mini |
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
`GET /health` (`docs/ops-signals.md` §The one auto-heal). Kuma alerts go to the factory door (the watchers in `homelab/uptime-kuma/monitors.yaml` also page ntfy topic `alerts`); job failures are factory signals.

| Watcher | Mechanism | Watches | Alerts to | Who acts | Owner repo | Verdict |
|-|-|-|-|-|-|-|
| `com.jkrumm.devhost-health` liveness (`MacMini Dev Host - Push`) | push, **first** act of the run | the dead-machine checks only: tailnet Running, sshd listening, herdr-core socket answering (~15 s). Slow or hung components, swap pressure and a spent budget are WARN text, never DOWN | Kuma → factory door and ntfy (watcher) | the owner: the mini is unreachable or its core is dead | dotfiles | kept |
| `com.jkrumm.devhost-health` detail (`MacMini Dev Host Detail - Push`, opt-in URL file) | push, second | the 23 components (services, disk, memory, auth, jobs WARN, the service registry, quota, ...) | Kuma → the factory door, not the owner | a lead, through the door | dotfiles | kept; bounded (`jobrun --timeout 270`, per-component timeouts, 200 s budget) |
| Heartbeat side monitors: `MacMini Secret Seed - Push`, factory monitor | push (same scheduler, own monitors, pushed before the composite) | secrets-cache freshness, the factory's `GET /health` relay (tick and queue movement) | Kuma → factory door; the factory monitor also ntfy | the owner | dotfiles / software-factory (the `/health` source) | kept |
| `MacMini Drift - Push` | push | pins, brew-upgrade recency, pending macOS update, the Herdr core | Kuma → factory door (2-day interval) | the owner applies by hand (`make brew-upgrade`, `make mini-macos-update`); `make herdr-core-update` in a quiet window (an agent may run it) | dotfiles | merged into the heartbeat as a daily bounded side job |
| Kuma door monitors (`Local / Mac mini door`) | pull (Kuma through `:8795`) | mini service health: agent-workflows host, audio and gateway, brain-web, walkingpad, argo, ... from `kuma-door/registry.json` | Kuma → factory door | the owner | dotfiles (door, registry) / homelab (monitors) | kept; replaces the heartbeat's four duplicated service probes (agw host/audio, brain-web, walkingpad); the audio-vs-host version-mismatch comparison was dropped with them on purpose (the door proves liveness only; agent-workflows' own `make verify` covers release parity) |
| Host agent (`com.jkrumm.host-agent`) | push (OTLP/HTTP, outbound) | mini CPU, memory, load, paging, network, disk, filesystem, process counts; power, SoC and GPU temperature, thermal state, memory pressure, GPU and core usage (from mactop) | ClickStack on the VPS (dashboards and the "host silent" alert live in the vps repo) | the vps lead, through the factory door | dotfiles (agent), vps (registry, alerts) | runs beside the heartbeat |
| `jobrun` + `jobs-grade` | in-process record, then grading; each run also a span and metrics to ClickStack (`docs/background-jobs.md` §Telemetry) | every `jobrun` job: failure, absence, flapping, unloaded | a factory signal on the job's owner repo after 2 consecutive not-ok grades (once a day per job at most); ntfy topic `alerts` at priority 3 only when `factory` is unreachable; a WARN in the detail message; MacBook: a native notification on wake | a lead fixes it; nothing auto-heals | dotfiles | kept; the only grader |
| `com.jkrumm.jobrun-canary` | in-process probe | the job, then signal chain, end to end | jobs-grade, so a signal on dotfiles | a lead | dotfiles | kept |
| `make doctor` | on demand, and daily on the mini (`com.jkrumm.doctor`) | LaunchAgents, architecture map, service registry, brew, drift (no push), remote path | the terminal; the daily run files one factory signal per FAIL, never a page | whoever runs it; for a signal, a lead on the owner repo | dotfiles | kept; read-only (the daily run wraps it) |
| `com.jkrumm.factory-door` | alert door (inbound, `:8796`) | receives alerts from outside | files a factory Issue over the socket | the factory's lead is the Issue consumer; ops-signals.md does not cover it, so the exact flow is unspecified here | software-factory | kept |
| `brain-sync`, `brain-backup` own pushes (`Brain Sync - Push`, `Brain Backup - Push`) | push (dead-man) | vault reconcile, nightly vault backup | Kuma → factory door | the owner (backup failures are tickets, not pages) | dotfiles | kept; both jobs now under a `jobrun` deadline |
| `1Password Backup - Push` (opbackup, MacBook) | push | the weekly backup left the box | Kuma → factory door | the owner | dotfiles | kept |
| `com.jkrumm.hermes-liveness`, `Hermes Backup - Push` | push | Hermes gateway (and the inference gateway door token), the 03:00 backup | Kuma → factory door | the owner | hermes-agent | kept; see Open below |
| `com.jkrumm.linewatch-watchdog`, `com.jkrumm.linewatch-heartbeat` | push (`Home Line - Push`, `Home Line - Watchdog` latch) | the home internet line, the collector | Kuma → factory door and ntfy (watchers) | the owner | linewatch | kept; see Open below |
| `com.iu.prometheus-vpn-watcher` | in-process self-heal ladder (IuRoot, read-only mention) | the VPN | a desktop notification per the retired warden-era background-jobs note (git history) | unspecified | IuRoot | not reviewed here |

**`fseventsd` leak:** `com.jkrumm.fseventsd-watch` restarts the daemon (row above). By hand it is `sudo killall fseventsd`; `launchctl kickstart -k system/com.apple.fseventsd` is refused by SIP.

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

The mini and the MacBook report host metrics to the estate's ClickStack through `com.jkrumm.host-agent` (`docs/host-agent.md`). The mini's disk, memory and host-silent alerts are ClickStack's (`docs/host-agent.md` §Alerts).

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
| `WeatherOrb Watchdog - Push`, `WeatherOrb Watchdog Degraded - Push` | weatherorb V1 watchdog | paused (`active: false`) while V1 is frozen |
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
