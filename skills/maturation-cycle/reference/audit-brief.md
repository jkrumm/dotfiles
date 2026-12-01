# The audit brief

One agent per area. Cut the list to what the system has, split an area that is too big, and add one for what the user
doubts that no row covers.

| Area | What it asks |
|-|-|
| Domain model and language | Is each domain one that owns something, or a bag? Words with two meanings. Tables, columns and ports never used, or one mechanism twice. |
| Wiring | Use cases, composition root, adapters, settings. Duplicate runners and clients, pass-through modules, scaffolding of finished rollouts, settings nobody sets. |
| Reads and KPIs | Who consumes each read. What code acts on each KPI. Which KPIs count the same events. A trend that is its denominator. |
| Self-improvement loops | What each loop files, how it ended, whether a number moved afterwards, whether it refiles the same finding, which detectors overlap. |
| Agent surface | What an agent is given and refused: prompts, CLI help, refusals and what each tells it, hand-typed values the server already holds, notes people send to steer, hooks, `AGENTS.md`. |
| Delegated judgment | Every model call: what is decided by code before it, what a model failure looks like to the caller, the prompt and schema, calls to merge or delete, the replay check. |
| Documents | A map with sizes, overlap by topic, what is stale, what is history in the reading path, the reader's first page. |

## The brief

Fill the angle brackets; the rest goes to every agent unchanged. The agent cannot see this session.

```text
Audit one area of <repo> at <absolute path>, commit <sha>: <area>.
Questions: <the area's questions, made specific to this system, numbered>.
Start at: <paths>.

The owner's doubts, word for word: <quotes, or "none for this area">.

Live numbers are files in <snapshot dir>: <name: what it holds, window, when taken>. Read them; do not guess a
figure you can take from them.

Contract:
- Read-only. Change nothing in the repo and run no build, test or deploy; reading, searching, git log and the
  system's read commands are fine. State what you ran.
- Static-analyser findings are leads. Confirm each before you build on it.
- Every finding carries evidence: file and line, or the command and the number.
- Propose deletions and merges only, no new mechanism, layer or framework. A defect that needs new code is
  reported as a defect.
- Each proposal is one pull request that ships and reverts alone.
- Mark what you did not confirm "unverified". A short true report beats a complete guessed one.

Report, written to <cycle folder>/audit-<area>.md:
1. Summary: the ranked findings, by simplification gained against risk.
2. Answers to the numbered questions.
3. Per finding: what is there (evidence); the change; what must not change; risk and size (S, M, L).
4. The proposals in an order where each ships alone.
5. Could not check.

Reply with the report's path and a ranked summary of at most 2,000 characters, not the report.
```

If a read-only agent cannot write its report file, its reply is the report and you write the file. Keep the snapshot
files outside the repo when they hold private data.
