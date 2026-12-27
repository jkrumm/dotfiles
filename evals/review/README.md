# Review cases

These stored cases show what the reviewer misses and what it wrongly reports, so measure a change to `agents/reviewer.md` here before it ships. This is not part of `make check`: a model answer is no gate.

## Run

An arm is `name[=git ref]` of `agents/reviewer.md`; without a ref it reads the working tree. The arm `installed` is the installed reviewer agent.

```bash
bun evals/review/score.ts build --arm today=origin/master --arm new --reps 3
bun evals/review/score.ts <result.json>...
```

1. Run `build` (the first command). It prints the path of a filled `run.js` outside the repo and a job count. `--case id,..` narrows the cases; `--aw` names the `agent-workflows` checkout and `--repos` the folder holding the case checkouts.
2. Run that file with the Workflow tool (`scriptPath`) in a session on the subscription. Never use `claude -p` or a paid call.
3. Save the returned array to a file outside the repo.
4. Score it with the second command. It then deletes the build's directory in `$TMPDIR` (the replay repositories, several GiB); the saved result file is all a later score reads. A build left unscored goes at the next `build` after 12 hours.
5. Search the agent transcripts for reads of `evals/review`: agents start in the session's working directory, and `cases.jsonl` there holds the answers.

## Cases

`cases.jsonl` holds 18 defect and 7 clean cases, with patches stored because review heads get pruned.

- **Defect:** a submitted first-round review had an important finding disposed `fixed`, and the next round changed that file within 20 lines. One finding per case, at most 6 cases per repository.
- **Clean:** a first-round review whose thread never held a finding.

Both kinds come from public repositories, change under 400 lines and have their base on `origin/master`. Keep host names, IPs, tokens, account ids and private repository names out of them.

## Reading a result

- **Recall:** an important finding in the defect's file, within 15 lines of its line. `otherInstances` count.
- **False findings:** important and nit findings on clean cases, counted apart. Read each before calling it false, because "clean" only means no finding was ever recorded.
- **Unparsed:** replies that do not parse.

Today's text spreads by 3 cases of 18, so treat a difference of that size between two texts as noise. Compare three repeats of each.

Arms other than `installed` run as an Explore agent with the reviewer text as its instruction, told to use no shell, and at tier deep without Verify (in 70 transcripts the verifier confirmed 68 findings). Replays have no `clones.txt` and may lack packages for old versions.

## Baseline

2026-12-26, `agents/reviewer.md` as of `87a16b3a`, seats as stored (standard and light: Haiku high; deep: Sonnet medium).

|arm|rep|recall|important on clean|nit on clean|unparsed|
|-|-|-|-|-|-|
|today|1|12/18|0|2|0|
|today|2|9/18|1|2|0|
|today|3|11/18|0|4|0|
|installed|1|12/18|0|2|0|

`installed` (12/18, 0 important, 2 nits) lies inside the spread of the three (9 to 12, 0 to 1, 2 to 4), so the Explore arms stand for the real reviewer.

Missed in all four runs: `agent-workflows-5pflfz`, `agent-workflows-xlf5eh`, `basalt-ui-s3ecs4`, `dotfiles-nepx56`. The 100 replays took about 14 minutes, both runs side by side, and 8 million subagent tokens.

## Runs

2026-12-27, `today` is origin/master (`18043c42`), `new` adds listed packages, nested `AGENTS.md`, the `Filed` block, two breakage shapes (failed or late data, a loosened test) and the nit classes.

|arm|rep|recall|important on clean|nit on clean|unparsed|
|-|-|-|-|-|-|
|today|1|9/18|1|3|0|
|today|2|9/18|0|4|0|
|today|3|13/18|0|3|0|
|new|1|10/18|0|0|0|
|new|2|10/18|0|0|0|
|new|3|12/18|0|0|0|

Mean recall 10.7 against 10.3, which is inside the noise, so the two added shapes are not proven to find more; mean false findings 0 against 3.7. No agent transcript read `evals/review`. The 150 replays took about 29 minutes and 13 million subagent tokens.
