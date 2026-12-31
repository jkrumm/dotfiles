# Plan: steps 0 to 5

Reference for [SKILL.md](../SKILL.md): size the sitting, build the dossier, reconcile, think beyond his words, run the
rounds, pre-answer.

## 0. Size the sitting

The level, and when to move up, is the table in [SKILL.md](../SKILL.md#levels); this is what each one gathers.

| Level | Gathering |
|-|-|
| **Quick** | the packet only |
| **Feature** | packet, up to 3 Explore (Haiku) to locate, the four Beyond generators (Sonnet) |
| **Program** | packet per repo, 4 to 10 judging subagents (Sonnet, one per seam), one `agw research` |
| **Mechanical** | packet per repo, one Explore sweep with counts, the library's migration notes |
| **Lenses** | none: recommend `/lenses` with a one-line reason; run it only on his word |

Models: **locate** with Explore (Haiku); **judge** with Sonnet subagents; **decide** yourself. A fact outside the repos is
`/research` (agw, API credits). A plan page of Program size gets a pre-mortem by this session or a Sonnet subagent before he reads it, never a paid API critique: the owner, 2026-12-07.

## 1. Dossier, before the first question

Start the reads as the skill loads; he can talk while they run.

1. **The packet,** first: `factory plan context --repo <r> --format plain --all`, one per repo touched. It holds `project`,
   `mergePrice`, `work` (open Issues, filable and waiting rows with the root of each wait, other plans' rows for this
   repo included), `holds`, `seats`, `handovers`, `redSteps`, `fixFollow`, `followUps`, `decided`, `ideas`, `later` and `initiatives`.
   Its lists are capped with the cut counted: where a cut hides something, read `factory read decided --repo <r>`,
   `factory read follow-ups --repo <r>` or `factory plan show <project>`. Before slicing, `factory plan show` the home
   candidates and every plan the packet's rows name. `factory read plan-roadmap` lists every plan with its `name`, `about` and `outcome`: read the plans whose `about` names the product, since a plan's home repo is not what it builds. Everything below is your own read; the production lamp is
   `factory read project-page <r>`.
2. **The kind.** Derive it; never ask it. From `project.yaml`, the packet, the ask (for the three text kinds and App window) and the class table of the `repo-standards` skill ("The class decides"), the one place that defines the classes. Each kind's dossier additions, checks and traps are in [kinds.md](kinds.md).
3. **The repo.** `AGENTS.md`, `DESIGN.md`, decision records and concept docs that touch the direction (Explore locates,
   you read the few that decide), library pins, consumers, code paths.
4. **His words.** Vault pages and Issue notes on this subject; earlier `plan.md` decisions; the product's later plans and initiatives (`factory read plan-roadmap`).
5. **Users and numbers** (products with users): `agw hdx` for the services, the product's analytics read-only.
6. **Outside facts:** versions, APIs, analogues. Never from memory: `/research` or `agw web read`.
7. **Judging subagents** (Program level): one Sonnet subagent per seam with an exact question and a 600-word cap,
   writing to `~/.local/state/plan/<slug>/`. Their memos are scratch: fold what holds into Ground with its source;
   never commit them to the vault.

Ground carries each follow-up and handover of the packet as one line, so the generators see them, and lists the dated
events ahead (a retirement, a cooldown). It ends with one line: "Ground: N facts, M premises re-checked on master,
K contradictions." Ground also carries each open referral to planning from `factory read needs --format plain` (a `next planning referral_<key> asks planning` line), one line each, with its key.

## 2. Reconcile

Before round 1, list where two sources disagree. Settle each by a read,
or make it a question with both readings. Never carry a contradiction into rows.

## 3. Beyond (Feature and Program)

Four generators in parallel, fresh contexts, Ground attached, eight candidates each with evidence:

- **Pre-mortem:** "Three weeks after this shipped he stopped using it, or files fixes daily. Why? One line each, tied to a
  file, a figure or his words. For each new way in: what if the target is trashed, missing, renamed, offline or on a
  network share?"
- **Analogues:** "The two or three best products for this job, open source first. Which of their settings and sections
  has this plan no row for? Quote their names."
- **His words:** "What did he ask for after earlier builds here that a plan could have asked before? What did he say he
  wants that nobody built?"
- **Users:** "Where do users do something this plan does not expect?" (skip with a line when the product has no users)

With one user, **Users** reads what agents call, and **His words** with no record is skipped with a line.

Triage each survivor: **gap** (his destination fails without it, a revert undoes it: decide it, list it in the Decided
block), **extension** or **cut** (the Beyond block, at most three and two), **fog** (plan.md), **elsewhere** (a later plan stub in that repo). Extensions recommended "in" add at most 30 % to his appetite; "ambitious" lifts it to 60 %, "tight" to one item.
A declined idea (a plan's `decided`) comes back only with new evidence.

## 4. Rounds

Map the decision tree, compute the frontier, route every node:

| Node | Goes to |
|-|-|
| a fact in the repos, the record, telemetry or a library | a read or subagent; into Ground with its source |
| a fact outside | `/research`; into Ground, cited |
| a fact only he holds | him, marked "Fact:" |
| a choice a revert undoes, a look nobody judges, a re-run of a backlog | you; the Decided block |
| destination, appetite, a no-go, product direction, spend, a public release (also: private content moving into a public repo), other people, security policy | him, with a recommendation |
| a look | him, with an exhibit of two or three variants made now (a mock, a screenshot pair) |
| his hands (an export, a login, a physical step) | an Errand done during the sitting |
| what only running code can answer | a spike row whose facts carry a result-to-consequence table |

A default that puts a look live without him (a jury's pick) first needs his own verdicts as fixtures the scorer must rank
the same way: 2026-12-14, Claude scorers calibrated on Linear rated two pages he rejected at 91.

**In a chat** (`FACTORY_THREAD`) the round is one `factory thread say --kind question --to <n>`: its first line says
what is decided, then at most five numbered questions, each with your recommended answer, and the options 'Take all |
every recommendation as written' and 'Change some | I write the number and my answer'. End with the one word: Asked.
Every further node takes your recommendation, and so does a question he leaves unanswered; say so. This cap replaces "no cap" below, which is a tab's.

The round, in a tab:

> **Round N.** Reply "yes" to take every ➡, or name the number and your answer.
> 1. **<Topic>.** <question, one sentence>. ➡ <recommended answer, worded so "yes" accepts it>. (<evidence in a clause>)
> …
> **Beyond what you asked:** <table: idea, evidence, cost in rows, ➡ in/cut/later>
> **Decided by this plan; say no to any:** <one line each, whose and why>

Round 1 always asks the plan's name and outcome as numbered items, each with a recommended answer: the name in one to three words, the outcome in one sentence in his words where he gave them. No cap on owner questions a round (his ruling, 6 December): ask the whole frontier, grouped by topic, numbered, each with a
recommended answer so "yes" takes all; usually one to three rounds. A question he leaves open after its round takes
its recommendation as a dated pre-answer (step 5) and is not asked again. Report the count in the read-back. A vague word in his ask ("stable", "nice") becomes a
question with two concrete readings. Before asking, check the plan's decisions (§ Decided of `plan.md`) and the other sittings, as below: never ask what another tab just settled.

**The ledger and the other sittings.** Planning sessions and members share one record and talk freely (his ruling, 6
December). Every sitting keeps `~/.local/state/plan/<slug>/ledger.md`, one line per entry, updated after every round:

- `Ask: <the ask, one line> · Level: <level> · Repos: <list> · Step: <number>` (the first line, kept current)
- `Decided <date> <whose>: <choice>` (his answers quoted, yours marked "this plan's")
- `Open: <question>` (a point still unsettled, with the repo it concerns)
- `Asked <sitting>: <question> → <answer>`

Before you put a question to him, read the other ledgers. If one settles it, take
its answer and cite it. If a sitting that touches the same repo or area is running, find it with `rd agents` (its name
ends in `plan-<slug>`), ask it with `rd say <agent> "<question>"`, and read the answer with `rd read <agent>`. Only
what none of them holds goes to him. A sitting that settles a point another one lists as Open says so by `rd say`.

## 5. Pre-answers

Before the frontier closes, list every point where a row would later wait for him: a pick, a look, a verdict, hands. Each
gets an answer now, a default with a date ("if no word by 20 December, the factory takes A"), or an Errand done now.

An owner gate that stays is the card he answers, so `factory plan check` refuses one he cannot act on. Write all four; for
product direction, spend and what cannot be undone the default is the answer that does nothing:

```yaml
gates:
  - owner: Should the export run as a nightly job?   # the question itself, never a title or "round 2 answer on ..."
    answers:
      - answer: nightly
        does: the job is built and runs at night
      - answer: on demand
        does: only the button is built, and the job row closes dropped
    default: on demand
    by: '2027-01-15'
```

## Promoting a later plan

A Quick sitting. Re-read the plan's Ground and Open questions, then re-check every row on master: open each named file and quote its line. Then `factory plan promote <project>/<plan>`, commit, push, `factory project sync --fetch true`. A "window opened" line in `factory read needs` starts it.
