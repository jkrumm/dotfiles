# Plan: steps 0 to 5

Reference for [SKILL.md](../SKILL.md): size the sitting, build the dossier, reconcile, think beyond his words, run the
rounds, pre-answer. Steps 6 to 11 (slice, seat, order, the plan page, land, after) are one rule each in SKILL.md.

## 0. Size the sitting

Pick the lowest level the ask fits. Move up when step 2 finds contradictions or when round 1 leaves a long frontier of owner questions.

| Level | When | Gathering | His time | Yield |
|-|-|-|-|-|
| **Quick** | one to three rows inside a direction he gave; a hand filing | the packet only | 0 to 3 questions, under 10 min | 1 to 3 rows |
| **Feature** | one product or repo, one destination | packet, up to 3 Explore (Haiku) to locate, the four Beyond generators (Sonnet) | 1 to 3 rounds, about 25 min | 5 to 15 rows |
| **Program** | three or more repos, a library and its consumers, a new area, or a migration | packet per repo, 4 to 10 judging subagents (Sonnet, one per seam), one `agw research` | 2 to 3 rounds, 45 to 90 min | 15 to 60 rows |
| **Mechanical** | the same change across many repos (a dependency, a pattern) | packet per repo, one Explore sweep with counts, the library's migration notes | one round, about 10 min | one row per repo, split where a repo is large |
| **Lenses** | the subject is the system itself across five or more seams, or he called a plan shallow | none: recommend `/lenses` with a one-line reason; run it only on his word | | |

Models: **locate** with Explore (Haiku); **judge** with Sonnet subagents; **decide** yourself. A fact outside the repos is
`/research` (agw, API credits). A plan page of Program size gets one GPT critique (`astra`) before he reads it.

## 1. Dossier, before the first question

Start the reads the moment the skill loads; he can talk while they run.

1. **The packet.** `factory plan context --repo <r>` <!-- cli-refs: ignore --> (one per repo touched). Until it exists, the reads it
   bundles: `factory read project-setup <r>`, `factory read project-page <r>`, `factory plan show <r>`,
   `factory issue list --repo <r>`, `factory read chain`, `factory read fix-follow --days 14`, `factory read seats`,
   `factory read test-failures --repo <r>`, `factory read pulse`; leads' `Decided:` and `Idea:` lines and his later
   words come from `factory issue show` of the repo's recent Issues, the vault pages and the repo's own docs. The packet gives: the kind facts, the
   merge price, open and unfiled work with roots of every wait, holds and drains, handovers by class, seats and their
   cost, red steps, the product's production lamp, library pins and consumers, his later words, leads' `Decided:` and
   `Idea:` lines, `roadmap.md` Later and Declined.
2. **The kind.** Derive it; never ask it. From `project.yaml` and the packet: a product (deploy targets with users, telemetry), a library (a published package with consumers), service or infra (`deploy.mode: make` to a host), brain or config (`deploy.mode: none`), the factory itself (software-factory, agent-workflows), a work repo (no `project.yaml`, or `work: true`); a repo can be two. The kinds table with each kind's checks and traps is not in this reference yet; until it is, take them from the repo's AGENTS.md.
3. **The repo.** `AGENTS.md`, `DESIGN.md`, decision records and concept docs that touch the direction (Explore locates,
   you read the few that decide).
4. **His words.** Vault pages and Issue notes on this subject; earlier `plan.md` decisions; Declined ideas.
5. **Users and numbers** (products with users): `agw hdx` for the services, the product's analytics read-only.
6. **Outside facts:** versions, APIs, analogues. Never from memory: `/research` or `agw web read`.
7. **Judging subagents** (Program level): one Sonnet subagent per seam with an exact question and a 600-word cap,
   writing to `~/.local/state/plan/<slug>/`. Their memos are scratch: fold what holds into Ground with its source;
   never commit them to the vault.

Ground ends with one line: "Ground: N facts, M premises re-checked on master, K contradictions."

## 2. Reconcile

