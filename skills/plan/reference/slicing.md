# Plan: steps 6 to 8

Reference for [SKILL.md](../SKILL.md): slice the work into rows, seat each row, order the rows for throughput. Read it
when no owner question is left. The kinds table is in [kinds.md](kinds.md), the concerns to walk before read-back in
[concerns.md](concerns.md).

## 6. Slice

1. **Spikes and prefactors first.** Each spike's facts carry a result-to-consequence table that the rows after it obey,
   so a result never needs a correction row. A Mechanical sitting with a pilot adds a row that folds the pilot's findings
   into the guide before the other rows. A Program lands the independent fixes first plus one `read` row (`measures: <the figure, one line>`) for
   "How we will know" and lists what is left; cutovers follow it.
2. **Vertical slices** that each change something a check can see.
3. **Each row against the light checklist.** `factory plan check <file>` prints one line per row that misses the checklist, naming the seat it starts on and the items it misses (`row pg-away-drill: starts on the lead row, misses check`):
   `paths` (one to five files named in `what` or `change`; a row naming more stays on the lead seat and is not split to reach the light seat in a repo before its throughput slot cuts have landed), `check` (a command in backticks in `acceptance`),
   `choice` (no open choice in `change` or `decided`), `not` (a `not` that names the row doing the rest) and
   `scope` (no migration, security or public-surface word anywhere in the facts, a file name like `MIGRATING.md`
   included). Read the lines before you land. The verb reads words, not truth, so per row: one repo; open each named file
   and quote `file:line` in `what`; check each acceptance command from its target in the Makefile or package.json, or from its `--help`: never run a test suite or a build to check a line (a cheap read or search may run), and say per line why it is red today from what you read: a check the code already passes, a search that also finds the row's own file, or a result that needs a release, a later day or a live service proves nothing (a figure from telemetry is a baseline in `why`); the expected value comes from the
   filing, not from the code. Two rows naming one file merge or get an edge. A row that fails says why in one line. A row that says every page, file or caller lists them in `what` or names the search that finds them.
4. **At most about ten files a row,** counted as what it will touch, not what it names: 22.5 % of rows of that size drew a
   fix, against 1.6 % at one or two. A version bump that one commit must make is the exception; the row says so.
5. **No row whose output is a plan, a Spec or a choice.** That is this sitting's work.
6. **Cut to the repo's merge price,** read from the packet's `mergePrice` (`factory plan context --repo <r>`): ship via,
   the fast-check budget, the slot length, CI runs per merge, the merge window, `places` (leads it takes at once),
   `landedPerDay` and `daysAhead` (its open Issues over that rate). **Bundle only where the repo's merge binds:** CI
   runs per merge above 1.5, a window wait whose p90 is above 30 minutes, or `daysAhead` above 1 takes rows under an hour
   that touch one area as one row. Judge by the packet of the day, never by the repo's name. Anywhere else rows stay
   light-sized. Never split rows to chase the light seat in a repo before the throughput track's slot cuts have landed
   there (lens G12, owner-neutral). Rows that edit one hot file (a registry, a lockfile, a budget) merge or get an edge.
7. **Templates for known shapes:** `library-release`, `expand-contract`, `cutover`, `read` (a measurement after its
   build). `factory plan new <repo>/<plan> --name <one to three words> --outcome <one sentence> --template <name> --var k=v` writes them in the folder form; fill each `<...>`; the `read` template writes `measures`, which a build row never carries (a plan's progress counts build rows only). Once plan.md is there, `--name`, `--outcome` and `--about` are refused.
   The server files folder rows, so they stay in the folder: do not also copy them into `docs/plan.yaml`, since a key in
   both layouts is a plan error.
8. **Coverage before the check:** every friction in Ground and every recorded decision maps to a row, an in-session edit,
   an Errand or a later plan.
9. **Draft per track** at Program size: one Sonnet drafter per track gets the row format, the checklist, the decisions,
   the stub keys for rows of other plans and its memos, and writes `rows-<track>.yaml` in scratch; the sitting merges
   them, adds edges between rows that edit one hot file, and checks the merged home file. Give every drafter the
   planned keys of all tracks up front: drafters left alone invent keys for each other's rows (9 December: three edges
   pointed at keys no track wrote). Drafters that open the files
   find traps the memos miss (7 December: a deploy that restarts a stopped job, a registry line that must follow its job).
   Give each drafter a scratch `docs/plan/<slug>/` folder: `factory plan check` refuses a lone row file. Say "one repo a
   row, also for its last wiring step", ask each drafter which of its rows is a read row and what its `measures` says, and which of its outputs no row uses (19 December: two rows
   reached into a second repo, and no row mounted six finished parts in the app). Send a correction back to the drafter
   that wrote the row; it keeps its reading. A private home with rows in public repos takes keys without the private
   repo's name, since public rows cite them in `not`.
10. **A row that builds a page carries the look and the bar.** Its `change` names the bands between the shell header
    and the content and what sits in each (controls, tabs, title), the text of a card or the columns of a table; its
    `acceptance` is the shot round on real data with no P1 open on the page, from the detector and the reviewer. A
    "Known findings" list is where a finding inside a third-party part goes, never an exit for the page's own. The
    first Draw page landed with 8 P1 open under a polish row that only asked for the round, and the owner called it
    "slopped out" two days later (argo/draw, 2026-12-21).
