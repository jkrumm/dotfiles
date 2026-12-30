---
name: sweep
description: "Run a sweep of the fleet (wide: many sessions read every repo, hunt bugs, dead code, CI cost and 10x wins, attack plan rows, feed the factory and read what shipped; a night, about one account week) or a narrow one for one limit (one session, under an hour, such as the factory's throughput). Brings its scripts, briefs and lessons. Use when the owner says sweep, spend the usage, improve everything again, or names one limit to sweep; also to resume a run or add a lesson. Only on the owner's ask. Not for one codebase (/maturation-cycle), one change (/review) or a new concept (/lenses)."
---

# Sweep: read everything, queue what holds, learn

One supervisor session, up to fifteen part sessions, a night. The factory builds the rows; the sweep only finds, proves and orders them.
Read [reference/lessons.md](reference/lessons.md) before the first step: each line cost a night something.

**Cost.** The first run took most of an account week, about 3,900 agents, for 651 rows in 28 repos. Say so and get the owner's yes, the accounts and their
order, the repos out of scope and the end time. That yes covers the Workflow tool and Opus subagents. Everything else is decided by default and listed.

## Two forms

- **Wide** (the steps below): the fleet, a night, up to fifteen part sessions, about one account week. Right when quota would expire unused and every repo needs a read.
- **Narrow**: one limit is the subject, such as the factory host's throughput. One session runs `kit/sweep.js` in hunt mode with about ten questions on that goal: the named hunters of [kit/hunters.md](kit/hunters.md) and the catalogue questions the goal needs. Under an hour; no attack or ships steps. Right when the owner asks about one limit and wants the answer in this session. The run of 30 December 2026 took 21 minutes and 3.76 million tokens ([lessons](reference/lessons.md), "The narrow form"). When the host is the limit, a few steps that free it beat many rows.

## Is it worth a run?

- `claude-account usage`: quota that would expire unused. The command prints UTC.
- Open rows (`factory read overview`, counts.work.notStarted) under two days of the factory's output. Above that, run only steps 5 and 6 on the rows that exist.
- What changed since the last run (`reference/lessons.md`, "Runs"): read changed files and unread repos, not everything again.

## Steps

| # | Step | Done when |
|-|-|-|
| 1 | `scripts/init.sh <dir> <tag>` copies the kit to `~/.local/state/plan/<dir>`; the tag (like `s2702`) prefixes rows, plans and terminals | every `<FILL>` in brief.md and orders.md is filled |
| 2 | Export the records once (steps, CI runs, telemetry, database statistics) into `snapshot/`; agents read files, never the server | the brief names the files |
| 3 | Start part sessions, two every ten minutes, each after `load-wait.sh` says the load is under the factory's ceiling: reading parts by repo, hunting parts by question ([reference/supervise.md](reference/supervise.md)) | each part has a report.md that names its models |
| 4 | Bundle findings into rows and land them in small batches, best first | rows on master, files claimed |
| 5 | **Attack** every row that deletes, changes a stored value, a shared interface or a running service, and every row above prio 0 (`out/attack`) | corrected on master before a lead starts it |
| 6 | **Read what shipped** (`out/ships`): all changes of the first day, then a sample | two rounds in a row with no medium or high fault |
| 7 | One report for the owner: what was built, what waits, questions with defaults, security first | he can answer it with numbers |
| 8 | **Learn** (below) | the skill is changed and pushed |

## What to look for

The catalogue A to Q is in the kit's brief.md. The named hunts are in [kit/hunters.md](kit/hunters.md), each a question for `sweep.js`; COMPUTE WINS is first in every run:
1. COMPUTE WINS, then TOOL CALL WINS, over the recorded steps and transcripts.
2. The 10x hunt per app (`out/tenx`), tested under BAD CONDITIONS: two rounds, a third when the second paid, each told that the largest win is not among those found.
3. EVAL FROM HISTORY: a recurring agent failure, first as an eval that fails as in real use.
4. QUEUE CLEANUP, TEST PURGE and CI HALF, from the recorded Issues and CI runs.
5. Duplicates across repos (catalogue M) and the mistakes most repos share (A).

A round stops by the STOP RULE.

## Rules

- **Remove before adding.** No number, no theory. Zero findings is a valid answer.
- **A second agent refutes each finding; a third attacks the change.** The first judges whether it is true, the other whether a small model that builds the row as written gets it right.
- **Checks over sentences.** A repeated mistake becomes a lint rule, a probe or a deletion. A new sentence in a prompt ships only with a replay that shows it works.
- **Fast over perfect.** In step 6 only medium and high faults become rows. A low fault goes into a row that touches the file anyway, or is dropped and counted.
- Data migrations, billing, auth policy, public API breaks and what a user sees are the owner's: listed with a default, never filed.
- Nothing private in rows of public repos: no host, address, account or employer's name.

## Learn

A run is not over before this step. From the reports of attack, ships and the supervisor's STATE.md:
1. Add the run to "Runs" in lessons.md: date, cost, rows, share corrected by the attack, faults in shipped changes, what it did not read.
2. A new lesson replaces or sharpens an old line; the file stays under 8,000 bytes. Drop a lesson the code now holds, and name the check in the commit.
3. Copy script fixes from the run folder back into `kit/`, with `@DIR@`, `@ROOT@`, `@HOME@` and `@TAG@` in place of the values.
4. What a standing agent should do from now on (hygiene probe, lead brief, planning, Queue Manager) is an Issue on its repo with the evidence, not a line here.
