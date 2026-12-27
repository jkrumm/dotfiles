# host-agent

One small OpenTelemetry Collector per machine sends host metrics to the estate's ClickStack (the VPS) and gives every app on
the machine a loopback OTLP endpoint. It runs on the Mac mini (`host.name=mini`) and on the MacBook (`host.name=macbook`):
`make setup` calls `make agent-setup` on both, and the MacBook's `ssh iumac dotfiles-sync` rebuilds and reloads it (`make agent-reload`, no 1Password). It is the Mac half of vps Issue 2055 (`vps/agent/`, the same ocb manifest). Beszel was retired from the mini on 2026-11-19 (Issue 2101), once
the ClickStack alerts below covered the mini; the heartbeat keeps running beside it.

| | |
|-|-|
| LaunchAgent | `com.jkrumm.host-agent`, KeepAlive, `ThrottleInterval` 10 s |
| Files | `agent/` (`manifest.yaml`, `config.yaml`, `config.mini.yaml`, `host-agent-wrapper.sh`, the plist templates), `scripts/host-agent-install.sh` |
| Binary | `~/.local/bin/host-agent`, built here, pinned by `HOST_AGENT_VERSION` and `OCB_VERSION` in the Makefile |
| Receiver | OTLP on **127.0.0.1:4416** (gRPC) and **127.0.0.1:4417** (HTTP), registered as `ports` in `config/mini/services.yaml`; the on-demand dev ClickStack publishes 4318 and 4319 |
| Exporter | `otlp_http` to the authed ClickStack endpoint (`op://mini/agent-workflows/OTEL_EXPORTER_OTLP_ENDPOINT`, key `op://vps/argo/HYPERDX_API_KEY_PROD` as the `authorization` header), `sending_queue` on disk under `~/.local/state/host-agent/queue`, retries never give up (every 5xx but 501 counts as retryable, see the patch below) |
| Logs | `~/Library/Logs/host-agent.{log,err}` (rotated by `log-rotate`, which derives its list from our plists) |
| Verbs | `make agent-setup` (read the two refs on the MacBook, then `agent-reload`, then the status) · `make agent-reload` (build if the pin or manifest changed, render, restart if a config or the env file changed; on a MacBook with no env file it does nothing) · `make agent-status` (the doctor's host-agent section) · `make agent-uninstall` |

## What it does

- **Host metrics.** Every 30 s: `cpu` (`system.cpu.utilization`; the raw time series is off), `memory` (with utilization), `load`, `paging`
  (with utilization), `network` (`en*` only). Every 60 s: `disk` (`disk*` devices), `filesystem` (with utilization),
  `system` (uptime). Resource: `host.name`, `deployment.environment.name=prod`, `service.name=host-agent`, `service.namespace=infra`, `service.version` (the collector release, equal to the `HOST_AGENT_VERSION` pin; bump both together).
- **Filesystems.** `df` on the mini shows eleven mounts. Only two are real: `/System/Volumes/Data` (the user data volume; `/` is the sealed
  system volume and always the same) and the external volume under `/Volumes/`. Left out: the sealed system volume, VM, Preboot, Update,
  xarts, iSCPreboot and Hardware, two CoreSimulator images, and the two `smbfs` HomeLab shares (an unreachable share would stall the scrape).
  The rule is a mount-point include (`^/System/Volumes/Data$`, `^/Volumes/[^/]+$`) plus `apfs` and `hfs`.
- **Not scraped on purpose.** `system.network.connections` (one `lsof` run per scrape), `system.processes.*` (the `processes` scraper runs one `ps` per process on every scrape on macOS), the per-process scraper (one series per process),
  `icmp_check` (linewatch probes the line and exports through this agent), Docker (the mini's services are launchd-native), `host_metrics`
  temperature (Linux only; the Macs' comes from mactop, below).
- **OTLP in.** An app sends traces, metrics and logs to `127.0.0.1:4417` with no key. The agent adds `host.name`, adds
  `deployment.environment.name` when the app set none, and leaves the app's own `service.name` alone. Only the agent holds the key. Each app
  moves to it in its own later change: linewatch, `basalt-reference` (its plist sets `OTEL_EXPORTER_OTLP_ENDPOINT`) and mail-core (its env file does) have.
- **Secrets.** The wrapper reads the endpoint and key through `secrets-run` at start: nothing on disk, nothing in the plist. The MacBook's
  backend is `op`, which a LaunchAgent cannot answer (the first install needs the owner at Touch ID), so `make agent-setup` there reads the two refs once into
  `~/.config/host-agent/agent.env` (mode 600, refused otherwise, rewritten on every run so a rotated key is picked up); the wrapper reads it as `KEY=value`
  data, never sources it, so a value is written bare, without quotes.
- **Run from the main checkout.** The plist points at `agent/` in the checkout that ran `make agent-setup`; the doctor fails a program inside
  `/.claude/worktrees/`.

## mactop: power, temperature, thermal state, memory pressure and swap (both Macs)

`host_metrics` knows nothing of Apple Silicon's power rails, SoC temperatures, thermal state or memory pressure, reads no swap on macOS (below), and "memory used 75 %" says
little on a Mac: pressure and swap say whether it is short. [mactop](https://github.com/metaspartan/mactop) (brew, v2.1.7) reads them without sudo
(IOReport, SMC, `NSProcessInfo`, `kern.memorystatus_vm_pressure_level`), so it follows new chips and we carry no IOReport code.

**Does it serve Prometheus without a terminal? Yes, with `--headless`.** Tried on the mini 2026-12-17: `mactop -p 127.0.0.1:9101` alone exits with
`failed to initialize gotui: open /dev/tty: device not configured`; `mactop -p 127.0.0.1:9101 --headless --format json --interval 10000 --count 0`
runs from a plain process with stdin on `/dev/null` and serves about 190 series on `/metrics`. The JSON samples it prints in that mode go to `/dev/null`
(the plist's `StandardOutPath`). So the collector scrapes it; no `jobrun` script is needed.

| | |
|-|-|
| LaunchAgent | `com.jkrumm.mactop` (`agent/com.jkrumm.mactop.plist.template`), KeepAlive, `ThrottleInterval` 10 s, log `~/Library/Logs/mactop.err`; loaded by `make agent-setup` on both Macs |
| Endpoint | `127.0.0.1:9101`, registered as `ports` in `config/mini/services.yaml`; sampling interval 10 s |
| Scrape | `prometheus/mactop` in `agent/config.mini.yaml`, every 30 s; the wrapper merges that file over `config.yaml` on both Macs (the file name is from when only the mini ran it) |
| Series kept | sixteen series from the nine metrics below (power has four components, `mactop_memory_gb` five types); `metric_relabel_configs` drops the rest (per-core usage, about 170 SMC sensors, DRAM bandwidth, Thunderbolt, fans, the other power components), and a `filter` processor drops the receiver's own `up` and `scrape_*` series, which relabeling cannot reach |
| Resource | `host.name` (`mini` or `macbook`), `service.name=host-agent`, `service.namespace=infra`, `deployment.environment.name=prod` like the other host metrics; the scrape's `service.instance.id`, `server.*` and `url.scheme` are deleted |

| Metric | Unit and values | Attribute |
|-|-|-|
| `mactop_power_watts` | watts | `component`: `total` (the whole machine), `system` (what remains beside the processor and memory: processor + memory + system = total), `cpu`, `gpu` |
| `mactop_soc_temp_celsius` | degrees Celsius, SoC (CPU) | |
| `mactop_gpu_temp_celsius` | degrees Celsius, GPU | |
| `mactop_thermal_state` | 0 nominal, 1 fair, 2 serious, 3 critical (`NSProcessInfo.thermalState`) | |
| `mactop_memory_pressure_level` | 1 normal, 2 warning, 4 critical (`kern.memorystatus_vm_pressure_level`) | |
| `mactop_gpu_usage_percent` | percent, 0 to 100 | |
| `mactop_ecore_usage_percent` | percent, 0 to 100, efficiency cores | |
| `mactop_pcore_usage_percent` | percent, 0 to 100, performance cores | |
| `mactop_memory_gb` | GiB (2.387 against `sysctl vm.swapusage` 2444.38M used, 2026-12-17): swap is `swap_used` and `swap_total`; RAM is `total`, `used`, `compressed` | `type` |

**Swap on macOS comes from `mactop_memory_gb`, not from `host_metrics`.** The `paging` scraper's non-Linux path reads `mem.VirtualMemory()`, whose swap fields macOS leaves at 0 (upstream `pagefile_others.go`, v0.165.0): on the mini `system.paging.usage` is 0 for `used`, `free` and `cached`, and `system.paging.utilization` is NaN (0/0) while `sysctl vm.swapusage` reads 3.8 GiB used (2026-12-17). So a mini or MacBook has no usable `system.paging.*` utilization or usage; read the mini's swap as `mactop_memory_gb{type="swap_used"}` over `{type="swap_total"}` (the swap file's current size, which macOS grows and shrinks) or over `{type="total"}` (RAM). The MacBook runs mactop too (its swap series read the same way). `system.paging.operations` and page faults come from `mem.SwapMemory()` and are unaffected.

The names arrive as mactop writes them: the receiver adds no unit and no suffix. Two traps. The first sample after mactop (re)starts is 0 for every
series until its first interval ends (10 s), so a restart leaves one row of zeros; read a level, not a single point. And the mini under load reads
SoC temperatures near 90 °C and pressure level 2 for long stretches (2026-12-17, a build running): compare with `mactop_power_watts` before a threshold.

**Cost.** mactop: 18 MiB footprint, about 1 % of one core. The collector links `prometheusreceiver` and `filterprocessor`: the binary grows from 45 to 118 MB
and a 100 s run with the scrape held 59 MiB (the earlier 28 to 30 MiB had none); the registry budget is 90 MiB, `memory_limiter` stays at 96 MiB. The MacBook
builds the same manifest. The doctor's host-agent section checks mactop's endpoint and the scrape log on both.

## Retry patch

The stock `otlphttp` exporter retries only 429, 502, 503 and 504; every other status is a permanent error that drops the batch, and no config
option changes that. A Cloudflare 530 from the tunnel (2026-11-18 04:00Z, 91 and 32 items) was dropped that way and left a gap in ClickStack.
`scripts/host-agent-install.sh` therefore builds with a copy of the pinned exporter module in which `isRetryableStatusCode` also accepts 500 to
599 except 501 (a `replaces` entry appended to the manifest at build time; the tracked manifest is unchanged). The build fails loudly if the
function changed upstream. The `retry-5xx` marker is part of the build stamp. Verified 2026-11-18 against a local server answering 530 twice, then
200: three requests, no drop. `vps/agent` builds the same exporter and carries the same gap (signal filed).

## Update

Change the version in `agent/manifest.yaml` (every module) **and** `vps/agent/manifest.yaml` (this one is a copy), then `HOST_AGENT_VERSION` and
`OCB_VERSION` in the Makefile, then `make agent-setup` on the mini (the MacBook follows on its next `dotfiles-sync`): the stamp (version, ocb release, manifest sha) differs, so it builds, installs
atomically and restarts the loaded agent. A build needs Go (`brew install go`) and the network.

## Verified 2026-11-17

| Check | Result |
|-|-|
| `system.cpu.utilization`, `system.memory.utilization`, `system.filesystem.utilization`, `system.network.io` with `host.name=mini` on prod ClickStack | present |
| Egress blocked 10 min (21:39:04 to 21:49:39 UTC, `HTTPS_PROXY` pointed at a closed port for the agent), then restored | every 30 s sample of the window arrived with its original timestamp |
| A span POSTed to `127.0.0.1:4417` with no key | in ClickStack with `host.name=mini`, `deployment.environment.name=prod` |
| `make agent-status` / `make doctor` | host-agent section green; during the blackout the export check warned |

## Footprint

Measured on the mini, 2026-11-17, agent 0.165.0, after one hour of continuous running (21:49:39 to 22:49:39 UTC; sampled every 2 min):

| | |
|-|-|
| Binary | 45 MB (`~/.local/bin/host-agent`) |
| Physical footprint (`top` mem, what `make mini-ps` budgets) | 28 to 30 MiB, flat over the hour |
| RSS (`ps`) | 59 MiB after the start (queue replay and first batches), settling to 44 to 46 MiB |
| CPU | 87.9 s of CPU time in 3600 s: 2.4 % of one core on average, constant (not just at start) |
| Rows to ClickStack | about 350,000 a day: roughly 91 series every 30 s and 61 every 60 s, derived from the series counts ClickStack reports per metric (it has no row-count query for metrics), network being 60 of the 91 |
| Queue on disk | 1.6 MiB after the 10-minute blackout |

These numbers are the 2026-11-17 measurement, before the mactop scrape; the registry budget is now 90 MiB (§mactop Cost). The rule is 1.5 times the footprint (`rules/run-on-mini.md`); `memory_limiter` caps the process at 96 MiB. The 2.4 %
CPU is not split by component; the network scraper runs `netstat` on every tick, which is the first suspect. If the mini's CPU matters, the
first lever is the fast interval (30 s to 60 s should about halve it, unmeasured).

## Alerts (Beszel retired 2026-11-19)

Alerts for the mini, all in ClickStack (vps registry; state OK on 2026-11-19, the disk line at 93 % then and 90 % since 2026-12-25):

| Alert | Covers |
|-|-|
| `Infra mini filesystem >= 90% (30m)` | disk (`system.filesystem.utilization`, `/System/Volumes/Data`) |
| `Infra memory >= 90% (15m)` | memory (host-wide tile) |
| `Infra load5 per core >= 8 (30m)` | load |
| `mini host silent < 1 sample (10m)` | the agent stopped reporting (status) |

The former Beszel rules, kept as a record of what each one mapped to:

| Former Beszel alert / heartbeat check | ClickStack metric that now carries it | Not covered |
|-|-|-|
| Beszel status (agent connection down) | `system.cpu.utilization` etc. stop arriving: the `mini host silent` alert (above) | none |
| Beszel memory | `system.memory.utilization` (`state` attribute) | Beszel's number counts cache differently from the OS-level state split; compare before moving the threshold |
| Beszel disk above 90 % | `system.filesystem.utilization` for `/System/Volumes/Data`, alert `Infra mini filesystem >= 90 %` (above), 30 minutes | the threshold matches (90 %) since 2026-12-25; the 93 % line is the heartbeat's `check_disk` below |
| Beszel CPU 80 % for 10 min | `system.cpu.utilization` | no ClickStack CPU alert exists: this rule is gone with Beszel until one is added |
| Beszel load average 10 | `system.cpu.load_average.{1m,5m,15m}`, alert `Infra load5 per core >= 8` (above) | the alert is per core; Beszel's 10 was absolute |
| `check_disk` (93 % used, 20 GiB free) | `system.filesystem.utilization` and `system.filesystem.usage` | `check_disk` reads `df` of `$HOME`, same volume; the free-GiB floor is `usage` with `state=free`, a threshold to write in vps |
| `check_memory`: kernel memory pressure level (normal, warn, critical) | `mactop_memory_pressure_level` (1, 2, 4; §mactop) | the heartbeat still grades it and is the dead-man signal; no ClickStack alert reads the series yet |
| `check_memory`: swap in use as a share of RAM | `mactop_memory_gb{type="swap_used"}` divided by `{type="total"}` (RAM; §mactop: `system.paging.usage` is 0 on macOS) | `system.paging.utilization` is the share of the swap file's *current* size, which macOS grows and shrinks: the heartbeat deliberately judges against RAM, so a ClickStack alert must too |
| `check_swapouts`: swapout rate per 300 s | **not carried**: `system.paging.operations` (`direction=page_out`) counts every page-out, file-backed ones included, not the swapfile swapouts the heartbeat reads from `sysctl vm.swapusage`/`vm_stat` | the rate that paged on 2026-09-27 stays in the heartbeat |
| `check_external_volume`, `check_ext_mirror` | `system.filesystem.*` for the `/Volumes/<name>` mount (present only while mounted) | the lock, mirror freshness and the 36 h rule stay in the heartbeat |
| Beszel network | `system.network.io`, `.errors`, `.dropped` (`en*`) | tunnel interfaces (Tailscale, VPN) are not scraped |
| Beszel temperature | `mactop_soc_temp_celsius`, `mactop_gpu_temp_celsius`, `mactop_thermal_state` (§mactop) | not a Beszel alert either (`watchdog` thermal, homelab); no ClickStack alert reads them yet |

The heartbeat is not replaced: it grades services, accounts, jobs and the registry, which no host metric carries, and it is the dead-man
signal when the network is gone (the agent only reports over the network).
