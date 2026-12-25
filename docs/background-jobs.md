---
description: How background jobs on both Macs are recorded and graded - the four-level maturity ladder, the `jobrun` run record and `jobs-grade` pattern, the canary, and the MacBook jobs. Signal flow and alert paths are in ops-signals.md. The per-job inventory, defects and migration order of the retired remediation loop are in git history (the warden-era background-jobs note).
---

# Background jobs — maturity ladder, `jobrun`, grading

Where a job or service on the mini runs, what it declares and what never runs there: `rules/run-on-mini.md`; adding one: skill `mini-service`.

> - **launchd stays the scheduler on both Macs.** Built-in no-overlap, catch-up on wake for calendar
>   jobs, KeepAlive restarts. A shared daemon would add a single point of failure and fix nothing.
> - **`jobrun` writes the run record; `jobs-grade` grades it.** A failure past the job's own
>   self-heal reaches a lead as a factory signal on the owner repo (`jobs-grade --report`; ntfy only if the factory is unreachable, `ops-signals.md`). Nothing auto-heals: the
>   autonomous remediation loop was switched off 2026-10-27.
> - **One exception to "no daemon":** the MacBook's van-sampler needs a signed Swift executable as
>   its launchd program, for the Bluetooth TCC grant (the retired ops-signals design §7, in git history).

The per-job inventory for the mini (dotfiles and other SourceRoot repos), the IuRoot jobs, the defects
list and the migration order were written against the retired remediation loop (switched off
2026-10-27) and are in git history (the warden-era background-jobs note, snapshot of
2026-10-17; levels there assume a remediator).

## Maturity ladder

| Level | Name | Means | Detector |
|-|-|-|-|
| **0** | unobserved | Runs; a failure exists only in a log nobody reads, or in `/tmp` | — |
| **1** | recorded | Each run leaves a structured record: `jobrun` state file, or the job's own state/`/health` | the job |
| **2** | dead-man covered | Something *independent* grades failure **and** absence with period + grace | `jobs-grade`, Kuma push, weatherorb watchdog `overdue_after` |
| **3** | self-healing | Retries with backoff and a deadline, a lock where needed, and escalates its own ladder before giving up | the job (netgear-watchdog, linewatch watchdog, agw runs resumed from the journal, DBOS) |

Levels are cumulative: a job at 3 must also be at 2. Self-healing that nobody can see failing is
still a 1. The target is the *right* level, not the highest. The detectors stop at 2 or 3 on
purpose: the heartbeat and Kuma pushers must stay dumb. (The retired inventory, in git history, also uses a level 4,
"remediated", which existed only under the retired loop.)

### MacBook

| Job | Today | Target | Note |
|-|-|-|-|
| netgear-watchdog (`com.jkrumm.netgear-watchdog`, launchd 60 s, `jobrun`) | **DOWN on the MacBook, level 0** (Tinycast no longer hosts it and the launchd install is still pending: ask `20261016T190047-10176`, the `macbook-installs` herdr agent; the level-2 version is written and pushed on `wave/netgear-launchd`) | 3 | The self-heal ladder is unchanged and now runs outside Tinycast (no kill, no pause, ticks with a view open). The view reads `~/.local/state/netgear-watchdog/state.json`. Live proof pending the MacBook install |
| van-sampler (`com.jkrumm.van-sampler`, launchd 15 min, `jobrun`, signed `van-ble --supervise`) | **not live** (still the Tinycast command, level 1; the level-2 version is on `wave/van-sampler`, gated on the Bluetooth TCC spike, a pending owner ask on the MacBook) | 3 | Leaves Tinycast (which ran it only with no view open). The Tinycast `van-sampler` command and its LocalStorage state are deleted on the branch; state is files in `~/.local/state/van-sampler/` that the Van Power view shares. Spike, evidence and the `.app` fallback: `tinycast-extensions/docs/van-sampler-tcc.md`. Becomes level 2 only when the spike passes and the install is verified |
| `opbackup` | 2 | 2 | Kuma weekly (data leaves the box) |
| smb-keepalive (`com.jkrumm.smb-keepalive`, launchd 60 s + network change, `jobrun`) | 2 | 2 | Born on `jobrun` (2026-10-19): remounts a stale HomeLab Samba share; exits non-zero only on a failed (re)mount or a missing secret, unreachable is normal (logs "skipped", exit 0). Runs on both Macs (the mini since 2026-11-14: `~/HomeLab/<share>`, password from the secrets cache, `docs/macbook.md` §HomeLab Samba). Graded on wake on the MacBook, by the heartbeat and `make doctor` on the mini |
| `brain-sync`, `batt-reset`, `appearance-sync`, `db-tunnel`, `tailnet-sshd` | 0–1 | 2 | Graded on wake, local notification |

