---
name: factory
description: "Filing sessions only (the orchestrator, a planning session, the owner's): file an Issue (`factory issue new`), choose its lead's seat, plan several dependent Issues (`docs/plan.yaml` rows or `--after` edges), follow them, rework a chain (seats, edges), and report friction with the factory (`factory signal file`). Use when work should ship on its own, when the user says issue, queue, plan, after, chain, seat or factory, or when a factory command refused or surprised you. Not for a factory lead (its brief covers it), nor for an edit this session must land itself (`@implementer`)."
---

# The factory, from any session

If this session is a factory lead (`FACTORY_SESSION` is set), stop here: your token cannot file. Your brief says what to do: `factory signal file` for follow-up work, `docs/plan.yaml` rows for ordered work.

This page is for filing sessions. The factory takes an Issue for one repo and its lead builds, reviews, deploys and verifies it. The CLI is the contract:
`factory issue schema` for filing, `factory <verb> --help` for the rest. Read them before a flag;
this page holds only what the help cannot decide for you.

## Which repo, which lane

- **One Issue, one repo: the repo whose files change.** Work this session found for another repo goes to that repo
  (`factory issue new --repo rollhook …`, `--repo vps …`), never to this session's repo, never to software-factory unless the factory's
  own code changes, and never to another session to file for you.
- An edit that must land in this session's live tree is `@implementer`, not an Issue.
- The lead cannot see this session: the facts carry the ask, the why, exact paths, scope limits and any research done.

## Decide before you file

Settle every open point in this session before `factory issue new`: look, decide, or ask the owner here while he is in the room. The lead can only guess at what this session left open.

Read the rows back to the owner (title, `decided` lines, open points) and file once he has answered. File at once only inside a direction he already gave. Filing mid-conversation drew a rework on 24 % of hand-filed Issues.

- Write each settled choice into the facts as a `decided` line, with its reason and whose it is. A direction the owner gave is quoted with his words and the date: the lead reads a quote as his.
- Write what is out of scope as `not`, naming the Issue or row that does it.
- Leave to the lead what only the code can answer, and say so in `change`.
- `--checkpoint gate` is the one way to hold a chain for the owner: a product gate, rare.
- File what can be built. An Issue whose output is a plan, a Spec, a concept or a choice is planning left undone here: a lead works it with less than this session knows, and its chain waits for it. What only running code can answer is a spike: its facts say what it measures and what each result means for the next row. A `Replan: <project>` Issue is the factory's own repair of a held plan, never a way to plan.
- Give `--after` only where the Issue needs another Issue's output or the owner's answer. A row that could start today gets no edge (`--alone`), even when its chain sits behind a gate.

## The seat

File no seat. The factory seats the Issue itself: the light row (haiku, high) when its rule names the Issue, else the lead row
(sonnet, high), and a light lead that struggles is moved up. A filed seat always wins, so naming one switches that off.

| Seat | File it when | Per started Issue, 7 days to 2026-11-30 |
|-|-|-|
| none | the default, also for a large feature whose facts carry exact paths and acceptance. Example: "add `--json` to `factory read seats`, paths and acceptance in the brief" | lead row 2.84 dollars, 36 min; light row 0.41 dollars, 20 min |
| `{"role":"lead","moveUp":true}` | you doubt the lead row finishes it alone; it starts on the lead row and a struggling lead hands over to opus. Example: "a refactor across a shared module with flaky tests" | |
| `{"tier":"opus","effort":"high"}` | a design other rows build on, or novel hard logic where a wrong first attempt is costly to undo. Example: "the seat record schema three later rows read", with `Seat: opus because ...` in the facts | 33.05 dollars, 334 min |

A mechanical sweep the light rule would not name (one pattern over many files, proven by a check) files `{"role":"light","moveUp":true}`.

- Size is no reason for opus. When a row looks too hard for the lead row, first sharpen its facts or split it.
- Opus-seated Issues are about a third of the spend. Say why in the
  facts, one sentence (`Seat: opus because ...`).
- In a plan each row gets its own answer, never one seat for the whole plan: the foundation row may need opus, the rows that
  build on it rarely do.
- Figures now: `factory read seats`. The seat an open Issue will start on: `factory issue show <id>` (`leadSeat`).

## One Issue, a few, or a plan

| Shape | How |
|-|-|
| One change | `factory issue new --repo <repo> --title <title> --facts @file.json` |
| A few changes with an order | file the first, then the next with `--after <id>` (`609` or `issue_609`); `--after` names only open Issues |
| A program of rows in one repo, or rows waiting on another repo | rows in that repo's `docs/plan.yaml`, pushed to its default branch; the factory files each row when its `after` rows closed. Format: software-factory's `docs/plan.md` |

One change per row. A row that names more than about ten files is split: such Issues drew a fix 22.5 % of the time, against 1.6 % at one or two files. Dated work is filed with `--not-before <time>`, or `not_before` on a plan row, never as an Issue that starts early to wait.

Size a row to what its repo's merge costs. Every row pays one CI run inside a merge window that takes one pull request at a time, plus a rebase when master moved (weatherorb, 2026-11-22: 16 minutes of CI a merge, so about 90 merges a day at best; its Issues took 27 working minutes and 3.3 hours to close). Work under an hour, or rows that all edit one shared file (a budget, a registry, a lockfile, a plan), go into one row.

Give every filing a `--key` when a retry could run it twice. State every edge you know when filing.

## Follow and change

- `factory issue list`, `factory read chain` (what blocks what), `factory issue show <id>`. Nothing polls: the factory wakes a
  lead (`factory issue defer`), and the owner reads Needs you.
- An edge was wrong: `factory plan after` / `factory plan unafter` on the open Issue. A plan row: edit the row
  and push.
- A note to a running lead: `factory issue note <id> <text>`.
- A filed Issue is corrected with `factory issue amend <id> --set <key>=<value> --reason "..."` (or `--facts @file`), never by a restating note, never by closing and filing again.

## Rework a chain

Asked to optimise a chain, a queue or its seats:

1. `factory read chain --format json`: every open Issue and unfiled plan row with its seat, its state and what blocks it.
2. Seats: hold each not-started node with a filed seat against the table in "The seat". Lower an Issue with
   `factory issue seat <id> --role lead` (refused once a lead started; `--tier`/`--effort` name a row-less seat); for an
   unfiled row, edit or delete its `seat` in that repo's `docs/plan.yaml` and push.
3. Edges: an `after` stays only where the node needs the other's output. `factory plan unafter --issue <id> --after <id>`
   frees an Issue; a row loses the entry in `docs/plan.yaml`.
4. Report one table: node, seat before and after, edge removed, and why for each node left on opus.

## When the factory surprises you

A refusal you could not predict from `--help`, a hidden limit, an id format, a wrong state: report it once with
`factory signal file --from agent:<this-repo> --repo software-factory --title "<what happened>" --text "<command, answer, what you expected>"`. Triage merges duplicates
into one Issue. Do not file the Issue yourself, and do not work around it silently.
