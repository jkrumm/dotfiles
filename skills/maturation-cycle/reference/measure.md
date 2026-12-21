# Measure: the baseline and the review

## Make every number repeatable

A table of numbers without commands cost the first review a rebuild: one total turned out to be an unstated file set,
found by trying sets, and two counts could not be re-run at all.

- Write `measure.sh <tree>` into the cycle's folder and commit it with the baseline. It prints every tree number.
- Run it on an exported commit, never the working tree, so baseline, end and review compare like with like:

  ```bash
  out=$(mktemp -d) && git -C <repo> archive <commit> | tar -x -C "$out" && bash measure.sh "$out"
  ```

- Name each file set in the script (which globs, which exclusions: tests, generated files, lockfiles, fixtures,
  evidence, archive). Tests are `test/` and `tests/` folders, `*.test.*`, `*.spec.*`, `e2e/` and test-support packages.
  Analysers draw that line differently, so say where one of them differs.
- Install dependencies in the export, frozen and without lifecycle scripts (`bun install --frozen-lockfile
  --ignore-scripts`): without them fallow's dependency findings can be wrong.
- A count of mechanisms (loops, env names, interfaces) has no standard definition. Write its pattern into the script with
  a comment saying what it misses, and compare one result with a listing by hand. The first cycle's `measure.sh` is
  inside its `review.md` (see `SKILL.md`, "Earlier cycles").
- Pin the analyser: record its version and commit its config. The config changes the result (entry points, ignored
  files, rules turned off), so measure each commit with the config it carried and say so.
- A number from a live system is a command with its window and the UTC time it ran. Save the raw output to a snapshot
  folder outside the repo, which the audits read later. Check the repo's visibility: in a public one, live figures stay
  out of git unless the user says otherwise.
- Before relying on a read, check that it filters to this repo and how far back it reaches; a capped list can cover hours
  where the row says a week. A system-wide figure is no row of this repo.
- A number with no command to re-run it is prose, not a table row.

## What to count

Take the rows that exist in this system, and add the one the user complained about.

| Group | Counts |
|-|-|
| Size | source lines and test lines, separately; files and lines by top folder; the ten largest files and longest functions |
| Analyser | dead-code findings, duplication percent, circular imports, complexity findings above threshold |
| Mechanisms | settings or env names (all, allow-listed, set in the deployment), tables and migrations that ever dropped something, loops, crons and jobs, interfaces and their methods, domains or top modules, feature flags and shadow modes, leftover cutover code |
| Agent surface | bytes of `AGENTS.md` and other always-loaded files, of a built agent prompt, of the CLI help an agent sees |
| Documents | Markdown bytes over a named set, the biggest documents, plan or backlog files with the share already done |
| The system's own record | its KPIs with target, value and what code acts on each; what each automated loop filed and how it ended; refusals, retries, stalls and hand corrections per week. A system that keeps no such record gets a row saying so: that is a finding |

Measure a built thing (a prompt, a help text) by building it, not by reading its source; a deployed CLI counts when the
row names the deployed commit.

## The analyser's counts

With fallow, from the exported tree. Exit 1 means findings, so the script accepts it and stops on anything higher.

```bash
fallow dead-code --format json | jq '.total_issues, .summary'
fallow dupes --format json | jq .stats
fallow health --format json | jq '.summary, .health_score, .vital_signs'
```

## The baseline table

`Measure | Value | Command`, with the commit and the UTC time above it. A command is a short tag that a "Commands"
section below the table, or `measure.sh`, resolves. A list (the ten largest files, the folders) is one row with its top
three; the script prints the rest. A measure that could not be taken stays as a row that says why.

## The review

Measure twice: at the end commit (named by the plan's date or row list), and at least a week later. Measure each commit
with its own tool versions (the pinned runtime and analyser from its lockfile and config) and record them in the Tools
column: one end commit's check-fast failed three tests under a newer Bun and passed under its pinned one, so a naive
re-measure read red. A time target is measured here, with the load printed beside it.

| Column | Holds |
|-|-|
| Measure | the same rows as the plan's table, with the command tag |
| Before | the baseline commit's value |
| Target | the plan's number, and its holder |
| End | at the end commit |
| Now | at the review's commit |
| Tools | the runtime and analyser versions used for End and for Now |
| Result | met, partly, missed, or met and grown back |

Then report, each from a command:

- **Net lines** over the commits the rows shipped, from the master hashes and class counts in each ship (see
  `target.md`; where a ship lacks them, map pre-rebase twins with `git patch-id`), source, tests and documents
  separately, renames counted on both sides (`git show --no-renames --numstat`), generated files and lockfiles left out.
  The area table and the rows' commits are the evidence; the whole tree is printed as context only, since other programs
  move it.
- **Each KPI and each automated loop's figure,** with every verdict the read stores. A share of "moved" alone does not
  mean the rest did nothing; say what cannot be told apart. Check that what acts on a KPI is not muted.
- **Rows dropped or changed,** rows added late, closes whose cause is upstream without a signal id, and acceptance lines
  shipped as not met, from the rows' ship records.
- **Targets no row owned** and targets with no holder.
- **What it cost:** attempts, hours, money, refusals, what the user was asked.
- **Left for a second round:** each item checked against the current commit, then filed as a row or declined with a
  reason.
- **What the procedure should change,** and what worked and should stay.
