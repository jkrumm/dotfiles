# Plan: steps 9 to 11

Reference for [SKILL.md](../SKILL.md): show the plan on one page, read it back, land it, record the sitting. Read it when
the rows are drafted. Draft them in `docs/plan/<slug>/` (`factory plan check docs/plan` proves it).

## 9. The plan page

One factory Report per Program or Mechanical sitting, written for reading, not for code. Quick and Feature need none.

1. Copy `~/.software-factory/current/apps/console/templates/plan-page.html` into the sitting's scratch folder. Keep its
   sections and their order, replace every example, keep the style block. The rules are in its head comment.
2. Fill it:
   - **Verdict** in two lines: what this plan makes true, for whom.
   - **The order as a picture:** the SVG of `factory plan graph <scratch plan file>`, pasted whole into the figure. One
     lane per repo, a card per row by starting seat, the longest chain heavy, gates as clocks, free rows dotted.
   - **How we will know:** three to five numbers, today and target.
   - **Decisions:** his answers quoted with the date; this plan's with their reason; pre-answers with their dates.
   - **Beyond:** taken, later, declined.
   - **Rows as cards:** key, repo, seat, paths, check, after, the exhibit it builds to.
   - **Exhibits:** each look he chose, lettered, a picture as a `data:` URL.
   - **Appetite and bounds:** what the Queue Manager may re-cut without him.
3. File it:
   `factory artifact new --repo <home> --title "Plan: <name>: <outcome>" --content @plan-page.html --content-format html --plan <project>/<plan> --comments-within 72`
   (`--plan` files it with its plan, landed or not; without `--comments-within` the page is on no list of his; it holds
   nothing). Its link, `/artifacts/<id>` on the Console, stands in your answer.
4. **Exhibits reach their rows.** A row names its exhibit in `facts` (artifact and letter) and says in words what it
   shows. Once a row has an Issue, `factory artifact link <artifact> --issue <n>` lets its lead read it.

**His annotations are the next round.** In a chat they arrive as messages; in a tab read the page before each answer to
him. Read them with `factory artifact show <artifact>`, answer each with
`factory artifact annotation-reply <artifact> <annotation> --disposition applied|deferred|declined --note "..."`, then
`factory artifact revise <artifact> --content @plan-page.html --note "what changed"`.

**His marks on a page this sitting built are the same round.** In a chat they arrive as messages. In a tab, `factory mark hold --repo <r>` makes the factory type them into this terminal as one note instead of filing an Issue; read `factory mark list --repo <r> --state open` and answer each with `factory mark reply` as above; the marker leaves his page at the reply. Report annotations stay as they are.

## 10. Read-back and land

Walk the [concerns](concerns.md) first. The read-back in chat starts with the line `Plan: <name> · about <projects> · <outcome>` (a later plan adds `· later <window or when>`), the outcome in his words where he gave them, then one table (key, title, repo, seat, paths, check,
after), then the decisions, pre-answers, appetite, the count of his questions, the opus count and the width at landing.
He confirms the outcome line, then answers "land" or corrects.

**In a chat** the read-back is one such question, ending with the word Asked: the plan in at most eight lines with a link to more, options "Land it" and "Change it". Land it, or any words of agreement, is land. In place of steps 1 to 4 below:
write `plan.md` (`name`, `about`, `outcome`, and `release: together` on a feature plan of one product) and the rows into `$FACTORY_THREAD_DIR/<slug>/`, check them with
`factory plan put <project>/<plan> --folder <dir> --dry-run`, then land with
`FACTORY_MESSAGE=<n> factory plan put <project>/<plan> --folder <dir>`, `<n>` the message in which he agreed. It commits,
pushes, syncs and prints what started. Step 6 is not yours there: `factory gate answer` and `factory artifact verdict` are
refused to a chat's agent, so give him the link and list the verdict as still open.

1. **Write the plan.** `factory plan new <repo>/<slug> --name "<one to three words>" --outcome "<one sentence: what is true when it is done>" [--about <project> ...] [--later [--window <months>] [--when <words>] [--after <project>/<plan> ...]]` writes docs/plan/<slug>/plan.md with `name`, `about` (each project the plan builds rows in; default the project the plan lives in) and `outcome`; a hand-written plan.md carries the same three keys, and `factory plan check` warns on a plan with open rows that lacks one. A plan that builds features of one product (up to about 15 rows) also gets `release: together` by hand: `plan new` does not write it (SKILL.md §One release for a feature plan). A plan.md from this example passes `factory plan check`:

```markdown
---
product: <project>
name: <one to three words>
about:
  - <project>
outcome: <one sentence: what is true when it is done>
title: <the plan's title>
release: together
---

<Why this plan, in the owner's words, and what is out of scope.>
```

Rows are one file each in the folder `docs/plan/<slug>/` (`plan.md` frontmatter, one file per row).
2. `factory plan check docs/plan` exits 0.
3. **Commit and push,** or open the home repo's pull request. A change that is plan files and Markdown only goes straight
   to master after the check, also where the repo requires pull requests (the owner's, 2026-12-06).
4. `factory project sync --fetch true`, then `factory plan show <repo>` for each repo with rows.
5. Link the exhibits of the rows that now have an Issue (step 9).
6. **Record the verdicts you took.** Run `factory read needs`. For every open gate or Spec his words in this sitting
   settled, record it there now: `factory gate answer <gate> --answer "<the answer>" --note "<his words>"`, or
   `factory artifact verdict <artifact> --verdict <looks_good|with_notes|changes> --note "<his words>"` on his word. A row written from his notes
   does not end the wait: the Issue behind it stays held. Then close each referral to planning from the same read: `factory team take --referral <key> --member planning` when a row of this plan carries it, else `factory team decline --referral <key> --member planning --reason "<why>"`.

For a plan with `release: together`, the read-back also says in one line that it ships once, after its last row: "Ships once: one full test run and one release after row <last>." Done when the plan reads back as written and you print:

`Landed: N rows in R repos, K start light, O on opus, W filable now, horizon H days`

`Verdicts: gate_<n> "<answer>", artifact_<id> <outcome>; referral_<key> taken|declined; decided and still open: none`

The second line is the landing check: it names every open gate, Spec or referral this sitting decided. One that is decided and not
recorded is listed as still open with why, and the sitting is not done until he or you record it.

K and O come from `factory plan check`, W from `factory plan show`, H from `factory read roadmap`. Rows of a later plan are not in W.

## 11. After

- **The log.** Append one entry to `~/.local/state/plan/log.md`: level, minutes, his questions, rows, what the skill
  missed. It is a file the sitting writes, not an event.
- **A lesson about this skill** is an edit to the skill in the same week, never an Issue.
- **The 14-day numbers,** read for each repo of the plan; the next sitting on the product opens with them:
  - his follow-ups: `factory read follow-ups --repo <r> --days 14 --format json`
  - light share and handovers: `factory plan context --repo <r>` (`seats.lightShare`, `handovers`)
  - first-pass share, factory-wide: `factory read seats --days 14 --format json` (`seats.rows[].firstPassRate`)
