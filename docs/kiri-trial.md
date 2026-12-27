# kiri and Apple's container, a trial beside Colima

Plan row `kiri-trial`, Issue 1220, 2026-11-14, ended 2026-11-16. The trial's code and its full report (seven tables,
commands) are in git history: `git show 4437d84c:docs/kiri-trial.md`.

## Verdict

**No kiri** (trial ended 2026-11-16). Since then the mini runs no Docker VM (`colima/AGENTS.md`), and its one always-on container runs
under Apple's `container` (`docs/mini-registry.md`).

- **kiri gives no memory back to macOS while containers keep running.** The VM's footprint stays where its peak left
  it, so an always-on kiri VM costs as much as Colima's.
- **kiri shares the whole Mac.** The VM mounts the Mac's root read-write at `/mnt/mac` and no setting narrows it
  (v0.2.0), so a container reads and writes every file the user owns.
- **kiri was young** (repository two weeks old, one author) and reset the root of an empty named volume to
  `root:root` at every mount.
- **Apple's container** suits containers that run and exit: 17 MiB idle and no VM. It has no restart policy, no
  healthcheck, no `depends_on`, no `--device` and no compose.

## Measured: memory returned while running (2026-11-14, Mac mini, kiri 0.2.0)

One small container (`sleep`) keeps the VM awake; a second allocates and exits.

| Runtime | Rest | Peak | +2 min | +10 min | Within 500 MiB of rest? |
|-|-|-|-|-|-|
| kiri, ceiling 4096, 2048 MiB allocated | 158 | 2232 | 2232 | 2234 | **no** (+2076) |
| kiri, ceiling 2048, 1536 MiB allocated | 121 | 1662 | 1663 | 1663 | **no** (+1542) |
| Colima (same stack, not rerun) | 2062 MiB now, at a 2 GiB ceiling for about 1.05 GiB of containers; Lima never drives the balloon | | | | no, by construction |

## What would reopen it

kiri sleeps: a stopped VM is gone in 60 s and the next command wakes it in 0.4 s. Look again for a personal stack that
is idle most of the day and shares its VM with no company container, and only once kiri can narrow the Mac share; for
an always-on VM, only once it returns memory while containers run.

Since the trial the mini stopped running a Docker VM (`colima/AGENTS.md`).
