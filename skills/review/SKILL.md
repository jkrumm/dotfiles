---
name: review
description: Code review via agw review v4 (prepare/submit host commands, no LLM in agw) with one reviewer agent on this session's Max. Rounds converge by disposition; `covered` proves a range was reviewed.
---

# Review

Args: `[scope (default uncommitted; head, <ref>, <a>..<b>) | --pr N | --branch B] [--min light|standard|deep] [--thread <key>]`. A bare `<ref>` means `merge-base(ref, HEAD)..HEAD`. `--pr` and `--branch` review a throwaway clone and exclude a scope. `--cwd` goes on `prepare`, `status`, `route` and `covered` only.

## Flow

1. **Prepare, start the reviewer and wait for its reply, in one script.** Run it with the REPL's `timeout: 600000`: the wait is inside it, and the default 30 seconds would stop it. (A `Poll` per wait rereads the whole context each time.) `--context` is always there: the intent (Issue, plan step, PR body) with its scope limits, which bound the reviewer's scope and duplication findings. Free text goes through `.env({...})`, never into the template. In a factory lead's session the script puts the Issue's filed lines ahead of yours: its facts and, for one filed from a signal, the signal's text. A failed read is written into the context and returned as `filedError`: report it. `flags` holds only what you were given, never an empty, undefined or invented value: `--scope`, `--thread`, `--min`, `--pr`, `--branch`.
   ```
   const flags = ['--scope', scope, '--thread', thread];
   let context = intent, filedError;
   const lead = /^lead-(\d+)-\d+$/.exec(await $`printf %s "$FACTORY_SESSION"`.text());
   if (lead) try {
     const { facts = [], triage = [] } = JSON.parse(await $`factory issue show ${lead[1]} --format json`.text());
     const signals = [...new Set(triage.map(t => t.text).filter(text => /\b(acceptance|decided|not):/i.test(text)))];
     const filed = [...signals, ...facts.filter(f => ['acceptance', 'decided', 'not'].includes(f.name)).map(f => `${f.name}:\n${f.value}`)];
     if (filed.length) context = ['## Filed', ...filed, '## Intent', intent].join('\n\n');
   } catch (error) {
     filedError = String(error.stderr || error.message).trim();
     context = ['## Filed', `Not read, factory issue show failed: ${filedError}`, '## Intent', intent].join('\n\n');
   }
   const p = JSON.parse(await $`set --; [ -n "$FACTORY_SESSION" ] && set -- --session "$FACTORY_SESSION"; agw review prepare --cwd "$(git rev-parse --show-toplevel)" ${flags} --account "$(claude-account account)" --context "$INTENT" "$@" --commit --format json`.env({INTENT: context}).text());
   const object = (text) => { try { const v = JSON.parse(text.slice(text.indexOf('{'), text.lastIndexOf('}') + 1)); return v && typeof v === 'object' ? v : null } catch { return null } };
   let rep = null, submit = null, waiting = false, noReply = false;
   if (p.status === 'ready') {
     rep = await tools.Agent({subagent_type: 'reviewer', description: 'Review', model: p.seat.model, effort: p.seat.effort, prompt: p.prompt});
     // Wait inside the script: the reply is read from the transcript every 5 s, for at most 480 s.
     const replyFile = `${p.jobDir}/reply.json`, deadline = Date.now() + 480_000;
     let reply = null, last = '', since = Date.now();
     while (Date.now() < deadline && !reply && !noReply) {
       await sleep(5000);
       await $`jq -rs '[.[] | select(.type=="assistant") | .message.content[]? | select(.type=="text").text] | last' ${rep.outputFile} > ${replyFile}`.nothrow();
       const line = JSON.parse(await $`jq -cs '[.[] | select(.type=="assistant")] | last' ${rep.outputFile} 2>/dev/null`.nothrow().text() || 'null');
       if (line?.message?.stop_reason !== 'end_turn') continue;
       reply = object(await file(replyFile).text());
       if (reply) break;
       if (JSON.stringify(line) !== last) { last = JSON.stringify(line); since = Date.now(); }
       else if (Date.now() - since >= 30_000) noReply = true;
     }
     if (reply) submit = await $`set --; [ -n "$FACTORY_SESSION" ] && set -- --session "$FACTORY_SESSION"; agw review submit ${p.jobId} --attempt 1 --reviewer ${rep.resolvedModel} "$@" --commit --format json < ${replyFile}`.nothrow();
     waiting = !reply && !noReply;
   }
   ({filedError, status: p.status, reason: p.reason, rule: p.rule, note: p.note, jobId: p.jobId, jobDir: p.jobDir, model: rep?.resolvedModel, waiting, noReply, submit: submit?.output})
   ```
