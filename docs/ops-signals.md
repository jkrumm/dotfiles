---
description: How a background-job or service failure reaches a human, on both Macs. Covers the alert paths (Uptime Kuma and HyperDX post to the factory door; jobs-grade ends in a factory signal on the owner repo, with ntfy only as the fallback), the jobrun/jobs-grade tiers T0 and T1, the source of truth per question, dead-man's-switch vs failure semantics, and the MacBook. Nothing auto-heals, with one exception, the restart of a factory server that does not answer.
---

# Ops signals — from a failing job to a human

> **Nothing auto-heals**, with one exception (§The one auto-heal). Every alert ends in a message a human or a lead reads and acts on: job failures as a factory signal
> on the owner repo, Kuma and HyperDX alerts as a factory Issue through the factory door. ntfy topic `alerts` is the fallback and the page for the watchers.

## 1. Alert paths

| Source | Path | Where it lands |
|-|-|-|
| Uptime Kuma monitor | status change → the `Factory door` webhook, repeated every 6 h while DOWN (homelab `uptime-kuma/monitors.yaml`). The watchers (`Software Factory - Push`, `MacMini Dev Host - Push`, `MacMini Door - HTTP`, `Home Line - Push` and `- Watchdog`) also page ntfy `alerts`, because a dead or unreachable factory cannot page for itself | an Issue for a monitor routed in the factory's registry; one unsolved after 30 minutes is forwarded to ntfy `alerts` |
| HyperDX alert | the `Factory door` webhook (vps `observability/alerts/`) | an Issue in the repo its door route names, forwarded the same way |
| Background job (`jobrun` / Hermes cron) | run record → `jobs-grade` (the only grader) → `jobs-grade --summary --report`, run inside the 300 s mini heartbeat | a factory **signal on the job's owner repo** once the job is not ok for 2 consecutive grades (at most one per job per day; failures a line outage or restart caused are held first, below); an alert the factory did not take is spooled and replayed; ntfy topic `alerts` at priority 3 only as the fallback when `factory` is unreachable. A lead fixes it; the owner is not paged |
| The mini's doctor (`make doctor`) | daily `com.jkrumm.doctor` under jobrun (`scripts/doctor-signals.ts`) runs the read-only doctor and wraps the filing around it | one factory **signal per FAIL**, `Doctor: <section>: <subject>` (stable, so a standing FAIL joins its open Issue), on the registry's repo for a failing launchd label, else (or with no factory project for it) `dotfiles`; warnings and info file nothing; no page. A signal the factory does not take is spooled (`~/.local/state/doctor-signals/spool/`, the same spool rules as jobs-grade's, below) and replayed by the next daily run. A FAIL does not fail the job; a doctor with no verdict does, and jobs-grade reports it |
| KeepAlive service | `services` and `check_launchd_restarts` components of the 300 s heartbeat → the **detail** Kuma push (`MacMini Dev Host Detail - Push`, opt-in URL file) | Dead port or restart loop: DOWN on the detail monitor → the factory door → a lead. |
| MacBook | `~/.wakeup` runs `jobs-grade --notify` | macOS notification only; the hook's stderr is in `~/Library/Logs/wakeup-{jobs-grade,claude-account}.log` (last run) |

**A home-line outage or a host restart is not a job's fault.** `jobs-grade` reads linewatch on loopback only
(`GET http://127.0.0.1:7731/api/outages`, 3 s, last 24 h; set `LINEWATCH_URL` to point elsewhere) and the host's boot time,
and only when a row is not ok. A `failing` job whose whole current failure streak finished inside a line outage (±2 min) or
the 10 minutes after boot is **held**: the row stays `failing` and shows `(held)`, but nothing counts towards a report and
nothing is filed until the line has been back for one run of the job. That run green: the row is gone and no signal was ever
filed. That run red: it is a failure outside the window, the hold ends and the usual two-grade rule files one signal. The hold
also ends 60 minutes after the line returned (a daily job has not run again), so a failure that outlasts the outage is never
suppressed. Failures inside a window do not count towards `flapping` either. linewatch down, slow or answering garbage means
no line window, never "no outage": the job is graded as before (the restart window needs nothing external).

**A signal the factory keeps for nobody is filed on dotfiles.** `factory signal file` answers success for a signal it drops;
`work_repo` and `no_project` are filed once on dotfiles, naming the owner repo (a work repo's with job or check name, grade
and rc only) and spooled when that fails. Every other drop is a duplicate the factory answered and counts as filed.

**An alert the factory did not take is spooled, not lost.** When `factory signal file` fails (the factory down, or its loopback
call timing out), the alert is written to `~/.local/state/jobs-grade/spool/` (one file per job or group key; a repeat keeps the
original time). Every later run replays the spool first, oldest first, stopping at the first refusal, and the text of a replayed
signal begins with when it was observed. After one refused call the factory is not tried again in that run, so a down factory
costs one timeout, not one per alert. A spooled file older than 3 days is dropped. ntfy stays the fallback for a factory that is
down while the line is up (once a day per job); while linewatch shows the line down it is skipped, because ntfy cannot leave
the house either, and the spool carries the alert until the factory answers.

The heartbeat stays WARN-only for jobs: a job failure shows up as a **WARN** line in the push message
and never turns a monitor DOWN, so Kuma does not become a second reporting path for the same
failure. `MacMini Dev Host - Push` pages only when the mini is unreachable or its core is dead (tailnet, sshd, core
socket); the other components' verdict rides the detail monitor, which the factory door routes to a lead.

## The one auto-heal

The mini's heartbeat SIGKILLs a factory server that is alive but does not answer `GET /health` at all, and launchd starts it
again. It is the exception because a blocked event loop fires no timer inside the server, handles no SIGTERM and never exits,
so neither the server's own watchdog nor launchd can act. Code: `scripts/lib/factory-watchdog.sh`.

- **Only silence.** Any HTTP answer, a 503 or `ok: false` included, restarts nothing: a restart cures no error.
- **Two counted runs of the same pid.** A silent run counts only with no deploy lock held, no fresh deliberate-restart mark,
  load at or under 8 per core and a server process that passes the pid check. An unreadable lock or load means no restart.
- **Backoff.** The next restart waits 15 minutes, then 30, 60, at most 120; an hour of answered runs resets it.
- **Report, no page.** The kill writes a `<epoch> kill` mark, so the launchd restart check does not report it as a crash. The
  first answered run files one signal on software-factory, "The server did not answer and was restarted from outside".
- **Trace.** Every run logs a `factory watchdog:` line to `~/Library/Logs/devhost-health.log`.

## 2. Kuma's role

Kuma is the calm, outside-in backstop. It watches what only an outside observer can see:
- **The mini and the heartbeat are alive** — `MacMini Dev Host - Push` (liveness), `MacMini Door - HTTP`, `Software Factory - Push`. If the
  mini is dark, nothing local can report it.
- **A user-facing symptom** — `Hermes Agent`, `WeatherOrb Watchdog`, `Home Line`.
- **Data left the box** — the backup push monitors (`Brain Backup`, `Hermes Backup`, `1Password
  Backup`); only the receiving side can confirm an off-site copy.

Push monitors use `maxretries: 1`; an exception carries its reason in homelab's `uptime-kuma/monitors.yaml`. Page only on what is urgent and actionable, batch-job and backup
failures are tickets, not pages.

## 3. Tiers

| Tier | Owner | Does |
|-|-|-|
| **T0 record** | `jobrun` (wrapper) | Writes the run's start, finish, rc, duration, tail and run id to the state dir |
| **T1 self-heal** | the job itself, plus launchd | In-job retry with backoff and a deadline, escalating its own ladder (netgear-watchdog is the model). Next-tick retry comes free from launchd; KeepAlive restarts after the 10 s throttle |

Past T1 a failure is a factory signal or Issue (§1). There is no T2 (automatic remediation); T3 is the
human reading the alert, plus `human-queue` (`ask-human`) for physical, biometric or TCC work.

## 4. Source of truth (one per question)

| Question | Truth | Not this, because |
|-|-|-|
| **Is job X healthy right now?** | **The `jobrun` state dir** (`~/.local/state/jobs/<label>.json`) on the job's machine. One grading function, `scripts/lib/jobs-grade`, is shared by the heartbeat, `make doctor` and the MacBook wake hook | **Kuma** only knows "a push arrived": no rc, no tail, loses a flap between pushes. **OTel/HyperDX** can alert on absence, but would put the mini's local truth behind the VPS collector, so a network blip makes every job look dead at once |
| **What happened over time?** | **OTel, as a mirror only**: `jobrun` sends one best-effort span and the `basalt.job.*` metrics per run (`service.name=jobrun`, `docs/background-jobs.md` §Telemetry) for dashboards and trends. Never alerting | — |
| **Is the mini itself alive?** | **Kuma** (§2) | — |

## 5. Dead-man's switch vs failure

| Situation | Example | Who detects it | How |
|-|-|-|-|
| Ran, failed | rc≠0, deadline hit | `jobrun` (T0) → grade | `consecutive_fail`, `rc` |
| Ran, "succeeded" while a step failed | a backup rotation | the job: each step must propagate rc | Wrapper-level detection is impossible; this is the owner repo's bug |
| Didn't run: plist unloaded, exit 78, binary gone, a launchd firing missed | — | **The grader, not the job.** `jobs-grade` flags a job whose last start is older than its window (3 × `every`, at least 30 min; daily or slower: `every` + 2 h) and cross-checks `launchctl print gui/501/<label>` | Run by the heartbeat (WARN there, a factory signal after two not-ok grades) |
| Machine dark or heartbeat dead | — | **Kuma** (outside-in) | The only layer that survives the mini being off |
| Hung, still running | a deadlocked run | `jobrun --timeout` (TERM, then KILL); KeepAlive services through `/health` | launchd skips `StartInterval` firings while the job runs, so a hang otherwise looks exactly like "didn't run" |
| Crash-looping service | KeepAlive restart storm | `check_launchd_restarts` | launchd has no `StartLimitBurst` equivalent: it retries forever at the 10 s throttle, so this check is the start limiter |
| Flapping | ok/fail alternating, so the consecutive counter never trips | `jobs-grade`: ≥ 3 failures in 24 h counts as failing even if interleaved, until the latest 3 runs are all green (overload timeouts, rc 124 with `host_overloaded`, left out) | One signal per job per day |

launchd facts this relies on (from `man launchd.plist`):
- `StartInterval` firings are **missed** while the machine is asleep **or the job is still running**
  (built-in no-overlap), so `jobrun` needs a lock only across labels.
- `StartCalendarInterval` jobs **run on wake** if a firing was missed during sleep.
- Spawns are throttled to once per 10 s by default (`ThrottleInterval`).

## 6. MacBook

The MacBook is self-contained for detection and escalation. A sleeping, roaming MacBook makes
absence normal, so a mini-side dead-man's switch would page every night, and its jobs' consequences
are local to a present human.
- The same `jobrun` and state dir.
- Grade **on wake**: `~/.wakeup` (sleepwatcher) runs `jobs-grade --notify`, with staleness measured
  against awake time. `StartInterval` ticks missed while asleep are not failures.
- The escalation is a native macOS notification; T1 is the job's own ladder.
- `opbackup` keeps its weekly Kuma monitor, because its data leaves the box.

Job inventory and the `jobrun` pattern: `docs/background-jobs.md`.
