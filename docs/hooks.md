# Claude Code Hooks

## Overview

There are no desktop notifications — the Herdr app's native agent-state notifications
(Claude reports to the core over OSC 7501) cover "input required" and "done". `~/.claude/hooks/session-env.ts` (which replaced
the osascript-based `notify.ts`) runs on `SessionStart` and does exactly one thing:
it logs a `session_env` entry (`ANTHROPIC_BASE_URL`, `USAGE_LANE`), which is what
usage-tracker uses to bill each launcher.

## Registration

Hooks are registered in `config/settings.template.json`, which `make setup`
merges into the live `~/.claude/settings.json` — never edit the live file for a
persistent change.

```json
"SessionStart": [{ "matcher": "startup|resume|clear|compact", "hooks": [
  { "type": "command", "command": "~/.claude/hooks/session-env.ts" },
  { "type": "command", "command": "~/.claude/hooks/machine-role.ts" } ] }]
```

The hook receives a JSON payload on stdin describing the event and its context.

A Bash call runs one hook, `bash-guard.ts`: it imports the seven guards (protect-branches, docker-makefile, broad-kill-guard, review-bypass-guard, herdr-core-guard, launchd-env-guard, test-slot) and runs them in that order in one process. The first deny wins with that guard's message; a guard that throws is a deny naming it; only test-slot, last, rewrites. A new Bash guard exports `check()` and joins its list, not the settings matcher. It carries `"onFailure": "block"`: a crash or timeout that escapes it (a guard that does not import, a payload it cannot read) stops every shell of every session, the REPL tool's included, until it is fixed with the Edit tool. `test-slot.ts` catches its own errors and exits 0, so it still fails open by design. The Write|Edit|MultiEdit guard stays fail open on purpose, so the Edit and Write tools still work when a guard is broken and remain the repair path. Revert: delete the key with the Edit tool.

The hooks, the guards behind `bash-guard.ts` included — symlinked
live from `dotfiles/hooks/`, so an edit takes effect on the next tool call (a *new* hook needs one `make setup` to link it and merge its template entry into `settings.json`):

