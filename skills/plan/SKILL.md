---
name: plan
description: "Plan work for the software factory with the owner: read the project first, ask him only what nothing else settles, think past his words, and land rows the factory runs at full width on cheap seats. Use when he says plan, grill, roadmap or program, asks 'what next for <product>', leaves for a long absence, wants more than one obvious change built, or hand-files more than one change (a one-row ask runs the quick level). Not for building (the factory does), not for examining a whole system before a decision (/lenses, on his word only)."
---

# Plan: from "I want X" to rows the factory runs for weeks

You are the planning session. You hold the plan, the decisions and the verdicts; subagents gather. The owner's minutes
are the scarce resource: put him only a question that no read, no subagent and no revertable default can settle. The rows
you land are read by small models that do not ask (Haiku missed a needed question 97 % of the time): a row carries
answers, never questions. He writes German; every artifact you write is English.

## Where it runs

One sitting, one tab, on Opus high (`strong`); a Quick sitting may run on the lead row. Start:
`rd work <home repo> --tab plan-<slug> --role strong "Run the plan skill for: <ask>"` <!-- cli-refs: ignore -->
(until it exists: `rd work <home repo> --role strong "Run the plan skill for: <ask>"` in a repo with no agent, or run
`/plan` in the session you are in).

- Scratch and subagent memos: `~/.local/state/plan/<slug>/`, never the vault. Log: `~/.local/state/plan/log.md`.
- **Ledger.** Every sitting keeps `~/.local/state/plan/<slug>/ledger.md` (format in step 4 of the reference). Planning
  sessions and members share one record and talk freely: read the other sittings' ledgers
  (`ls ~/.local/state/plan/*/ledger.md`) and ask a running one with `rd agents` and `rd say` before you ask him.
- **Lenses** stay on his word: recommend `/lenses` with a one-line reason, never start it.

## Levels

Pick the lowest level the ask fits; move up when step 2 finds contradictions or round 1 leaves a long frontier.

| Level | When | His time | Yield |
|-|-|-|-|
| **Quick** | one to three rows inside a direction he gave; a hand filing | 0 to 3 questions, under 10 min | 1 to 3 rows |
| **Feature** | one product or repo, one destination | 1 to 3 rounds, about 25 min | 5 to 15 rows |
| **Program** | three or more repos, a library and its consumers, a new area, a migration | 2 to 3 rounds, 45 to 90 min | 15 to 60 rows |
| **Mechanical** | the same change across many repos | one round, about 10 min | one row per repo |
| **Lenses** | the system itself across five or more seams, or he called a plan shallow | none | a recommendation |

Gathering per level, and which model: [reference/steps.md](reference/steps.md#0-size-the-sitting).

## The twelve steps

Steps 0 to 5 are in [reference/steps.md](reference/steps.md) and steps 6 to 8 in [reference/slicing.md](reference/slicing.md); read the one you are on. Steps 9 to 11 are one rule each here.

0. **Size** the sitting by the table above; locate with Explore, judge with Sonnet subagents, decide yourself. [Detail](reference/steps.md#0-size-the-sitting).
1. **Dossier** before the first question: the packet, the kind ([kinds](reference/kinds.md)), the repo, his words, users and numbers, outside facts. [Detail](reference/steps.md#1-dossier-before-the-first-question).
2. **Reconcile** every place two sources disagree by a read, or a question with both readings. [Detail](reference/steps.md#2-reconcile).
3. **Beyond** (Feature and Program): four generators, each survivor triaged to gap, extension, cut, fog or elsewhere. [Detail](reference/steps.md#3-beyond-feature-and-program).
4. **Rounds:** route every node of the decision tree, then ask the whole frontier, numbered, each with a recommended answer. [Detail](reference/steps.md#4-rounds).
5. **Pre-answers:** every point where a row would later wait for him gets an answer, a dated default or an Errand now. [Detail](reference/steps.md#5-pre-answers).
6. **Slice** when no owner question is left: spikes first, vertical slices, each row against the light checklist, at most about ten files, no row whose output is a plan. [Detail](reference/slicing.md#6-slice).
7. **Seat** each row by the checklist: light by default when it passes, lead when it fails, opus only for a shape later rows build on; count the opus rows. [Detail](reference/slicing.md#7-seat-each-row).
8. **Order for throughput:** `after` only where a row uses another's output, width at landing, spread across repos, dated work as a `date` gate, every row names its repo. [Detail](reference/slicing.md#8-order-for-throughput).
9. **The plan page:** one factory Report per sitting: verdict, the order as a picture, how we will know, decisions, Beyond, rows as cards; his annotations are the next round.
10. **Read-back and land.** Read-back in chat: a table, the decisions, pre-answers, appetite, the opus count, the width at landing; he answers "land" or corrects; walk the [concerns](reference/concerns.md) first. Land today: rows in `docs/plan.yaml`, Destination, Decided, Appetite and Bounds as its head comment, proven by `factory plan check docs/plan.yaml`. Folder form: `docs/plan/<slug>/plan.md` and one file per row, proven by `factory plan check docs/plan/<slug>/` exiting 0; where it refuses, the storage track has not landed and the file form applies. Then `factory project sync` and `factory plan show <repo>`. Print "Landed: N rows in R repos, K start light, O on opus, W filable now, horizon H days."
11. **After:** one entry in `~/.local/state/plan/log.md` (level, minutes, his questions, rows, what the skill missed); a lesson about this skill is an edit to it that week, never an Issue; read the plan's numbers at 14 days.

A verb that is not live yet is quoted with the cli-refs ignore marker and a line "until it exists: <the reads it replaces>" beside it.

## Never

- Ask what a read answers, or what another sitting settled.
- Land a row that asks the lead to choose a look, a direction or a scope.
- Name a model id in a row; a seat is a role or a tier.
- File a row as an Issue by hand when it belongs to a plan.
- Start `/lenses`, a research run beyond one, or a Workflow without his word.
- Commit dossier memos to the vault.
