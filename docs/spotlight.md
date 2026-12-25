# Spotlight on the dev host

Issue 1273. **Spotlight indexing is off on every volume of the mini**, by the owner's decision (2026-11-14, `sudo mdutil -a -i off`
from the MacBook), not per directory. The heartbeat's `spotlight` component (`scripts/spotlight-check.sh check`) **fails** when
`mdutil -sa` shows a volume with indexing on again, which a macOS update can do, or when `mdutil` gives no readable state.

**Undo:** `sudo mdutil -a -i on` (the index rebuilds, which costs CPU for hours). **Fix after an update turned it on:**
`sudo mdutil -a -i off`, a step that needs the owner's sudo, so an Errand with that command, never a sudoers rule.

**A volume that is a test or measurement leftover needs no sudo and no Errand:** `diskutil unmount /Volumes/<name>`, then
`diskutil apfs deleteVolume <diskNsM>` (both run unprivileged). Check first that it is the leftover: the name, the creation
date and the used space, against the Issue that added it. An Issue that adds a volume (`diskutil apfs addVolume`) deletes it
before it ships: indexing showed as on only after the next reboot (`fstest-probe`, added 2026-12-03, failed the heartbeat from
2026-12-14).

## Do not rely on `mdfind` or `mdls` on the mini

They return nothing (or stale results) with the index off. Checked with `rg` over `~/SourceRoot` and `~/IuRoot` (2026-11-14): no
script, skill, hook or service of the owner's repos calls them. Two mentions remain, both harmless: `tinycast-extensions`
documents that Spotlight is disabled and does not use it, and `epos-tool-athena/bash/start-frontends.sh` tries `mdfind` as a
fallback after the other lookups and treats an empty answer as "not found". An agent finds files with `rg`, `fd` or `ls` in a
named directory, never by Spotlight.

## What the filing assumed, and what was true (macOS 26.7.2)

Probes: a file with a unique token per case, `mdfind -name` until it showed up (seconds) or not at all.

| Case | Indexed |
|-|-|
| plain directory under `~/tmp` | yes |
| directory named `x.noindex` | **no**, the name is honoured |
| directory holding a `.metadata_never_index` file | **yes**, the marker is not honoured, nested or not |
| dot-directory | no |
| `~/SourceRoot/…`, `~/IuRoot/…` | **no**, never indexed |
| `.claude/worktrees`, `.software-factory/releases`, `.cache`, `.claude` | no |

So the worktrees, the factory releases and `node_modules` under SourceRoot were never what Spotlight indexed. It indexed
what else churns: `~/orb/data` (1 046 changed files in 30 min), `~/cache/weatherorb`, `~/kiri-trial-dl`, `~/tmp`, `~/go`,
`~/Library`. A per-directory fence is a `*.noindex` rename of other repos' data or a root-only Search Privacy entry;
neither survives a new directory by itself, which is why the volume-wide switch is the right answer here.

Measured 2026-11-14: switching indexing off saves about 3-6 % of a core at load 10 (`mds_stores` and `mdworker_shared` are
gone); `corespotlightd` and `fseventsd` are untouched. Read again with `make spotlight-load SECS=300`, and compare only windows
at a similar load: the numbers swing by a factor of ten.

## `corespotlightd`

Its load is queries, not file indexing: `spotlightknowledged.updater` (the Spotlight Knowledge embedding job) asks it about 84
times a minute and processes 0 items. It cannot be fenced. `launchctl disable gui/<uid>/com.apple.spotlightknowledged.updater`
is recorded but does not hold (launchd starts it again over Mach IPC, `runs` rose to 6), and `launchctl bootout` is refused by
SIP (error 150). The disable was reverted. Nothing to do.

## `fseventsd`: who it serves under load

Not Spotlight's: every Claude session watches its directory tree, and each changed file is delivered to every watcher. Nothing
is worth doing: stopping the clients means stopping the agents' file watching, and `no_log` or a separate volume gains nothing
(`docs/remote-dev.md` §File churn). The hourly `com.jkrumm.fseventsd-watch` restarts it when it leaks. When it peaks:
`make spotlight-load SECS=60`, and `/usr/bin/log show --predicate 'process == "fseventsd"'` lists the client pids.