Job state dir, grading and the heartbeat `jobs` component: see Pattern below.

**Open owner actions (MacBook installs, not closed by any wave):**
- netgear-watchdog launchd install: ask `20261016T190047-10176` (the `macbook-installs` agent). Until it lands the watchdog does not run.
- van-sampler install, gated on the Bluetooth TCC spike (`make van-sampler-spike`): ask `20261016T193742-5588`.

## Pattern

| Piece | Spec |
|-|-|
| `jobrun` (**built**, Wave 4) | `jobrun <label> --owner <repo> [--every <s>] [--timeout <s>] [--lock <name>] [--kuma <op-ref>] -- <cmd>`. Lives in dotfiles `scripts/jobrun.ts` (bun/TS, owner decision 6) → `~/.local/bin/jobrun`, tested with `bun test` in `make check`. It writes `~/.local/state/jobs/<label>.json` atomically: `run_id`, `started`, `finished`, `rc`, `duration_ms`, `every`, `owner`, `last_ok`, `consecutive_fail`, `fails_24h`, `tail` (40 lines), plus `owner_sha` (owner repo HEAD), `runs` (last 5) and `fail_times` (24 h, what `fails_24h` counts). A held `--lock` skips the run (rc 0, no state write, so absence grading catches a lock that never frees); a missed deadline is rc 124. Each recorded run is also sent as telemetry (§Telemetry). `--kuma` only for the `ops-signals.md` §2 backstop jobs |
| `jobs-grade` (**built**: heartbeat `jobs` WARN component + `make doctor` table; `~/.wakeup` runs `--notify` on the MacBook) | `scripts/lib/jobs-grade.ts` reads the state dir plus `launchctl print` and outputs `ok`, `failing`, `stale`, `flapping`, `unloaded`, `retired`, `undelivered` or `overloaded` per job, as JSON. **The only grading logic.** A job stopped on purpose (an owner repo froze it) is retired by a marker in the state dir, `echo "<why>" > ~/.local/state/jobs/<label>.retired`: while the label is not loaded it grades `retired` (counts as ok, warns and files nothing); once it is loaded again it grades normally; delete the marker when the job returns. **A label launchd reports disabled (`launchctl print-disabled`) is not graded at all** and `--report` drops its stored counters. **A heartbeat job whose check ran but whose push could not be delivered exits 75** (`PUSH_UNDELIVERED_RC`, EX_TEMPFAIL; `jobrun --kuma` does the same): jobrun records the run without counting a failure (`jobrun --kuma` writes rc 75 into the state, `last_ok` follows the command), the grade is `undelivered` ("push target slow or down") and `--report` files ONE signal naming the target (Uptime Kuma) for every such job, once per episode (30 min without such a job ends it, and so does an undelivered run more than 30 min newer than the newest one seen, so one lost daily push never swallows a later outage; a job past its window grades `stale`, not `undelivered`), and only once its undelivered runs span 300 s (`PUSH_CONFIRM_MS`), or, for a job whose cadence exceeds 300 s, its one run: two grades over one minute's runs are a blip. **A timeout (rc 124) while the host is over 2 x cpus load or inside the 300 s boot grace** is recorded with `host_overloaded`, not counted as a failure, graded `overloaded` and reported as ONE message per overload episode. It turns `failing` once the last success is older than the window (two for a daily job) and the last 3 runs (daily: 2) all ended rc 124; two or more such rows in one grade file one group signal, not one each. An unresolvable push URL stays exit 1 (the job's own fault). The expected set is derived from the installed plists (`~/Library/LaunchAgents/*.plist`) whose ProgramArguments invoke `jobrun`: a declared label with no state file grades `unloaded` (not loaded) or `stale` (never recorded, once its first window since the plist mtime has passed), so a job that never ran is never invisible. Hermes cron jobs (`~/.hermes/cron/jobs.json`, env `JOBRUN_HERMES_CRON`) are translated into the same records by an adapter (`hermes-cron.<slug>`, owner `hermes-agent`, loaded = `ai.hermes.gateway` loaded; cadence from the cron expression, failure always graded; an unreadable registry or entry is a `failing` row). A state file with no plist, `every: null` and no cron entry is an **on-demand** job (a release hook starting `jobrun` detached): never `unloaded`, no staleness, graded on its last outcome only (`consecutive_fail > 0` = `failing` with the rc, else `ok`); a plist-declared label that is not loaded stays `unloaded`. Teardown targets `rm` the label's state file. It is called by the heartbeat (WARN lines; `--report` files a factory signal on the owner repo once a job is not ok for 2 consecutive grades, at most one per job per day; ntfy topic `alerts` at priority 3 is only the fallback when `factory` is unreachable), `make doctor` (table) and the MacBook's `~/.wakeup` (notify) |
| Labels and plists | `com.jkrumm.<repo>-<job>` for new jobs; no renames. The plist template lives in the owner repo, installed by its `make <x>-setup` |
| Logs | `~/Library/Logs/<label-suffix>.{log,err}`. `log-rotate.sh` derives its list from our plists' `Standard{Out,Error}Path`, so it is declared but never hand-kept |
| Map | `architecture-check.sh` also asserts map ⊆ live. Five stale weatherorb rows pass today |
| Deadline | Every dotfiles `jobrun` plist sets `--timeout`: a hung job otherwise makes launchd skip every later run silently. It is a hang guard of at least 600 s, never a time budget: a job with no `ProcessType` runs at priority 20 below the agents' 31 (`docs/mini-registry.md` §Process type), so under load a 3 s run passed a 30 s deadline and a 6 s run a 100 s one (2026-12-03). `scripts/jobrun.test.ts` holds the floor; the one exception is devhost-health (270, under its 300 s push interval). Other repos' pushers without one are listed in `docs/architecture.md` §Watchers |
| Step rc | A job with steps exits non-zero when any step fails. `jobrun` can't see inside a script that swallows errors; that bug belongs to the owner repo (hermes-backup, modelpick-refresh) |

