---
name: review
description: Code review via agw review v4 (prepare/submit host commands, no LLM in agw) with one reviewer agent on this session's Max. Rounds converge by disposition; `covered` proves a range was reviewed.
---

# Review

Args: `[scope (default uncommitted; head, <ref>, <a>..<b>) | --pr N | --branch B] [--min light|standard|deep] [--context '<intent>'] [--thread <key>]`. `--pr`/`--branch` review a throwaway clone and never touch the main checkout; they exclude a scope. The scope always goes to `agw review prepare` as `--scope <scope>`, never positional. `--thread` takes the thread key or the thread id `status` prints. `--cwd "$(git rev-parse --show-toplevel)"` goes on `prepare`, `status`, `route` and `covered` only; `submit`, `dispose` and `cancel` take a job id and answer `unknown flag --cwd`. A bare `<ref>` means `merge-base(ref, HEAD)..HEAD`, not the single commit.

## Flow

1. **Prepare:** `session=(); [ -n "$FACTORY_SESSION" ] && session=(--session "$FACTORY_SESSION"); agw review prepare --cwd "$(git rev-parse --show-toplevel)" [--scope <scope> | --pr N | --branch B] [--min …] [--context '…'] [--thread …] --account "$(claude-account account)" "${session[@]}" --commit --format json`. Always pass `--context` with the intent (the brief, plan step, PR body) and, when the session has them, the Issue's scope limits: what it owns, what it must not touch, and any duplication it states as intended. The reviewer reads them as bounds on scope and duplication findings. Without `--account` the ceiling is `unjudged`. `--session` is this session's own id (`$FACTORY_SESSION` in a factory session, Claude or OpenCode; the array drops the flag when unset): prepare records it as the change's author.
   From the REPL (`$` template), `${` is read as JS interpolation, so write `\${session[@]}`. Put every free-text value (`--context`, `--scope`, `--thread`) in `.env({...})` and reference it as `"$NAME"`, never inside the template. The REPL refuses a value that holds `$`: run that line in Bash. Keep the array: `${FACTORY_SESSION:+--session "$FACTORY_SESSION"}` stays one word in zsh.
   ```
   await $`session=(); [ -n "$FACTORY_SESSION" ] && session=(--session "$FACTORY_SESSION"); agw review prepare --cwd "$(git rev-parse --show-toplevel)" --account "$(claude-account account)" --context "$INTENT" "\${session[@]}" --commit --format json`.env({INTENT: intent})
   ```
2. **By `status`:**
   - `skipped`: tier none. Report the `rule`; nothing to review.
   - `held`: the ceiling or the deep cap. Report `reason`, never lower the tier, stop. The review waits; re-run later.
   - `needs-human`: the 4th round on the thread is refused. Step back (below), then review the range on the thread `<thread>-redesign` (`factory-<issue>-redesign`; after a land, `factory-<issue>-ship2-redesign`), so the redesign gets its own round count.
   - `ready`: Agent tool, `subagent_type: reviewer`, `model` = `seat.model`, `effort` = `seat.effort`, `prompt` = prepare's `prompt` verbatim, foreground.
   - `ready` in OpenCode (no Agent tool): the `subagent` tool with `agent: reviewer` and prepare's `prompt` verbatim. The rendered agent (`~/.config/opencode/agent/reviewer.md`, `make setup`) is read-only and fixes its own model; ignore `seat`, which names Claude's. Tier `deep` has no `review-verifier` there: the rendered agent keeps every `important` finding unverified (`votes` `0/1`) and says so. Never write the reply yourself, however clean the change looks: a review the author composes is a self-review: submitted with the author's `--session` and no `--reviewer` it is recorded `self`, and `covered` does not count it. No `reviewer` agent (the `subagent` tool lists none) or no `subagent` tool: stop and report `needs-human`, never submit.
