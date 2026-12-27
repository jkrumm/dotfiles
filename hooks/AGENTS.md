# hooks

Hooks are symlinked live into `~/.claude/hooks/`, so a change applies on the next tool call with no install step. Run `make hooks-test` (`bun test hooks/`) after any edit, and pass it before you push: the Bash guards fail closed, so a crash that escapes one stops every shell until it is repaired with the Edit tool. The map of every hook: `docs/hooks.md`.

The Bash and Write|Edit guards also run under OpenCode (`config/opencode/plugins/claude-guards.js`, `docs/opencode.md` §Parity): they must keep reading the Claude Code payload on stdin and answering with `hookSpecificOutput` (`permissionDecision: "deny"` or `updatedInput`), and a hook that crashes blocks the call there.

## bash-guard

`hooks/bash-guard.ts` is the only Bash entry in the settings: it calls each guard's `check()` in order, in one process. A new Bash guard joins its list, never the matcher. A guard's `check()` returns its deny reason and never exits the process (`process.exit` would skip every later guard). `make hooks-test` runs the guards' process tests through their own entry and again through the dispatcher.

## broad-kill-guard

`hooks/broad-kill-guard.ts` denies pattern kills (`pkill -f`, `killall`, `kill` fed by `pgrep` or `ps`) because they reach other agents' sessions, and a literal PID or process group that sits in another agent's process tree (a claude, opencode or codex above it that is not the caller's). On the shared OpenCode service (`oc`) one server is above every session, so there `OPENCODE_SESSION_ID` in the target's environment decides; macOS withholds that of Apple's own binaries, which pass. Kill by pid, and only what the session started. It also denies an unbounded CPU burner (an empty `while :; do :; done`, `yes >/dev/null`) with no `timeout` in front of it or of the `sh -c` that runs it (a loop that script backgrounds needs its own, or a `wait`): a loop with no timeout kept a host at load 185 when its cleanup was refused (2026-12-20). Bound it with `timeout N`.

## herdr-core-guard

`hooks/herdr-core-guard.ts` denies, in every session, restarting, stopping, updating or starting the core (`hc server restart|stop|start`, `hc update`, `hc machine update`, `launchctl` on its label, `make herdr-core-{setup,teardown,clean-restart}`), reboot, shutdown and halt, killing herdr-core, writing anything at `~/.local/bin/{hc,herdr-core}` (Write, Edit, a redirection, `cp`, `ln`, …), and `make herdr-core-update` with a `FORCE=` assignment, `MAKEFLAGS`/`MFLAGS`, or a make argument that could carry FORCE once dequoted. The one update path is `make herdr-core-update`, which an agent may run in a quiet window (`docs/incident-2026-11-13-mini-panic.md`).

## launchd-env-guard

`hooks/launchd-env-guard.ts` denies `launchctl setenv`: it sets the variable for every job and process of the login session, so a test's dead proxy blacked out every Uptime Kuma heartbeat (2026-11-17). Give the variable to the test's own child (`HTTPS_PROXY=… <cmd>`); `unsetenv` and `getenv` pass.

## nested-agents

`hooks/nested-agents.ts` hands an agent that edits or writes a file the nested `AGENTS.md` files of that directory (Claude Code loads them only on a Read), once per session and subagent, at most about 9,500 bytes a call. It never denies a call itself; its 60 s settings timeout is the only way it refuses one (a hook that does not finish in time).

## review-bypass-guard

`hooks/review-bypass-guard.ts` denies review bypasses in factory sessions (`FACTORY_SESSION`); the owner does those by hand:

- `gh pr merge --admin`, except on the owner's `ADMIN_MERGE_REPOS`. The repo is the one the command names or, when it names none, the one the cwd's remotes name. A `cd`, `GH_REPO`, `GH_HOST` or `GIT_*` in the command is denied with a hint to name the repo.
- `gh api` merge, ruleset and branch-protection writes.
- The GitHub config sync is allowed but runs tighten-only in a factory session (`scripts/github-config.sh` forces it): a lead runs `make github-config` itself when a repo joins `config/pr-required-repos.json` or a ruleset or rule is added, and it applies on its own. Anything beyond the plain call in that command (an env edit, `FACTORY_SESSION`, a variable, quote, glob or chain) is denied: run `make -C <dir> github-config` as its own call (`DRY_RUN=1`, `GITHUB_OWNER=`, `> log 2>&1`, `; echo rc=$?` may go with it).
- A loosening (a repo leaves the list, a rule, approval or check dropped, enforcement lowered, a bypass actor added) or a state it cannot compare is skipped with exit 3: the lead raises an Errand for the owner's `make github-config`, and never edits the list or the script around it.

## Debug logs

`hooks/session-env.ts` writes structured JSONL to `~/.claude/logs/YYYY-MM-DD.jsonl`, cleaned after 3 days. Filter with `jq 'select(.event == "session_env")'`.