11. **A row that builds a shared part** names its first user (the page and its file) and draws that page's scene in
    the library with that page's longest real text, its largest count and its empty state. Its acceptance is that scene
    at 1800 and 390. A part with no first user is not cut yet. Building the part, using it on the first page and spreading
    it to the rest are three rows. The spread row lists its files or the search that finds them.
12. **Attack the change before you land.** A reader who confirms the finding does not see wrong steps. For every row that deletes, changes a stored value or a shared interface, touches a running service, or starts above light, a fresh subagent gets the row and the repo and tries to prove that a small model building it as written goes wrong. It answers four questions with file and line: does each finding in `what` have a step in `change` that names its file, and is each range called dead, repeated or copied so in full; who else reads the changed thing, searched by name in the other repos too; which test keeps the case of each deleted test, and is a test to delete named by its title, never by a line alone (lines move before the build); is each acceptance line red today and met after the change, and does it or a step touch what runs now. Rows of one chain go to one attacker, across repos: most faults lie between two rows. Correct the row; a long correction is read once more.

## 7. Seat each row

Rows are light-sized by the checklist; the seat follows from what step 6 printed. Most rows file with no `seat`.

| Seat | When |
|-|-|
| none (light by checklist) | the checklist passes |
| `{role: light, moveUp: true}` | a mechanical sweep proven by a check |
| none (lead) | the default for a row that fails the checklist |
| `{role: lead, moveUp: true}` | you doubt the lead row finishes it alone; or it deletes data, drops a copy, changes auth or a safety contract, or changes what the public sees, whatever the checklist says |
| `{tier: opus, why: "..."}` | a shape later rows build on, or novel hard logic; `why` is one sentence, "Seat: opus because ..." |

Size is no reason for opus: sharpen or split first. **At most one row in ten on opus,** a sentence each. The summary line of
`factory plan check` counts seats for the whole plan (`seats: N rows: light N, lead N, opus N`) and warns above one in ten; put the count in the read-back.

## 8. Order for throughput

- **`after` only where a row uses another's output;** `needs` where a dropped blocker must hold the dependent.
- **Rows run side by side, and each leaves the product working.** Rows that touch different parts have no `after` edge between
  them. In a plan that releases together, any row may be the one an urgent fix releases with, so each row must work when it
  lands: a part the owner cannot use yet stays hidden (a switch off, no link to it) until the plan's last row.
- **A page waits for the part's first use, never for its spread.** A row that waits for a spread row is moved to the
  first use.
- **Width at landing.** Aim for at least one per repo
  touched and two for a one-repo plan, so no lane idles while a chain waits.
- **Spread across repos.** Merge windows run in parallel across repos, one repo's do not.
- **Hold each repo's rows against what it takes.** More ready rows than the packet's `places` only queue, and
  `daysAhead` plus the plan's rows over `landedPerDay` is when its last row lands: say that day in the read-back. Where
  it is later than he wants, move work that is not the repo's own (a consumer's page, a tool, docs) to its repo, and
  order the rows other repos wait on first. A library's consumers take one bump a day: put what they need in one release.
- **Lane caps.** More ready rows in one capped lane (`browser`, `ui`, `snapshot`, `host`) than its cap only queue; the
  caps are in the packet's `mergePrice.lanes`.
- **Cross-repo homes.** Every row names its `repo`; a row without one files in the plan's home. A plan is not bound to a
  repo: rows land where the work is, and the dossier reads each repo. A plan whose rows mostly land in one repo lives
  there. A program across repos lives in its driver's repo (the library, for a release). A public repo's plan never names
  a private one, so such a program lives in a private home.
- **Release gates.** `gates: [{release: <pkg>@<range>}]` waits out the three-day release-age cooldown. Write it in a folder
  row: `docs/plan.yaml` cannot say it.
- **Rank, not prio.** The plan takes a place on the slate with his words as the reason; `prio` only orders rows inside
  the plan.
  `factory plan rank` <!-- cli-refs: ignore --> is not live; until it exists: write the place and his words in the
  plan's head comment.
- **Later plans.** `factory plan new --later` waits for a window (`--window YYYY-MM[..YYYY-MM]`) or an event (`--when <words>`), or for a plan (`--after <project>/<plan>`). Its rows are filed by `factory plan promote`, not before. An initiative file (`docs/roadmap/<slug>.md`) names the plans toward one outcome.
- **Dated work is a date wait** (`not_before`), never a row that starts early to wait. A row near a dated event in
  Ground carries one.
- **No soak before a clear change** (his ruling, 9 December): a cleanup, retirement, rewrite or deletion files as soon as
  its inputs exist, with a proof step inside the row (a test item through the new path, no traffic in the logs). Time
  waits only for `read` rows, release-age cooldowns and deprecation windows for leads in flight.
- **Visibility and existence.** `gh repo view <owner>/<repo> --json visibility` for the home and each repo a row names. A
  repo that does not exist yet is created in the sitting, or its rows wait forever.
- **Held rows on the path.** `factory plan show <repo> --all` for every plan a row waits on: a row held on a cancelled
  Issue blocks its whole chain without a sign (7 December: one held row stopped Argo's 28-row v3 cutover). Fix the edge in
  the sitting.
- **Factory core rows** (filing, admission, edges, the brief) are dated after his return when he will be away.
- **Work repos hear his words only;** their rows park while he is away.