Before round 1, list where two sources disagree (three seams putting one door in three places). Settle each by a read,
or make it a question with both readings. Never carry a contradiction into rows.

## 3. Beyond (Feature and Program)

Four generators in parallel, fresh contexts, Ground attached, eight candidates each with evidence:

- **Pre-mortem:** "Three weeks after this shipped he stopped using it, or files fixes daily. Why? One line each, tied to a
  file, a figure or his words."
- **Analogues:** "The two or three best products for this job, open source first. Which of their settings and sections
  has this plan no row for? Quote their names."
- **His words:** "What did he ask for after earlier builds here that a plan could have asked before? What did he say he
  wants that nobody built?"
- **Users:** "Where do users do something this plan does not expect?" (skip with a line when the product has no users)

Triage each survivor: **gap** (his destination fails without it, a revert undoes it: decide it, list it in the Decided
block), **extension** or **cut** (the Beyond block, at most three and two), **fog** (plan.md), **elsewhere** (that repo's
Later). Extensions recommended "in" add at most 30 % to his appetite; "ambitious" lifts it to 60 %, "tight" to one item.
An idea in Declined comes back only with new evidence.

## 4. Rounds

Map the decision tree, compute the frontier, route every node:

| Node | Goes to |
|-|-|
| a fact in the repos, the record, telemetry or a library | a read or subagent; into Ground with its source |
| a fact outside | `/research`; into Ground, cited |
| a fact only he holds | him, marked "Fact:" |
| a choice a revert undoes | you; the Decided block |
| destination, appetite, a no-go, product direction, spend, a public release, other people, security policy | him, with a recommendation |
| a look | him, with an exhibit of two or three variants made now (a mock, a screenshot pair) |
| his hands (an export, a login, a physical step) | an Errand done during the sitting |
| what only running code can answer | a spike row whose facts carry a result-to-consequence table |

The round, in his chat:

> **Round N.** Reply "yes" to take every ➡, or name the number and your answer.
> 1. **<Topic>.** <question, one sentence>. ➡ <recommended answer, worded so "yes" accepts it>. (<evidence in a clause>)
> …
> **Beyond what you asked:** <table: idea, evidence, cost in rows, ➡ in/cut/later>
> **Decided by this plan; say no to any:** <one line each, whose and why>

No cap on owner questions a round (his ruling, 6 December): ask the whole frontier, grouped by topic, numbered, each with a
recommended answer so "yes" takes all; usually one to three rounds. Report the count in the read-back. A vague word in his ask ("stable", "nice") becomes a
question with two concrete readings. Before asking, check the plan's decisions (§ Decided of `plan.md`, or the head comment of
`docs/plan.yaml`) and the other sittings, as below: never ask what another tab just settled.

**The ledger and the other sittings.** Planning sessions and members share one record and talk freely (his ruling, 6
December). Every sitting keeps `~/.local/state/plan/<slug>/ledger.md`, one line per entry, updated after every round:

- `Ask: <the ask, one line> · Level: <level> · Repos: <list> · Step: <number>` (the first line, kept current)
- `Decided <date> <whose>: <choice>` (his answers quoted, yours marked "this plan's")
- `Open: <question>` (a point still unsettled, with the repo it concerns)
- `Asked <sitting>: <question> → <answer>`

Before you put a question to him: read the other ledgers (`ls ~/.local/state/plan/*/ledger.md`). If one settles it, take
its answer and cite it. If a sitting that touches the same repo or area is running, find it with `rd agents` (its name
ends in `plan-<slug>`), ask it with `rd say <agent> "<question>"`, and read the answer with `rd read <agent>`. Only
what none of them holds goes to him. A sitting that settles a point another one lists as Open says so by `rd say`.

## 5. Pre-answers

Before the frontier closes, list every point where a row would later wait for him: a pick, a look, a verdict, hands. Each
gets an answer now, a default with a date ("if no word by 20 December, the factory takes A"), or an Errand done now. An
owner gate without a default stays only for product direction.