## Telemetry

`jobrun` sends every recorded run to the host agent's loopback receiver (`127.0.0.1:4417`, no key, `docs/host-agent.md`),
which queues it on disk and forwards it to ClickStack. The state file keeps the last 5 runs; ClickStack keeps the history.
`jobs-grade` still grades from the state file alone.

| Signal | Name | Carries |
|-|-|-|
| Span, one per run | `job.<label>` | `job`, `job.owner`, `job.rc`, `job.timed_out`, `job.host_overloaded`; error for a failed run (the rule of `consecutive_fail`) and for every rc 124 |
| Counter, delta | `basalt.job.runs` | `job`, `outcome` `ok` or `error` as the span (rc 75 is `ok`: the check ran) |
| Histogram, delta, ms | `basalt.job.duration` | `job`; bounds as basalt-server's `jobLayer` |

Resource: `service.name=jobrun`, `service.namespace=dotfiles`, `service.version` (dotfiles HEAD),
`deployment.environment.name=prod`; the agent adds `host.name`. No command line and no output is sent. An interrupted
run and a run skipped on a held lock send nothing. Sending takes at most 1.5 s, never changes the exit code or the state
file, and a failure is one `jobrun: telemetry:` line. `JOBRUN_OTLP_ENDPOINT` overrides the endpoint; `off` disables it.

## Canary

`com.jkrumm.jobrun-canary` (300 s, `make jobrun-canary-setup`, converged by `make setup` on the dev host) runs
`scripts/jobrun-canary.ts`, which exits 1 unless `config/jobrun-canary.json` has `"healthy": true`. The committed
value is always `true`. It is the end-to-end probe for the job failure chain.

On failure it prints `canary unhealthy: config/jobrun-canary.json has healthy:false; the fix is to set healthy:true and
commit`, which lands in the run record's tail. To exercise the chain, set `"healthy": false` (locally uncommitted is
enough): the job grades `failing` after 3 runs, and two heartbeat ticks later `jobs-grade --report` files a signal on `dotfiles`
(ntfy topic `alerts`, priority 3, only if the factory is unreachable). Set it back to `true`; recovery sends nothing.
Never leave it committed `false`.

## Agent logs (moved from the root AGENTS.md)

**Agent logs live in `~/Library/Logs/<name>.{log,err}`, never `/tmp`.** macOS
deletes `/tmp` files untouched for 3+ days and launchd opens its stdio **once, at
spawn** — after a sweep a `KeepAlive` agent writes into an unlinked inode and
nothing reports it. `make log-rotate-setup` bounds them: every 15 min, **copytruncate**
(a rename follows the inode, exactly like the sweep), 16 MB cap, one `.1`
generation, safe because launchd's fds are `O_APPEND`. The list in
`scripts/log-rotate.sh` derives its list from the `com.jkrumm.*`/`com.iu.*` plists' log paths plus
a short declared `EXTRA` list; it never globs `~/Library/Logs` (which also holds Apple and vendor logs).
