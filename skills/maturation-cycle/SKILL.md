---
name: maturation-cycle
description: "Run a maturation (improvement) cycle on a whole codebase that grew fast: measured baseline, static analysis, parallel read-only audits by area, a target with numbers, plan rows that remove mechanisms, a review that measures again. Only on the user's explicit ask for a cycle: it costs millions of tokens. Not for one diff (/review), a dead-code sweep (/analyze), one area's cleanup, or expert questions before a decision (/lenses)."
---

# Maturation cycle: measure, audit, cut, measure again

A fast-built system usually has a sound core with mechanisms accreted around it: numbers nothing acts on, loops that never
check their effect, finished rollouts still shipped, documents that hide the idea. The stance of a cycle is
**remove mechanisms, add none**; every delete or merge keeps behaviour, and each exception is named in the target.

**Cost.** Millions of tokens: the first cycle was 7 audits and 51 rows (55 lead attempts, 71 lead-hours). Run one only
when the user asks, and say this cost before the first audit starts.

## Frame

- The cycle's folder is `docs/research/<yyyy-mm>-maturation/` in the target repo. It holds the plan (`README.md`), the
  measuring script, the audits, the research report and later `review.md`; after the review it moves to `docs/archive/`.
- Write the user's complaints and doubts down word for word, or "none given". The audits get them verbatim, because a
  paraphrase loses the thing to check.
- Look for another program shipping in the same tree. If one runs, settle with the user who owns the numbers and the
  system's KPIs: a second program can replace the KPI set within a week, or close the cycle's own findings as duplicates
  and mute what the cycle wired to them.

## Phases

Each phase ends with its output on disk. Run them in order.

| # | Phase | Output |
|-|-|-|
| 1 | Measure before reading | the measuring script and the baseline table |
| 2 | Run the static analyser | its counts in that table, both then committed; findings as leads |
| 3 | Read the research | the pass order and gates this cycle uses |
| 4 | Audit by area | one report per area |
| 5 | Verify | every claim that carries the plan, checked against the code |
| 6 | Synthesise a target | the plan `README.md` |
| 7 | File the rows | one row per pull request |
| 8 | Review, twice | `review.md` |

1. **Measure.** Read [reference/measure.md](reference/measure.md) before the first count: what to count, how to make each
   number repeatable, and the table's shape. No audit starts until the baseline is committed.
2. **Analyse.** For TypeScript run fallow, inside the measuring script (commands in `reference/measure.md`; skill
   `analyze` is for a findings report, not for these counts); otherwise the language's dead-code, duplication and cycle
   tools. A finding is a lead, not a verdict: in the first cycle all 15 "unused" contract exports
   spot-checked were in use. Check dynamic use, injection wiring, generated code and test-only callers before a delete.
3. **Research** published cleanup procedures once. Reuse the first cycle's report (last section) and run `/research`
   only for what it lacks, such as another language. What it settled: one category per pass, safest first (dead code,
   stale flags, duplication, needless abstraction, boundaries, defensive code, error handling, types, comments, tests);
   the test suite is the oracle, so tests and code never change in one unreviewed step; gate on the findings a change
   introduces, not on a score.
4. **Audit.** Read [reference/audit-brief.md](reference/audit-brief.md): the area list and the brief every agent gets.
   One read-only agent per area, all in parallel. An audit is judgment work, so raise `model` above the default seat of
   `general-purpose` and say why; `Explore` locates code and does not audit it.
5. **Verify.** Open the cited lines for each claim a row or a target rests on. An audit report is a claim, and an
   "unverified" in it stays unverified until you look.
6. **Synthesise** a target, not a list of findings. It names the end state of: the KPI set (each KPI with its target and
   what acts when it breaks), the domain map (what each domain owns, a few rules each), the agent's surface (brief,
   verbs, always-loaded files, in bytes) and the document set. The plan opens with a verdict, then the table
   `Area | Today | After the cycle | Held by | Conditions | Row` ([reference/target.md](reference/target.md)), then what the audits found, the program, what is left for a second
   round, the user's calls with the default each takes, and how the cycle ran.

## Rules for the target and the rows

Before the first row is filed, check these on the table and the rows:

- **Every number in the target column belongs to exactly one row's acceptance.** The two that had no row were both missed
  while every row closed done.
- **Every target names its holder** (a test, a check, a probe, a loop that files a finding). A size or time budget has
  its check shipped in the same row, or no target: a deleted copy holds itself, a budget grows back (3 of 3 did within ten
  days). Prefer a holder that files a finding to a gate that blocks.
- **A time target carries its conditions; a line target its class** (columns in `reference/target.md`). Host-bound
  numbers belong to the review row only.
- **Every row's acceptance names the command that proves it** (26 of 31 targets then re-measured mechanically), and
  its ship carries the master hashes and net lines by class (`reference/target.md`).
- **A row whose cause is upstream ships the signal** and carries its id, or stays open.
- **Fix the end commit when the program is filed** (a date or a list of rows) and list every row added later.
- **Net lines have a row and a number** (the first cycle removed 2,173 net source lines and the tree still grew).
- **The review's reads exist.** Where the review will report a figure (such as what each loop's findings moved), a row
  makes a read that shows every value of it, early enough to collect them.
- **One row, one pull request,** each shippable and revertable alone. A row waits (`after`) only where it needs another
  row's output.
- **Order:** removals of friction for the people and agents doing the work come first; moves and renames after the files
  they touch have settled; documents last.
- Each row's facts carry the evidence (audit file, finding, file and line), the commit the audit read, "re-check each
  file and line before acting", the cycle's stance, and what must not change.
- A new surface or a change in what a word means is the user's call: that row carries a Spec with its default.
- The last row is the review: after the last rows, `after_days: 7`, and its facts name how to find the end commit.

With the software factory, rows go into the target repo's `docs/plan.yaml` (skill `factory`, whose read-back to the user
applies; format in software-factory's `docs/plan.md`). Without it, the program is the ordered list of pull requests in
the plan.

## Review

Read the review section of [reference/measure.md](reference/measure.md). Measure at the end commit (the last row's) and
again at least a week later with the committed script: one column alone either credits the cycle with later regrowth
or hides it. The review is scoped to the cycle's paths and rows' commits; the whole tree is context only. It ends with what this
procedure should change; ship that change to this skill (dotfiles,
`skills/maturation-cycle/`), or file it as an Issue there.

## Earlier cycles

The second (free-planning-poker, 2026-12) is the model for a review: `docs/archive/2026-12-maturation/review.md` there.
The first, software-factory 2026-11: Its folder may leave the tree, so read it at a commit:

```bash
git -C ~/SourceRoot/software-factory show 97dc1e054:docs/archive/2026-11-maturation/<file>
```

`README.md` (the plan), `review.md` (what held, the commands, `measure.sh`), `audit-*.md` (seven worked reports),
`research-cleanup-procedures.md` (section 2 is the pass-by-pass procedure with its gates).
