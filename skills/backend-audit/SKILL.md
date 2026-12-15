---
name: backend-audit
description: "Audit a Bun, Elysia and Effect server, or every server built on basalt-server, by lens: structure, Effect, errors, telemetry, API contract, data and performance, tests and CI, agent and CLI surface, package uptake. A telemetry snapshot, read-only discovery agents, a second reader per finding; each finding goes to the server, to basalt-server or to a holder (lint rule, doctor finding, test) as a plan row; a re-measure closes the loop. Use for a backend audit, anti-patterns, bottlenecks, telemetry gaps, shared improvements across backends. Only on the user's ask: it costs millions of tokens."
---

# Backend audit: snapshot, lenses, refute, route, re-measure

The audit answers two questions per finding: is it true, and where does the fix belong. A finding fixed in one server
and met again in the next is the failure this skill exists to stop, so every confirmed class ends in the package or in
a holder, a check that fails when the class returns. For one diff use /review, for dead code alone /analyze, for a
system that should shrink /maturation-cycle (its stance is removal only; this one may add to the package).

**Cost.** Say it before the first agent starts. The first fleet pass (13 repos, 19 discovery agents, 12 row drafters) read
about 9 million tokens in an hour of wall time and wrote about 115 rows; one server alone is two to four agents.

## Steps

1. **Frame.** Freeze each repo's commit (`git rev-parse --short HEAD`) and write the user's words down verbatim: the
   agents get them unparaphrased. Scratch is `~/.local/state/plan/<slug>/` with `snapshot/`, `packets/`, `audits/`;
   nothing of it enters a repo, and nothing live enters a public one.
2. **Snapshot before reading.** `scripts/snapshot.sh <scratch>/snapshot` (beside this file) writes the week's telemetry
   as raw files: requests, errors and latency per service, the operations with the most total time, error groups,
   resource attributes, logs by severity, the metric catalog, alerts and dashboards. Add per repo the analyser counts
   (`fallow dead-code|dupes|health --format json` on a `git archive` export) and the factory packet
   (`factory plan context --repo <r> --format plain --all`). A figure an agent can read is one it does not guess.
3. **Cut the slices.** A server under about 150 source files is one agent with every lens. A larger one is cut by app,
   then into two lens groups: code (1, 2, 3, 5, 6) and operations (4, 7, 9). A fleet adds four slices no server owns:
   the package itself, what the package makes servers emit against the snapshot, the collector and ClickStack, and the
   CLIs compared (lens 8). Write the matrix slice by lens down; a cell nobody examined is not a clean cell.
4. **Discover.** One agent per slice with the brief in [reference/brief.md](reference/brief.md) and the lenses in
   [reference/lenses.md](reference/lenses.md). An audit is judgment: raise the model above the worker default and put
   the reason into the call's description, which the model hook requires (`[opus: <reason>]`). The agents run in the
   background and each writes one report; its reply is a summary, the report is the output.
5. **Read every finding a second time.** The row drafter is the second reader: it gets the finding's key and source,
   opens each cited line at HEAD and tries to disprove it (an upstream guard, a fix already on master, an open row, a
   recorded decision) before it writes the row; what does not hold goes into a dropped list with the counter-evidence.
   For a claim that changes a public export or a safety rule, read the lines yourself or send the refuter brief, which
   carries the bare claim and none of the discoverer's argument. A plausible finding with a large claimed effect becomes
   a row whose first step is the measurement, with a table from result to next step.
6. **Route and merge** by root cause across repos, keeping every location:

   | Route | Lands as |
   |-|-|
   | consumer | a row in that repo |
   | package | a basalt-server row, then one adopt row per server behind the release (`after_needs: shipped`, a release gate). Friction in a default, document or error message is fixed whatever the count; a new part needs two servers that wrote it and one that adopts it |
   | holder | a basalt-server row for the lint rule, doctor rule, strict flag or test-kit check. Opt-in first: a server may allow it with a reason |
   | infra | a row in the repo that runs the collector and ClickStack |
   | factory | a software-factory row for what the factory reads or files from telemetry |

7. **File** through the /plan skill. Each row's facts carry the report, the finding, file and line, the commit read,
   "re-check each file and line before acting" and what must not change. Where the snapshot holds a figure, the
   acceptance names the same query and a number. One `read` row per program re-runs the snapshot after the last row.
8. **Loop.** After rows ship, run the snapshot again and compare each report's "numbers worth holding". A second pass
   goes only to cells that were partial or whose code changed. Count confirmed, plausible and refuted per lens in
   the plan log: a lens that mostly yields refuted findings is cut or rewritten here.

## Traps

- A figure in the brief is a premise, and an agent that finds it wrong should say so: write "the snapshot shows" or
  "an earlier note says", never a bare fact you did not measure in this sitting.
- Traffic is not users. Before judging a latency, split the callers (`user_agent.name`, the caller name of the token):
  screenshot runs, monitors and probes can be most of a service's requests, and a stream's lifetime is not a latency.

- An agent that may not run tests still wants timings: point it at records (`factory read test-failures`,
  `gh run list`), or it runs the suite on a host that other work shares.
- Span sums double-count parallel work, and source code says nothing about how often a path runs: frequency comes from
  the snapshot or is "not measured".
- An analyser's unused export is a lead. Check dynamic use, injection wiring and test-only callers before a delete.
- A server's installed package may be behind the checkout: judge a server against `node_modules/basalt-server`, and
  report the lag as its own finding.
