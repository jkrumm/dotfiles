# Standing orders (@TAG@)

Read this file again at every step; the newest order stands at the end and wins. The supervisor appends, with the time (local, never UTC).

1. **The owner is not asked during the run.** Questions go into your report with a default; go on with everything that does not hang on them.
2. **One workflow at a time per session.** Agents make no `factory` and no `gh` call (`load-wait.sh` and its one read excepted). A session makes single reads, never repeated after a timeout.
3. **Model:** `model: 'opus', effort: 'medium'` in every agent() call. A call without a model runs on the subagent default, which is smaller.
4. **Accounts, in this order:** <FILL>. Hold a 5-hour window at 80 % (70 % on an account the leads need): start nothing new, finish, land, write resume.md, end the turn.
   At 96 % of a week the supervisor starts you fresh on the next account. No session triggers a reset.
5. **Stop finding when the queue is full:** the supervisor writes "no new rows" here when the open rows pass what the factory closes in two days.
6. **resume.md** in out/<part>/ is current at every step: landed keys, drafts, runIds, next step. A fresh session must be able to go on from it alone.
7. **When you are done:** report.md, remove your worktrees, end the terminal. An idle session holds about 300 MB that the leads need.