2. **By `status`:**
   - `ready`: step 1's script started the reviewer and waited for its reply itself, with no `Poll`. `waiting: true` (no reply within 480 seconds): end the turn until the reviewer's completion notification arrives, then run step 3. `noReply: true` or a refused `submit`: step 3's refusal. Otherwise step 1 has submitted the reply, and its `submit` is the outcome. In OpenCode start the reviewer with the `subagent` tool, `agent: reviewer` and prepare's `prompt` verbatim, and ignore `seat`; then run step 3. No reviewer agent to call: report `needs-human`. A review you write yourself does not count.
   - `skipped`: nothing to review; report the `rule`.
   - `held`: report the `reason` and stop. Never lower the tier.
   - `needs-human`: three rounds in a row ended with an important finding. If they are plain fixes, fix and `dispose` each `fixed`, then prepare again on the thread: one verify round reads the fix. Refused or `needs-human` again: rethink the approach, then review the range on the thread `<thread>-redesign`.
   Report a `note` whatever the status: a REVIEW.md ignored as malformed means its sensitive globs are off, so fix it.
3. **Submit, in one script.** The reply goes from the reviewer's transcript into a file, never through your own typing. Step 1 has already submitted a reply it found: this script is for `waiting`, a second attempt and OpenCode.
   ```
   await $`jq -rs '[.[] | select(.type=="assistant") | .message.content[]? | select(.type=="text").text] | last' ${rep.outputFile} > ${p.jobDir}/reply.json`;
   await $`set --; [ -n "$FACTORY_SESSION" ] && set -- --session "$FACTORY_SESSION"; agw review submit ${p.jobId} --attempt 1 --reviewer ${rep.resolvedModel} "$@" --commit --format json < ${p.jobDir}/reply.json`
   ```
   `--reviewer` is the model that ran; without it `factory land` refuses. In OpenCode it is the `model` line of `~/.config/opencode/agent/reviewer.md`, and you write the reply to the file, byte for byte.
   `reply.json` is `null` or holds no JSON object while the reviewer still runs: wait for it and submit again with the same `--attempt`; start no second reviewer.
   Refused, or `noReply` (its reply held no JSON object): run the agent once more with the error appended (for `noReply`, say that the reply held no JSON object), wait for it as in step 2, submit as `--attempt 2`. Refused again: `needs-human`.
4. **Report** `outcome`, the findings by tag with `file:line`, criteria not met, and `stepBack` if set. No raw JSON.

## Fix loop

- `outcome: clean` ends the review: go on to land. Its nits get no commit, because every new commit needs another round; fix one only when a caller or user can hit the wrong result, or a document now says something false. A test title, a comment, a name, a duplicate or a size is no reason.
- `actionable`: check each `important` finding in the code, fix it, then `agw review dispose <jobId> <findingId> fixed|wrong|intentional|irrelevant [--reason '…'] --commit`; the last three need a reason you would defend. `pre-existing` never blocks. Then `/review` again on the same scope and thread: the next round reads only what changed.
- `stepBack` (round 3 with `important` left): reconsider the approach and report it. A plain fix still gets its verify round (step 2, `needs-human`); a verify round that does not hold ends the thread.

`agw review covered --cwd <dir> --range a..b --format json` says whether every commit of a range is reviewed. `status`, `cancel` and `stats`: `--help`.
