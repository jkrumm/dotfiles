# Supervising a sweep

You start sessions, read rows, move accounts and keep the state. You read no repo yourself.

## Parts

Write `sessions/index.md` (repo, session) before the first start: parts look up there who owns a finding for another repo.
Give each session one part and one file `sessions/<name>.md`: what it reads or hunts, its plan, what it must not touch, where it reports. First line: read brief.md and orders.md, the newest order last.

- **Reading parts:** one large repo, or six to eight small ones. slice.ts, sweep.js in read mode, then hunt mode, rows, report.
- **Hunting parts across repos:** ci, history (transcripts), security, errors (telemetry), tenx, packages (duplicates).
- **attack** starts with the first landed rows. **ships** starts with the first shipped ones. Neither shares a session with the writer of the rows.

Attack units: `{id: "u-1", repo, path, rows: [keys], share: {}, note}`, two to four rows each, rows of one chain together. Run prep.ts, then attack.js with `{dir: "<dir>/out/attack", units}`, read every "correct" verdict against the code, then `bun land.ts <repo> <key>...`. land.ts pushes to the default branch: for a pull request repo use `factory land`.

Ships round: `bun out/ships/pack.ts` prints the units, ships.js takes `{units}`, `faults.json` maps each standing fault to what was done, report.ts writes the report. A confirmed fault with `urgent: true` goes at once to `inbox/ships-urgent.md` and by `hc send` to the supervisor.

10x hunt: first export what its agent-brief.md names: `out/tenx/<app>/known.md` and `telemetry.md`, `out/tenx/postgres.md`, `processes.md`. Then tenx.js with
`{dir: "<dir>/out/tenx", apps: [{name, path, sha, hints, known: [], rounds: [1, 2]}]}`. Run `rounds: [3]`, with the wins so far in `known`, when round 2 confirmed one of high value.

## Start and watch

```bash
bash <dir>/load-wait.sh && hc run --bg --json --name <tag>-<part> --cwd <repo> --no-parent --keep -- zsh -ic "export USAGE_PURPOSE=research; c --account <id> --effort medium 'Read <dir>/sessions/<part>.md and begin.'"
bash <dir>/watch.sh        # under a Monitor of 30 minutes; re-arm while parts run
```

- Every worker starts as research: the `export` sits inside `zsh -ic`, because `hc run` forwards no environment. A refused start prints `claude: research is not started` with the reason in its terminal and starts no session, so read the new terminal (`hc read`). It ends the wave: start nothing until the reset the message names.
- Two starts, then ten minutes. `load-wait.sh` holds each start while the load is over the factory's ceiling (exit 75: run it again). Stop starting at free memory under 40 %.
- Tell the session that watches throughput before the first start, and agree on the leads' share.
- Read the first rows of each part against the code before you let it land by itself.
- Append to STATE.md at every decision: time, what runs where, next step. A fresh supervisor must be able to go on from it.

## Accounts

Order from the owner. At a limit: the part writes resume.md, then `move.sh <name> <account> <cwd> <out>`. The supervisor moves last and by the same way: a new terminal reads STATE.md, confirms, and only then the old one ends.

## Morning

Refresh the counts from git, not from memory. The report: built, open, accounts, questions. Then step 8 of the skill.
