# The target table and the rows' ship

## The table

`Area | Today | After the cycle | Held by | Conditions | Row`

| Column | Rule |
|-|-|
| Today | A time target carries the host's 1-minute load and the tool versions of its run. The first baseline's 44 s, 76 s and 92 s were three loads and one Bun (1.4.5 where 1.4.4 was pinned). |
| After the cycle | One number, with its class: a line count says source, tests or documents. A source target met -400 by 6 lines while tests grew by 374, because the red-first rule adds a test to every defect and server row. |
| Held by | The test, check, probe or loop (path or command) that keeps the number. A size or time budget cannot read "none" or "snapshot": ship its check in the same row or set no target. A deleted copy may read "deleted". |
| Conditions | Required for a time target: load ceiling, tool versions, number of runs, where it is measured. A time target under host load goes in the review row only; two rows shipped "not met" on "at most 30 s at 1-minute load 10 or less in three runs" while the host's load was 19 to 67. A row's own line counts what it controls: steps removed, one named step's seconds in one run. |
| Row | The one row whose acceptance holds the number. |

Count by a job, not by a grep over a recipe layout: a "check-fast steps" count read 16, 11, 8 after the Makefile moved
steps to another recipe. Name the recipe by its job or drop the measure.

## The ship checklist

Each row's ship gives the review its numbers, so the review sums instead of reconstructing (the second review rebuilt the
map from git patch-id: 55 Issues listed 193 commits, 58 of them on master, the rest pre-rebase twins):

- the master commit hashes of the row, after the rebase;
- net lines by class, source, tests and documents, from `git show --no-renames --numstat`;
- each acceptance line met or not met, with the command that proved it;
- for an upstream cause, the signal id (a close with only "cause owner: X" leaves the target neither met nor handed over).

The factory's ship form has no field for these: write them in the `--met` lines and the ship note.

## The end commit

State it in the plan when the program is filed: a date, or the list of rows. A row added later (often by a not-met line)
goes in a "late rows" list with its author and the hours it moved the end commit (one row moved it by 15 hours).
