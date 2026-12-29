---
name: factory
allowed-tools: Bash(factory --help *)
description: "Filing sessions only (the orchestrator, a planning session, the owner's): file a single Issue (`factory issue new`) or a few ordered ones (`--after`), choose its lead's seat, follow them, rework a chain (seats, edges), and report friction with the factory (`factory signal file`). For a plan of rows run the /plan skill. Use when work should ship on its own, when the user says issue, queue, plan, after, chain, seat or factory, or when a factory command refused or surprised you. Not for a factory lead (its brief covers it), nor for an edit this session must land itself (`@implementer`)."
---

# The factory, from any session

In a lead session (`FACTORY_SESSION` is set) the brief's verbs rule, so stop here: `factory issue new` is the owner's and the orchestrator's, a lead files `factory signal file`.

The factory takes an Issue for one repo and its lead builds, reviews, deploys and verifies it. This page holds only what the help cannot decide for you: read `factory issue schema` before filing and a verb's `--help` before a flag. The verbs, live:

!`factory --help 2>&1 || echo "factory is not on this machine"`

## Which repo, which lane

- **One Issue, one repo: the repo whose files change.** Work this session found for another repo goes to that repo
  (`factory issue new --repo rollhook …`, `--repo vps …`), never to this session's repo, never to software-factory unless the factory's
  own code changes, and never to another session to file for you.
- An edit that must land in this session's live tree is `@implementer`, not an Issue.
- The lead cannot see this session: the facts carry the ask, the why, exact paths, scope limits and any research done.

## Decide before you file

- Settle every open point before `factory issue new`: look, decide, or ask the owner while he is in the room, and read the rows back to him first. File only on his answer to that read-back, and at once if he asks for it; while he is still testing, designing or adding to the ask, hold the draft in the session and file it once.
- Write each choice as a `decided` line with its reason and whose it is (a direction he gave, quoted with his words and the date). Write each out-of-scope item as `not`, naming the Issue or row that does it.
- Leave to the lead only what the code answers, and say so in `change`.
- More than one related change is a plan: run the /plan skill.

## The seat

File no seat. The factory seats the Issue itself: the light row (haiku, high) when its rule names the Issue, else the lead row
(sonnet, medium), and a light lead that struggles is moved up. A filed seat always wins, so naming one switches that off.

| Seat | File it when | Per started Issue, 7 days to 2026-11-30 |
|-|-|-|
| none | the default, also for a large feature whose facts carry exact paths and acceptance. Example: "add `--json` to `factory read seats`, paths and acceptance in the brief" | lead row 2.84 dollars, 36 min; light row 0.41 dollars, 20 min |
| `{"role":"lead","moveUp":true}` | you doubt the lead row finishes it alone; it starts on the lead row and a struggling lead hands over to opus. Example: "a refactor across a shared module with flaky tests" | |
| `{"tier":"opus","effort":"medium"}` | a design other rows build on, or novel hard logic where a wrong first attempt is costly to undo. Example: "the seat record schema three later rows read", with `Seat: opus because ...` in the facts | 33.05 dollars, 334 min |

A mechanical sweep the light rule would not name (one pattern over many files, proven by a check) files `{"role":"light","moveUp":true}`.

- Never file Sonnet at high: where Sonnet medium is not enough, Opus is the better step at a similar cost.
- Never file Opus at high: medium found the same facts for a fifth fewer tokens. Low saves nothing against medium.
- Sonnet medium holds where the facts name the paths and the mechanism. A cause still to be found, or a plan that must hold several distant places together, is the case for opus.
- Size is no reason for opus. When a row looks too hard for the lead row, first sharpen its facts or split it.
- Opus-seated Issues are about a third of the spend. Say why in the
  facts, one sentence (`Seat: opus because ...`).
- In a plan each row gets its own answer, never one seat for the whole plan: the foundation row may need opus, the rows that
  build on it rarely do.
- Figures now: `factory read seats`. An open Issue's `leadSeat` is the seat it will start on.

## One Issue, a few, or a plan

| Shape | How |
|-|-|
| One change | `factory issue new --repo <repo> --title <title> --facts @file.json` |
| A few changes with an order | file the first, then the next with `--after <id>` (`609` or `issue_609`) where it needs that Issue's output or the owner's answer; `--after` names only open Issues |
| A program of rows in one repo, or rows waiting on another repo | rows in that repo's `docs/plan.yaml` or plan folder `docs/plan/<plan>/`, pushed to its default branch; the factory files each row when its `after` rows closed. Format: software-factory's `docs/plan.md` |

One change per row. A row that names more than about ten files is split: such Issues drew a fix 22.5 % of the time, against 1.6 % at one or two files. Dated work is filed with `--not-before <time>`, or `not_before` on a plan row, never as an Issue that starts early to wait.

Cut a row to the light checklist (one repo, 1 to 5 paths, a check command, no open choice, not out of scope); bundle only where the repo's merge binds. `factory plan check` counts the seats and names each row that misses the checklist, with the seat it starts on.

Give every filing a `--key` when a retry could run it twice. State every edge you know when filing.

## The name

Give every filing `--name` (a plan row: `name:`): at most 60 characters, the thing or the effect, as pages show it. Good:
"Mail settings save on the phone". Bad: "fix(mail): apps/web/settings.tsx, three bugs". Without one the factory cuts it from
the title and says so; `factory issue name <id> "…"` changes it.

## After filing

Nothing polls: the factory wakes a waiting lead, and the owner reads Needs you. Correct a filed Issue by amending its facts, not with a restating note or by closing and filing again.

His marks on a running page (the toolbar on his dev door, Send) reach the factory by themselves: one note into the terminal that holds the repo (`factory mark hold --repo <repo>`, 12 hours, ended by `factory mark release --repo <repo>`), else one Issue per batch. File no Issue for marks yourself. Read a batch with `factory mark list --batch <id>` and answer each mark with `factory mark reply <id> --disposition applied|deferred|declined --note "<what is true now>"`: a clear detail is built and answered applied; a new page, screen or direction is answered deferred with the note "for the next sitting".

Asked to optimise a chain, a queue or its seats, read every open Issue and unfiled plan row with its seat, state and blockers, then:

1. Hold each not-started node with a filed seat against the table in "The seat" and lower it where the table says so; an unfiled row's `seat` is edited in its plan file (`docs/plan.yaml`, or the row's file in the folder) and pushed.
2. Keep an `after` edge only where the node needs the other's output; a plan row loses the entry in its plan file.
3. Report one table: node, seat before and after, edge removed, and why for each node left on opus.

## When the factory surprises you

A refusal you could not predict from `--help`, a hidden limit, an id format, a wrong state: report it once with `factory signal file --repo software-factory`, giving the command, the answer and what you expected. Triage merges duplicates, so do not file the Issue yourself, and do not work around it silently.
