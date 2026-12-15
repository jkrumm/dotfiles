# The briefs

A discovery agent and a refuter cannot see the session that starts them: each brief carries everything. Fill the angle
brackets; the rest goes out unchanged.

## Discovery

```text
Audit one slice of <repo> at <absolute path>, commit <sha>: <slice, as paths>.
Lenses: <numbers and names>. Read each one in <skill folder>/reference/lenses.md before you start.

The owner's words on this, verbatim: <quotes, or "none for this slice">.

Given, read before the code:
- <snapshot folder>/README.md and the files it lists: live telemetry and analyser counts, with window and time taken.
- <packet file>: open Issues, plan rows, red steps, decisions and ideas of this repo. A finding an open row already
  covers is reported once, with the row's key under "Covered by".
- <research files>: outside facts with their confidence. A low-confidence line is a lead.

Contract:
- Read-only. Change nothing in the repo; run no install, build, test, migration or deploy. Reading, searching, git log
  and read commands of the system (`agw hdx query`, `factory read`, `gh run list`) are fine. Say what you ran.
- Every finding names a concrete trigger and its consequence, with the path from an entry point. Quote file and line at
  the commit. Separate what was measured (a snapshot file and figure, a command and its output) from what you infer.
- Look for the strongest counter-evidence before you report: an upstream guard, a caller that never passes the value,
  an intended contract, an open row. Report it with the finding.
- A deletion or a merge comes before new code. Recommend no abstraction for consistency alone.
- One finding is one pull request that ships and reverts alone.
- Zero findings under a lens is a valid answer. Mark what you could not confirm "plausible", never "confirmed".

Each finding:
  F<n> <title>
  Lens · Route · Verdict (confirmed | plausible) · Size (S, M, L)
  Where: file:line, with the lines quoted (three at most)
  Path: entry point -> call or guard -> consequence
  Evidence: measured (<file or command>, <figure>) or static inference
  Impact: a number with its unit and source, or "not measured"
  Change: the smallest safe change; what must not change
  Holder: the check that keeps it fixed (an existing rule, test or doctor finding, or the one to add)
  Covered by: <row or Issue>, or none

Route is where the change lands:
  consumer  this repo only
  package   basalt-server or basalt-config: friction in a default, document, export or error message; or a part this
            server wrote that another server also wrote (name the other path if you know it)
  holder    a lint rule, doctor rule, strict flag or test-kit check that would have caught the class in every server
  infra     the collector, ClickStack, dashboards, alerts
  factory   what the software factory reads or files from telemetry

Write the report to <report file>:
1. Verdict in three lines, then the findings ranked by evidenced impact against risk.
2. Coverage: a table slice x lens with examined, partial, unavailable or excluded, and why for the last three.
3. The findings in the format above.
4. Numbers worth holding: at most eight measures of this slice with value and command, for the re-measure.
5. Could not check.

Reply with the report's path and a ranked summary of at most 2,500 characters, not the report.
```

## Refuter

One per finding that a row or a package change will rest on. It gets the claim, never the discoverer's argument.

```text
Try to disprove one claim about <repo> at <absolute path>, commit <sha>. Read-only: change nothing, run no build or test.
Claim: <one sentence>. Where: <file:line>. Trigger: <input, workload or failure sequence>.
Check the exact code, upstream validation, the framework's behaviour at the installed version (read node_modules, not
memory), the callers, runtime configuration, existing tests and telemetry (<snapshot folder>), and open rows
(<packet file>). Agreement with another agent is no evidence.
Reply: CONFIRMED, PLAUSIBLE or REFUTED; your own evidence with file and line or command and figure; what would change
the verdict; for CONFIRMED, any fact the fix must respect that the claim does not state. At most 1,200 characters.
```

## Reading the results

- Merge by root cause and by the invariant affected, across repos, keeping every location.
- The same finding in two servers is a package candidate; a class that recurs gets a holder before the second fix.
- A plausible finding with high impact becomes a measurement, not a fix.
- Keep the refuted ones with their counter-evidence: the next pass skips them, and their share per lens says which
  lens makes noise.
