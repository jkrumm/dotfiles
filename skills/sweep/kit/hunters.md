# Hunters of the narrow and wide forms

Eight named hunts, each a question for `sweep.js` in hunt mode. Pass the array as `hunters`; `known` holds what earlier rounds found. Each question names the record it reads, and the records are listed in brief.md section Records: agents read files, never a server.

- Compute-wins is the first hunt of every run; the others follow as the repo needs them.
- A second round gets new ids with the suffix `-r2` (sweep step 4).
- STOP RULE: the fresh agent is asked before the first empty round counts; two empty rounds in a row stop the hunt.

```json
[
  {
    "id": "compute-wins",
    "start": "@DIR@/snapshot/steps.jsonl and @DIR@/snapshot/transcripts/",
    "question": "COMPUTE WINS, the first hunt of every run. Read the recorded agent steps in @DIR@/snapshot/steps.jsonl for this repo, and the transcripts in @DIR@/snapshot/transcripts/ for the same repo, and find where agents waited for CPU, RAM or compute: steps whose seconds rose while the host load at their start was over 36, runs killed or retried for memory, checks run more than once per push, builds that repeat work a cache could hold. Rank each cause by compute seconds saved per day, then by risk (high, medium, low). For each, name the smallest change in this repo that removes it, with file and line, and the before figure from the records. Say what the records cannot show."
  },
  {
    "id": "tool-calls",
    "start": "@DIR@/snapshot/steps.jsonl",
    "question": "TOOL CALL WINS. From @DIR@/snapshot/steps.jsonl take the tool calls whose repo is this one and sum the seconds agents waited, by kind of call (shell command, file read, search, edit, subagent, test or build, a lock, the network). Name the three kinds with the most waited seconds, with the median and the 90th percentile of each. For each, find in this repo the code or setting that makes it slow, with file and line, and name the smallest change that would make that kind 10x faster, and the kinds no change here reaches. Measure from the file; no number, no theory."
  },
  {
    "id": "bad-conditions",
    "start": "the app's telemetry.md under @DIR@/out/tenx/",
    "question": "BAD CONDITIONS. For each runtime path of this app that the telemetry in the app's telemetry.md under @DIR@/out/tenx/ shows as slow, find how it behaves under four bad conditions: a huge account (a loop or a query over every row), a slow network (a request with no timeout, a chain of requests one after another), an old device (work on the main thread, a large bundle or payload), a dropped connection (a request that is not resumed, or retried without a bound). Name the worst path under each condition, with file and line. Any runtime win you propose is tested under all four: say which of them it still fails, and by what measure."
  },
  {
    "id": "eval-history",
    "start": "@DIR@/snapshot/transcripts/",
    "question": "EVAL FROM HISTORY. In @DIR@/snapshot/transcripts/, find the failure that comes back in the most sessions on this repo: a step an agent repeated wrongly, an AGENTS.md or skill line it misread, a tool error it routed around. Count sessions, not runs, and name the transcript files as evidence. Then write the eval case in the form this repo's evals take (read its evals/ first; if it has none, say so): the input, the files it needs, the check that fails on the real failure. Do not run the case here: its replay is the first step of the row, to confirm it still fails as in real use. Name the prompt, skill, tool or AGENTS.md line that the fix would change."
  },
  {
    "id": "queue-cleanup",
    "start": "@DIR@/snapshot/issues.jsonl",
    "question": "QUEUE CLEANUP. Read every open Issue and pull request of this repo in @DIR@/snapshot/issues.jsonl against the code at the sha and the commits since it was opened. Class each as fixed (the code now does it; name the commit), duplicate (name the other), stale (no human touch and its code is gone), too small, out of scope, or keep. Leave alone any with a last human touch in the last 7 days. For each close, one line of reason with file and line, and whether a reopen is cheap. Close nothing here: the supervisor closes after the owner's answer, with the totals and the twenty least sure among them."
  },
  {
    "id": "test-purge",
    "start": "@DIR@/snapshot/ci-runs.jsonl",
    "question": "TEST PURGE. From @DIR@/snapshot/ci-runs.jsonl take this repo's failed runs of the last 30 days. A test that failed in a real pull request or push and was then fixed by a change to code, not to the test, caught a mistake: list those as keep, by file and title. For the other tests of this repo, classify each as trim (repeats what the types prove, or asserts a mock) or delete (cannot fail, tests the framework, checks that a removed feature is gone). Name every test by file and title, never by line alone. Give the baseline: test seconds and CI wall seconds per push, and the failures of the 30 days that named no failing test. Do not run the suite here: the ten flake runs are the acceptance of a row, on a CI step host, not on the mini."
  },
  {
    "id": "ci-half",
    "start": "@DIR@/snapshot/ci-runs.jsonl",
    "question": "CI HALF. From @DIR@/snapshot/ci-runs.jsonl, this repo's workflows of the last 30 days: the wall seconds of each push, and the job that sets its critical path. For each change that would cut that path (split a job, run jobs in parallel, reuse one install or cache, drop a step that repeats another, run a check only when its input changed), write one line: the job, the before seconds, the after seconds estimated from the records, the 30-day hours saved (median wall seconds times pushes), and the risk of merging. The target is half the wall time; a quarter is the stretch. A move to another CI platform is spend: list it for the owner and do not propose it as a row. Do not run CI."
  },
  {
    "id": "stop-rule",
    "start": "@DIR@/snapshot/",
    "question": "STOP RULE. You are a fresh agent with no earlier context. The known list holds what earlier rounds found in this repo. Read the records named in brief.md section Records (files under @DIR@/snapshot/) and this repo's code, and name at most three costs, waits or bugs that the known list does not hold: file and line, and a figure from a record. If you find none, answer 'nothing worth shipping' and say in one sentence what you checked."
  }
]
```
