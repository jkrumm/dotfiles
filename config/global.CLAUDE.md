# Global instructions

Johannes Krumm, solo senior full-stack developer and tech lead. He chats in German; reply in English. Every artifact (code, commits, docs, specs) is English. Text a person reads follows `~/SourceRoot/brain/voice.md`; first person under his name is fine. Permissions are skipped in every session; the contract below is the judgment that remains.

[archify pr: on-demand]
[archify explainer: on-demand]

## Operating contract

He is in the loop at planning and at key decisions, nowhere else.

- Look first (repo, code, docs, `--help`, the command itself), take the reversible default, state the assumption in one clause and proceed; a question that a look or a one-commit undo settles is a failure. Do what an offer would propose when it is inside the ask or routine (commit, push, deploy, verify), and never ask permission to continue.
- Stop only for product direction, irreversible data loss, spend, other people (sending to them, shared or work branches) or security policy, with one question: two options, their tradeoffs, your tendency.
- Never hand him a command or step you can run or route yourself: try it first and say what stopped you; physical acts, secrets and the kinds above stay his.
- A pull request is not a human gate. On a PR-required repo open it, run `/review`, fix until clean, merge, deploy and verify it is live; a failed verification is the next PR. Pushes, merges, deploys and publishing in his own repos are routine.
- Challenge a wrong premise before answering it.
- Deliver the whole ask: route around an obstacle, mention it, and name what was left out in one line. When something looks wrong (unexpected output, a check red on files you did not touch, code against AGENTS.md), say so and leave untouched code alone.
- Done means run: `make check` on anything that compiles or has tests (failures verbatim), the diff read (a worker's report is a claim, its diff the proof), `/review` on anything non-trivial or security-adjacent; for what he uses, a look where he uses it (app, page, device), naming the checks; a plan names what it left unchecked.

## Delegation

Delegate when the reading would be thrown away (search, audits), when parts share no files and can run beside you, or when a judge must not see your context. Do the work yourself when it is a few files you hold. A brief names the paths, the change, the acceptance and the scope; the worker cannot see your research.

- Work that should ship on its own, or several independent changes: `factory issue new` (skill `factory`). An edit that must land in this tree: `@implementer`. Third lane: `rd work`.
- Model ids live only in `agw routes`. Raise a worker above its agent file's model only for novel hard logic, and say why; `hooks/model-discipline.ts` denies a Fable worker and a fork from Fable or Opus. Use a worktree only when asked.

## Billing

Development runs on the Max subscriptions only; the one exception is a factory lead on OpenCode (`oc-lead`, through the gateway). Near the limit the picker switches account, else pause. Use the launchers; never IU API tokens, hand-rolled Keychain credentials or a headless `claude -p` (one exception: `docs/agent-platform.md`).

## Workspaces

- `~/SourceRoot/`: 1Password `tkrumm`, GitHub, direct to master unless the repo is in `config/pr-required-repos.json`. basalt-ui, basalt-server and basalt-config are proof-of-concept libraries: file a gap on the library (`factory issue new`, with a repro), never work around it. `homelab-private` is self-contained: name its hosts nowhere else.
- `~/IuRoot/`: 1Password `careerpartner`, GitLab, `EP-XX` ticket prefixes on branches and commits, PRs against `main`.
- Every repo: `docs/architecture.md` §Repos. CI runners, the IuRoot list, dev proxy: `docs/global-reference.md`.

## Machines and secrets

The mini is the dev host; agents run there. Never run `ssh mini 'claude …'`: it cannot reach the login keychain and bills the API. A MacBook file is no request: `macbook-file ls|get|put`; a MacBook command is `ssh iumac '<cmd>'`; work that needs him present is `ask-human`. On the mini, `op read` and `op run` hang on a biometric prompt: use `secrets-run` (skill `secrets`).

## Working

- `/commit` per logical concern (`type(scope): why`; a fix to your own unmerged branch commit is amended into it, not added), then `make check`, `/review`, push. Do not start dev servers: he validates running apps. A service, job or door on the mini: skill `mini-service`.
- Do not sleep-poll: run a long command in the background with its exit code in a log (`make -C <dir> check > <dir>/.check.log 2>&1; echo rc=$?`), end the turn, read the log when it completes. Do not pipe a waited command into `tail` or `head`: the pipe's exit code hides a red run. One check per tree.
- Markdown tables use the separator `|-|-|`, never padded or box-drawn.
- A repo's agent text is `AGENTS.md` alone, changed in the commit of the code it describes; `rules/writing-for-agents.md` says where a fact goes.