3. **Submit the reply verbatim** (the subagent's, never your own), byte for byte, never shortened, reformatted or edited (a Wave 9 lesson). `--reviewer` is the model id of the subagent that ran, as its provider names it: the `resolvedModel` the Agent call reports (Claude), or the `model` line of `~/.config/opencode/agent/reviewer.md` (OpenCode). Never name a reviewer this session wrote itself. Without it the job is recorded `unknown` (`self` from the author's `--session`) and `covered` does not count it, so `factory land` refuses. Pass the same `--session` as prepare:
   ```
   session=(); [ -n "$FACTORY_SESSION" ] && session=(--session "$FACTORY_SESSION"); agw review submit <jobId> --attempt 1 --reviewer <model-id> "${session[@]}" --commit --format json <<'REVIEW_REPLY_EOF'
   <the agent's reply>
   REVIEW_REPLY_EOF
   ```
   From the REPL, write the reply to `replyFile` (`jobDir/reply.json`; `jobId` and `jobDir` are prepare's fields) with `write()` and redirect it into submit. The reply never enters the command line, so backticks and `${…}` in it are safe; no `.env()` value is needed for it:
   ```
   const replyFile = `${jobDir}/reply.json`; await write(replyFile, reply);
   await $`session=(); [ -n "$FACTORY_SESSION" ] && session=(--session "$FACTORY_SESSION"); agw review submit ${jobId} --attempt 1 --reviewer <model-id> "\${session[@]}" --commit --format json < ${replyFile}`;
   ```

   Refused (bad JSON, schema, `files` differs from stat.txt): run the agent once more with the error appended to the prompt, submit with `--attempt 2`. Refused again: stop, needs-human.
4. **Present REVIEW_OUTPUT v4** (`agw schema review`): `outcome` (`clean` / `actionable` / `needs-human`), `summary`, `tier` and `rule`, then `findings` by tag (`important`, `nit`, `pre-existing`) with `id`, `file:line`, `class`, `message`, `failureScenario`, `fix`, `votes`; `criteria` as a met / not-met / unclear table when present; `checked` when it explains a clean result; `stepBack` if set. Synthesize; don't echo raw JSON.

## Fix loop

Every finding gets a disposition. Fix it, then `agw review dispose <jobId> <findingId> fixed|wrong|intentional|irrelevant [--reason '…'] --commit`. `wrong`, `intentional` and `irrelevant` need a reason you would defend; `pre-existing` never blocks. Then re-run `/review` on the same scope (same thread: round 2 reviews only what changed since the last reviewed head). Clean: done.

- Round 3 with `important` left: `stepBack` is set. Stop fixing, reconsider the approach, report it.
- Round 4 is refused (`needs-human`).

## Status and coverage

- `agw review status --cwd <dir>` shows a running review and the newest jobs; with a `jobId` its thread findings.
- `agw review cancel <jobId> --commit` abandons a `prepared` job nobody will submit: an in-session one at once; a hidden one only if the factory has not started it.
- `agw review stats [--by tier|rule|prompt|repo] [--since <iso>]` has the ledger numbers: clean rate, findings, precision, anchoring, per reviewer prompt fingerprint.
- `agw review covered --cwd <dir> --range a..b --format json`: is every first-parent commit of the range reviewed at its required tier with no open important finding. `uncovered` lists the shas.

## What the gates cannot catch — check these yourself

A green run is not evidence of correctness. A four-round dashboard overhaul
passed typecheck, lint, the palette guard and 807 tests while drawing unmeasured
time as clean measured time; only the adversarial pass caught it. Two classes
recur, and neither is visible to any tool:

- **Comments that assert something false about the code they sit on.** Seen
  twice in one change: a 12-line block justifying a wrapper by describing
  behaviour the wrapped component did not have, and a docblock stating the exact
  opposite of its own function after a dependency upgrade widened an enum. Both
  would have misled the next reader into deleting a live guard as dead. When a
  comment makes a load-bearing factual claim — about a library's behaviour, a
  sibling module, or a threshold — **verify it against source**, not against
  plausibility.
- **Half-fixes reported as fixes.** A subagent's report is a claim. Findings that
  came back "fixed" included dead code no caller wired up, and the one example
  string the user had named by hand still present. Check the specific site named
  in the request, not the general area.

**For a subjective ask, demand a measurable acceptance criterion.** "Reduce the
text bloat" got measurably *worse* across two rounds — every pass added
explanatory prose while fixing something else — until the criterion became "count
user-visible words before and after". It then went down 10%. If the request
cannot be checked by a number or a named site, it will be reported as done
regardless of what happened.

**Consuming findings:** a finding may reference code outside the reviewed scope: verify it is in-scope before treating it as introduced by the change (`pre-existing` findings never block). Before claiming a finding is wrong, verify it in the actual code. Line numbers are validated at submit, so cite them as given.