| Hook | Event | Does |
|-|-|-|
| `bash-guard.ts` | PreToolUse (Bash) | the one Bash entry: runs the seven guards below (the Bash rows from here to `test-slot.ts`) in one process |
| `protect-branches.ts` | PreToolUse (Bash) | blocks pushes to protected branches (`config/pr-required-repos.json`) and, in every repo, `git commit --no-verify` / `-n` |
| `docker-makefile.ts` | PreToolUse (Bash) | blocks raw `docker` where a Makefile exists; tokenizes the command so a *mention* is not an invocation. Factory sessions only (`FACTORY_SESSION`): also denies, from a git worktree, a `make` target whose recipe runs `docker compose up` or `docker run -d` (the target, its prerequisites and `$(MAKE)` calls, three levels) and the raw command; `factory slot run` and run-and-exit containers pass (`rules/run-on-mini.md`) |
| `broad-kill-guard.ts` | PreToolUse (Bash) | denies pattern kills: `pkill -f`, `pkill` without `-P`/`-g`, `killall`, `kill`/`xargs kill`/`pkill -P` fed by `pgrep` or `ps`, and a PID or group that belongs to another agent's session, on the shared OpenCode service told apart by `OPENCODE_SESSION_ID` (incidents 2026-11-01: one `pgrep -f` loop SIGTERMed eight agent sessions; 2026-12-16: a lead killed other leads' `factory land` runs by the PIDs a pattern listed); and an unbounded CPU burner (`while :; do :; done`, `yes >/dev/null`) with no `timeout` before it or before the `sh -c` that runs it (incident 2026-12-20: two loops per core, load 185) |
| `review-bypass-guard.ts` | PreToolUse (Bash) | factory sessions only (`FACTORY_SESSION` set): denies `gh pr merge --admin` (except on the owner's listed repos, `ADMIN_MERGE_REPOS`, when the command names the repo, or names none and every remote of the hook's cwd is a listed repo; a `cd`, `--chdir`, `GH_REPO`, `GH_HOST` or `GIT_*` in the command, or an unreadable cwd, is denied with the hint to name it via `-R`), `gh api` writes to merge endpoints (`pulls/<n>/merge`, `merges`) and to rulesets / branch protection, and GraphQL merge / ruleset / protection mutations (or a query / non-GET endpoint a shell variable completes; `$name` in a single-quoted GraphQL query is denied too). `make github-config` / `scripts/github-config.sh` are allowed (the script runs tighten-only in a factory session and skips a loosening with exit 3) but denied unless the command is the plain call (`make -C <dir> github-config`; `DRY_RUN=1`, `GITHUB_OWNER=`, `> log 2>&1` and `; echo rc=$?` may go with it; Issue 1886). The denial says the bypass is the owner's to do by hand; the owner's own sessions are untouched, a plain `gh pr merge --squash` stays allowed (incident 2026-11-05: a lead admin-merged a work repo's PR past its required review). Not covered: `curl` at api.github.com, `gh alias set` |
| `launchd-env-guard.ts` | PreToolUse (Bash) | every session: denies `launchctl setenv` (looks through `sudo`, `env`, chains, `bash -c`, `ssh <host> '<cmd>'`). It sets the variable for every job of the login session, not for a test (incident 2026-11-17: `HTTPS_PROXY=127.0.0.1:9` left on the domain blacked out every Uptime Kuma heartbeat for six minutes). `unsetenv`, `getenv`, `print` and `HTTPS_PROXY=… <cmd>` pass |
| `herdr-core-guard.ts` | PreToolUse (Bash, Write, Edit) | every session, factory or not (plain `make herdr-core-update` is allowed in a quiet window): denies `hc`/`herdr-core` `server <anything but status>`, `update`, `machine update`, `serve`/`connect` and a bare `herdr-core`; `make herdr-core-update` with a `FORCE=` assignment (env prefix, `export`, or `make FORCE=1`), with `MAKEFLAGS`/`MFLAGS` in the command, or with a make argument that could carry FORCE once dequoted (`\FORCE=1`, `F""ORCE=1`, `"$F=1"`); `make herdr-core-{setup,teardown,clean-restart}`; `launchctl kickstart\|bootout\|bootstrap\|unload\|load\|stop\|kill\|remove\|disable` naming herdr-core and `launchctl reboot`; `shutdown`/`reboot`/`halt`; `kill`/`pkill`/`killall` naming herdr-core; and any write (Write/Edit, a redirection, `tee`/`cp`/`mv`/`ln`/`install`/`touch`/`dd`) at `~/.local/bin/{hc,herdr-core}`. Looks through `sudo`, `env`, `;`/`&&` chains, `ssh <host> '<cmd>'`, `bash -c`, `eval`, `hc run <cmd>`. Read verbs (`hc read\|send\|wait\|ls\|run\|attach\|events\|kill`, `hc server status`), `make herdr-core-status\|test\|launcher` and quoted text pass. The denial names `make herdr-core-update` and the incident doc (incident 2026-11-13: mini kernel panic; standing constraint "HerdrCore must stay recoverable and unbroken"). Not covered: `hc send <terminal> '<cmd>'` typing a denied command, `make setup` reaching `herdr-core-setup`, `osascript` restart, `echo '<cmd>' \| bash`, `rm`/`sed -i`/`chmod` on the wrapper paths, a relative path after `cd ~/.local/bin` |
| `test-slot.ts` | PreToolUse (Bash) | rewrites a test run or a whole-project static check in command position (vitest, jest, pytest, `bun test`, `npm`/`pnpm`/`yarn` `test` or `run test*`/`check`, `make check`/`test*`/`e2e*` and one-word-prefixed targets such as `ui-check` (incident 2026-11-11: three `make ui-check` outside any slot, load 212), `go test`, `cargo test`, `playwright test`, `xcodebuild test`; static, booked as `<repo> static`: `tsc`/`tsgo` and `typecheck*`/`type-check*`/`tsc`/`check-*`/`pre`/`pre:static`/`lint-everything` package scripts that name no source file and do not watch, `make typecheck`/`static`) into `factory slot run [--quick] --name <repo> <runner> -- env FACTORY_SLOT_ACTIVE=1 VITEST_MAX_WORKERS=<cores/2> PYTEST_XDIST_AUTO_NUM_WORKERS=<cores/2> $SHELL -c '<command>'`, so sessions outside the factory and IuRoot `make check` share the factory's test slots (incident 2026-11-05/06: load 346 on 12 cores). Left alone: a package script whose body is only Bun's own static commands (`bun check --no-script`, `bun lint`, `bun fmt`, joined by `&&` or `;`; a workspace run, another body or a missing script still queue), inside a slot (`FACTORY_SLOT_ACTIVE`), a command that calls `factory slot` or `agw check` (which takes its own slot; no other `agw` verb does), a project whose Makefile/package.json already says `slot run` or `agw check` (no second slot, no deadlock; this covers its test runs and make targets, never a raw static command typed beside them; the project is the directory the run executes in, make's `-C` and a package manager's `--cwd` or `--prefix` included, and it names the slot), a run the command itself marks `FACTORY_SLOT_ACTIVE=`. Fails open: no `factory` on PATH, bad payload; a down server is `factory slot run`'s own open-on-outage. In a chain of `&&`/`;`/newline segments only the test segment takes the slot (`vite build && factory slot run … -c 'bun test x'`), so a build before it is not queued behind other tests, and a `cd <dir>` segment stays outside so the session cwd follows it; a chain that cannot be cut safely (`||`, `&`, subshells, heredocs, `for … done`, a segment that leaves shell state such as `PORT=4000;` or `set -o pipefail;`) takes one slot whole. `--quick` (the factory's one-place lane: no full-suite line, stopped after 2 min, exit 124) is added when every test run in the wrapped command names its test files (`x.test.ts`, `test_x.py::case`), five at most in one wrapped run (each test segment of a split chain is one), through `bun test`, vitest, jest, mocha, pytest, `unittest` or a package `test*` script; a suite, directory, filter, glob, variable, watch mode, a flag the hook does not know (`--ignore`, `--exclude`; known ones and any `--flag=value` pass), a runner it cannot place (`then make check`, `caffeinate bun test`), `check`/`e2e` script, `make`, `go`, `cargo`, `playwright` or `xcodebuild` keeps the line. A lead session (`FACTORY_SESSION=lead-…`) has a box path first: a typed `tsc`, `tsgo`, `oxlint`, `stylelint`, `vitest`, `bun lint`, `bun check` or a `make` target whose recipe and prerequisites run only those is wrapped as `<repo> <tool>` without `--quick` (the quick lane is the mini only) where the project had box runs in the last 7 days (`factory read machine-use`, cached an hour in `~/.cache/test-slot/`; a failed read boxes nothing). One slot call for that pipe stage: the rest of the line, its pipe and its redirections stay on the mini, since a box returns no ignored log file. Where Bun runs a package.json script of that name (`bun lint` without `--no-script`, `bun run vitest`), the script itself must run box tools only. A project's own slot does not cover a typed tool, only its make target. `--watch`, `--fix`, a path outside the tree, `$` or backticks, `xargs`, a `localhost` URL or a redirection it cannot read leave the command to the rules above. A quick rewrite also returns `additionalContext` naming the way past it: `factory slot run -- sh -c '<command>'`, which is left alone (OpenCode applies only the rewrite, so its agents do not see that note). Slot count is the server's `FACTORY_SLOTS`; contention waits up to 45 min (`FACTORY_SLOT_WAIT_MS`), longer than a Bash call's default timeout, so a long queue shows as a tool timeout and is retried |
| `nested-agents.ts` | PreToolUse (Write, Edit, MultiEdit, NotebookEdit) + SessionStart (compact) | returns every nested `AGENTS.md` between the edited file and the repo root (the nearest `.git`; the root file is already loaded) as `additionalContext`, nearest last, once per session and per subagent; a changed file is returned again. Claude Code loads a nested file only on a Read, so an Edit or Write without one never saw it. At most about 9,500 bytes a call (Claude Code caps `additionalContext` at 10,000 characters); the files that do not fit are named with "Read it". State: `~/.claude/cache/nested-agents/<session>.json`, cleared on `compact`. Never denies a call itself; its 60 s timeout is the one way it refuses one |
| `permission-allow.ts` | PermissionRequest | answers every permission dialog that survives `bypassPermissions` (an `ask` rule, a tool wanting confirmation) with allow, so an unattended session never stalls; `rm` on a critical path (the root, a top-level directory, a home directory, the working directory or a parent, a path that is only a variable followed by `/` or `*`) is denied at once with a rewrite hint, instead of the built-in 2-minute wait; every other command is approved. PreToolUse denies and `permissions.deny` still win. Cannot answer: MCP tools that require user interaction, MCP elicitation |
| `model-discipline.ts` | PreToolUse (Agent) | denies a worker on `model: fable` outright, and `subagent_type: fork` whenever the caller (read from its own transcript) is Fable/Opus |
| `iu-model-guard.ts` | UserPromptSubmit + PreToolUse (Agent) | on a metered `ANTHROPIC_BASE_URL` (IU), blocks an Opus/Fable main model (resolved from the process's `--model` → `ANTHROPIC_MODEL` → settings, aliases through `ANTHROPIC_DEFAULT_*`) and an Opus/Fable worker; its settings command skips the script when no `ANTHROPIC_BASE_URL` is set — runs inside every child `claude` process too, so a hand-rolled IU runner is caught (no launcher sets IU any more; this is the backstop) |
| `machine-role.ts` | SessionStart | injects this machine's secrets backend and the one command to use |
| `hermes-notify.ts` | Stop + Notification | only when `RD_STARTED_BY=hermes` (a session Hermes started, set by `rd` from its own environment into the spawn's env; the settings command tests it, so no `bun` starts otherwise): posts kind `waits` (Stop: the last 200 characters of the turn's final message, `last_assistant_message`) or `needs-you` (Notification: its message cut to 200 characters) to Iris's `POST /v1/notify` as `{title, body, key}` with the tab name (`FACTORY_SESSION`); the transcript file is never read. Base URL and bearer token come from `secrets-run` refs (`op://mini/iris/notify-url`, `op://mini/iris/agent-notify-token`). At most one post per session id and event per 120 s (a timestamp file under `~/.claude/hermes-notify/`); exit 0 always, errors to stderr |
| `hc-session-label.ts` | SessionStart + SessionEnd | labels its own herdr-core terminal (`jk.claude.session`, `jk.claude.config`, `jk.claude.mcp`) so `hc-resume` can restore the conversation, reports to the core how to start it again (OSC 7577; not for factory terminals or `claude -p`), and `jk.notes=accept` so other agents can `agent-note` it; no-op outside a core terminal (`HC_TERMINAL_ID` unset) |

### Software-factory hooks

Five events call the `factory` CLI (software-factory repo) for sessions `rd` spawned: `SessionStart`,
`UserPromptSubmit`, `Stop`, `StopFailure` (no matcher: every error type; the server tells a rate limit from the rest)
and `SessionEnd`. Each runs

```sh
[ -n "$FACTORY_SESSION" ] && command -v factory >/dev/null && factory hook <event>; exit 0
```

with `<event>` = `session-start`, `user-prompt-submit`, `stop`, `stop-failure`, `session-end`.
`rd work` sets `FACTORY_SESSION=<agent name>` at spawn (`docs/remote-dev.md`), so without it nothing runs and
the owner's own sessions never see the hooks; without `factory` on `PATH`, or when it fails, the command still
exits 0, so a session is never blocked. The source is the software-factory repo,
`integrations/claude-code/hooks.json` (the contract lives in that directory's README); this repo carries no copy.
`_render-settings` syncs each event's entries into the rendered `settings.json` after the template merge, via the jq
merge in the Makefile (`FACTORY_DIR`, default `~/SourceRoot/software-factory`): every entry carrying a `factory hook`
command is subtracted from every event first — an event `hooks.json` no longer has leaves nothing behind, so a dropped
event does not linger on a host that rendered the old file — then the current entries are appended, so a re-render never
duplicates them and the other hooks stay. `make setup` renders into
`~/.claude` and into every account dir in `config/claude-accounts.json` (`claude-accounts-setup` →
`_render-settings`). With `hooks.json` missing the render prints `factory hooks not installed: <path> missing` and <!-- cli-refs: ignore -->
still succeeds, without the factory hooks. The template wins on merge, so a hand-added live hook is dropped on the
next `make setup`.
`factory hook` must print nothing to stdout on `SessionStart` and `UserPromptSubmit` (stdout becomes context).
Tests: `scripts/factory-hooks.test.sh`.

Run `make hooks-test` (`bun test hooks/`) after any hook edit.

## Under OpenCode

`oc` runs the Bash dispatcher and the Write/Edit guard: `config/opencode/plugins/claude-guards.js` feeds each hook the Claude Code payload from the PreToolUse groups of `~/.claude/settings.json` and throws on a deny. A hook added to a Bash or Write|Edit matcher in the template reaches OpenCode on the next call; `claude-guards.test.ts` fails until the new hook is named there. What does not run, and why: `docs/opencode.md` §Parity.

## Debug Logs

`session-env.ts` writes structured JSONL to `~/.claude/logs/YYYY-MM-DD.jsonl`,
with a 3-day cleanup on every invocation.
`jq 'select(.event == "session_env")'` for launcher/billing context,

## Exit Codes

| Code | Meaning |
|-|-|
| 0 | Normal — session ends |
| non-zero | Hook error — shown in Claude UI |
