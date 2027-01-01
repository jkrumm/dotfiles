# Which suites `make check` runs

`make check` skips a suite whose recorded inputs are unchanged since a green run of it (`scripts/check-select.py`,
called by `scripts/check-run.sh` and, for the Linux suites, `scripts/check-linux.sh`). `ALL=1` or `CI` runs every suite, and so does a suite with no record, a record
older than 14 days, a red last run, or a place in `CHECK_ALWAYS` (Makefile: suites that read outside the repo or
walk it through git's index).

## What is compared

A record lists the files a suite read and the directories it listed, taken from access times. The digest of a suite
covers the content of those files, the suite's part of the Makefile and the two check scripts, and the entry names of every listed
directory and of every input's parent directories: a test for existence leaves no access time, so a file added or
removed beside an input selects the suite.

The suite's part of the Makefile (`Slicer`) is its rule, its prerequisites, every target it calls through make, and the
variables any of these refers to. For every suite it also holds what make acts on while it parses (`$(shell)`
assignments, conditionals, `define`, `export`) and the rules `check`, `check-linux` and `check-linux-step`. The lists
`CHECK_SERIAL` and `CHECK_SLOW` and comment lines outside recipes count for nothing. The whole file counts:

- for every suite, when the Makefile holds something the slicer cannot read: `eval`, `call`, `include`, a pattern or
  double-colon rule, a computed name, a bare `export`;
- for one suite, when its recipe calls a target the slicer cannot name or reads the Makefile;
- for the suites in `WHOLE_MAKEFILE`, whose scripts read the real Makefile. Make's own read hides theirs from the access
  times, so `make makefile-readers-test` fails on a test file that names a Makefile and is not classified there.

The store is `check-record/` in the repo's common git dir, shared by all worktrees: `<suite>.json` (the record),
`green/<suite>/<digest>` (content that ran green), `skips.log`, `last-full.json`, `logs/`.

## The nightly run

`com.jkrumm.check-record` (02:30, mini; `make check-record` runs it now without the signal, `SUITES="a-test b-test"` for some) runs
every suite one at a time under `nice` in a private clone of the main checkout's HEAD
(`~/.local/state/dotfiles-check/clone`), so no other process moves an access time. It renews the records, stamps the
green suites and files one signal when a suite is red. A red suite keeps its previous record, widened by the files and directories its red run read (a red
run stops early and reads less, so its own record is never stored). An input the suite begins to read enters the record at the first nightly
run that reaches it, red or green. A red run stops early and may not reach it, so such an input waits for a green night. A red suite loses every green stamp, so the next check of any content runs
it and stamps it when green. With no previous record it runs in every check until a green nightly run. A record that stays
red for 14 days ages out the same way.
It is a **selection fault** when `make check` skipped that suite in the last 24 hours on the content its red run failed on, or its old record would skip it
on this content (a skip of older content, green then, is no fault): add the missing input to the digest or put the suite in `CHECK_ALWAYS`.
A suite that is green when rerun alone in the same clone points at a wall-time limit too tight for the niced run on a
shared host; a limit only has to tell a hang from a slow run. Green only in the main checkout can still be a missing
input.

## What a record cannot see

Access times do not say who read. Another process that reads the clone while a suite runs (a file scanner on a loaded
Mac) widens that record, which only selects the suite more often. A test that asserts on a selection cuts its records
to what its suites can read (`READS` in `scripts/check-select.test.py`).

A Makefile variable whose name the caller's environment also holds reaches every recipe's environment; the slicer knows
only the common names (`PATH`, `HOME`, …). A file read for the first time because of an edit is in the record only after the next nightly run. A tool outside
the repo that changes (a `brew upgrade`) selects nothing. A test for existence in a directory the suite reads
nothing from is not covered. The nightly run finds each of these.
