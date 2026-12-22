# OpenCode — the third lane

`oc` = OpenCode (the local inference gateway on the mini, IU direct on the MacBook), re-added 2026-09-23 after
the 2026-09-04 subtraction because AGENTS.md made it a zero-maintenance reader
of the same instructions. It loads `<repo>/AGENTS.md` (nested lazily),
`~/.claude/CLAUDE.md` (natively on build 2.6.3: measured once in the first request on 2026-12-18) and every skill natively; the always-on rules come from
`instructions` in `config/opencode/opencode.json` — list only global rules
without `paths:`; the per-repo `.claude/rules/*.md` glob is a known tradeoff
(OpenCode ignores `paths:`, so a repo's lazy rules load on every turn there).
Adding an always-on global rule means adding it to that list too. `@imports`
do **not** resolve there.
Creds resolve per call. `_oc_env` (claude.zsh) reads the `oc=` line of
`~/.agent-workflows/data/door-tokens` first: present (the mini) → that token and
`http://127.0.0.1:7794/anthropic` as base — the local inference gateway, same
paths as IU, which spends Claude credit first and records every request; absent
(the MacBook has no such file) → the Keychain IU creds, IU direct, the
only working path there until a tailnet door exists. The token is read with zsh
builtins, never on an argv. Matrix: `docs/agents-md.md`.

Three providers: `iu` = `@ai-sdk/openai-compatible` (Chat Completions) on
`{env:IU_OPENAI_BASE}` (`oc` derives it from the Anthropic base, `/anthropic` →
`/openai/v1`), declared with no rows (`oc-lead` reads its headers); `iu-responses` = `@ai-sdk/openai` (the **Responses** wire) on the
same base, carrying every GPT id — they are Responses-only for agent loops
(reasoning items must survive tool calls), so `-m iu-responses/<gpt id>` (ids: `agw routes`), not
`iu/…`; and `iu-anthropic` = the Anthropic route for Claude ids (`claude-haiku-5-5`, its only model). Names and the
wire split follow agent-workflows' route table (`wire` per route). **This file's rows are
hand-written and can drift from it** — `agw routes` owns ids, limits and rates; re-check there
before editing a row. The file declares only the rows the config uses: the `model` key, `agents.title.model`, and the rows `config/opencode/lead-tiers.json` and `scripts/opencode-agents.py` (`OPEN_SEAT`) name. `agw routes` lists the rest; an ad-hoc `oc -m <provider/id>` for another id needs its row added first. The default model is the `model` key in `config/opencode/opencode.json`
(GPT-6.2 Sol on `iu-responses` at low since 2026-12-02, Argo's combined-index pick: above Terra medium at a leaner index;
DeepSeek flash spent several times the tokens for less intelligence);
`iu-responses` holds the GPT rows it declares (`agw routes` lists the ids) — context windows, prices and `reasoningEffort` variants
come from **modelpick** (`GET /api/efficiency` on `:7727`, shown on Argo `/models`;
`metric_snapshot` for the frontier ids), so re-check there before editing a row.
`agents.title.model` (a cheap `iu-responses` id, set in `config/opencode/opencode.json`; v1's `small_model` still loads) is for title/summary generation. On `iu`,
`reasoningEffort` reaches the model (`--variant max|none`, default `high`) and prompt
caching works (95–98% hits in real episodes). Headless `opencode run` auto-**rejects**
any `ask` permission and that ends the session — workers must set every prompting
permission to `allow`/`deny` (`deny` returns an error and the run continues).
`--pure` hangs; don't use it. Concurrent starts can hit `database is locked` on the
shared `opencode.db` — retry (a factory lead has its own database file, §A factory lead). agent-workflows' agent steps are NOT on this lane: its OpenCode host drives its own
server over HTTP, configured by that process (`packages/opencode-host` in agent-workflows).

**Parity with Claude Code (2026-10-04, guards 2026-11-22).** Same tools, same shell and write guards, same agents. The hooks own each policy; a plugin feeds the hook the Claude Code payload and turns a deny into a thrown error, so there is one policy per guard, never a copy. Fail closed everywhere: under `permission: allow` the guards are the only stop, so a crash, a non-zero exit, a timeout (10 s, or the hook's `timeout`), unparsable output or an unreadable `~/.claude/settings.json` blocks the call.

| Runs under OpenCode | How |
|-|-|
| `bash-guard` (`protect-branches`, `docker-makefile`, `broad-kill-guard`, `review-bypass-guard`, `herdr-core-guard`, `launchd-env-guard`, `test-slot` in one process) | `plugins/claude-guards.js`: every `shell` call as `Bash`, and `write`, `edit` and `patch` (one run per touched file) as `Write`/`Edit`, which only `herdr-core-guard` covers. The hooks run in parallel, as in Claude Code. `test-slot`'s `updatedInput` replaces the shell command (`make check` becomes `factory slot run …`, verified live). A shell `workdir` is the hooks' cwd |
| a project's edit hooks | `plugins/claude-hooks.js` (below) |

The guard list is not written down in the plugin: it is the PreToolUse groups of the live `~/.claude/settings.json` (rendered from `config/settings.template.json`) whose matcher covers `Bash`, `Write` or `Edit`, minus `nested-agents` (it only injects context). A guard added to the template reaches OpenCode on the next call; `claude-guards.test.ts` fails when the template's Bash or Write/Edit lists gain a hook it has not been told about. The cost is one parallel round of seven `bun` processes per shell call. The last measurement, with six, was about 160 ms median in process (60–250 ms) on the loaded mini, under the 300 ms line for a single process; seven is not re-measured.

| Not under OpenCode | Why |
|-|-|
| `web-fetch-route` | a route to `agw web read` / `agw web search`, not a guard |
| `model-discipline`, `iu-model-guard` | they judge Claude Code's Agent tool and prompt; `opencode.json` declares no Opus or Fable id |
| `nested-agents`, SessionStart/End, UserPromptSubmit, `permission-allow` | context injection and session plumbing, not stops; `permission: allow` replaces the permission prompt |
| session-env guards | the hooks run with the shared service's environment, not the session's, so `review-bypass-guard` (keyed on `FACTORY_SESSION`) and `test-slot`'s `FACTORY_SLOT_ACTIVE` check see none of it. a factory lead started by `oc-lead` runs a private server (`--standalone`), whose shell tool and hooks do see the session's environment (§A factory lead); `oc` stays on the shared service |

Agents: `agent/{implementer,verifier,browser,reviewer}.md` are rendered from `agents/` (frontmatter differs; a Claude `model` alias maps through `OPEN_SEAT` in `scripts/opencode-agents.py`, haiku → Terra low, sonnet → Sol low, opus → Sol medium, so a subagent does not inherit the lead's model;
body is verbatim, so `browser` carries the playwright-cli and `chrome-devtools` CLI instructions for the shared Chrome; `review-verifier`, `Explore`, `general-purpose` and `writer` are Claude Code only and skipped via `SKIP` in the script; `reviewer` is rendered read-only (no `agent` tool; bash, edit, write and patch denied by name; a note that `review-verifier` is absent) on the sonnet rung, Sol low, so an OpenCode lead's review runs in a second context on a stronger model than its own, through the `task` tool as the review skill says). Instructions are the four always-on rules plus the repo's own `.claude/rules/*.md` — every lazy rule
(`code-style`, `typescript`, `dockerfile`, `elysia`, `visx-charts`, `makefile-conventions`) is **not** listed
because OpenCode ignores `paths:` and would load them on every turn of every repo;
a repo that wants one ships it in its own `.claude/rules/`.

**What OpenCode loads from a repo (2026-11-21, v2.0.32).** Loaded: `AGENTS.md` (nested ones lazily), `.claude/skills`, `.claude/rules/*.md` (the `instructions` glob, `paths:` ignored) and, through `plugins/claude-hooks.js`, the edit hooks in `.claude/settings.json`. Not loaded: `@imports`, `.claude/agents`, `settings.local.json`, and every project hook outside file edits (Stop, SessionStart, UserPromptSubmit, Bash and other PreToolUse/PostToolUse matchers). The user-level guards in `~/.claude/settings.json` are a separate path: `plugins/claude-guards.js` (Parity paragraph above). A basalt-ui app's `.basalt/hook.mjs` `post-edit` and `pre-edit` therefore run under `oc`; its `stop` re-check does not (`basalt-ui lint` is the end-of-turn gate there). `.claude/settings.json` is read from the project directory only, not a parent.

**Under `oc-lead` (2026-12-18, the pinned build 2.6.3).** A factory worktree sits under its repo, so OpenCode's project discovery loaded the parent checkout's `AGENTS.md` beside the worktree's: the first request held the root heading twice. `OPENCODE_DISABLE_PROJECT_CONFIG=1` (exported by `oc-lead`) makes it once. The worktree's `AGENTS.md`, `.claude/rules/*.md` and `.claude/skills` are named as absolute `instructions` and `skills.paths` entries, because the switch also drops project skills. Measured with `scripts/opencode-guard-probe.ts --read <path> --dump-request <file>`: root heading 2 to 1, rules and the three project skills unchanged, and the nested `AGENTS.md` of a read file's directory still loads once after the read.

`claude-hooks.js` runs a project's `command` hooks around OpenCode's `edit`, `write` and `patch` (the patch tool, `{patchText}` input; one run per touched file, tool name `Edit` or `Write`; a deleted file is skipped after the call). Each runs with `CLAUDE_PROJECT_DIR` set, the project as cwd and the event JSON on stdin (`hook_event_name`, `tool_name`, `tool_input.file_path` made absolute, `cwd`, `session_id`), the shape Claude Code sends. A PostToolUse hook that exits 2 has its stderr appended to the tool result as a text part, so the model reads it in the same turn. A PreToolUse hook that exits 2 denies the call: `execute.before` can block, a throw is the tool's error. The JSON forms (`permissionDecision: "deny"`, `decision: "block"`) work too; any other exit is a silent non-blocking error, as in Claude Code. The matcher is Claude Code's, anchored (`Edit|Write|MultiEdit`); `timeout` defaults to 60 s. A project with no `.claude/settings.json` or no hooks costs one `stat` per tool call; the file is re-read only when its mtime moves. A broken `settings.json` means no hooks, never a blocked edit.

**The plugin API, as it is on 2.0.32 (verified live, not from the docs).** A plugin file default-exports `{ id, setup(ctx) }`; the v1 shape (a named export returning `"tool.execute.before"` hooks) fails with `Plugin must export a default definition` and nothing else says so (the service log, `~/.local/share/opencode/log`, has it). Tool hooks are `ctx.tool.hook("execute.before" | "execute.after", cb)`; the event carries `tool`, `sessionID`, `id`, `input` and, after, `status` and a mutable `result.content` (text parts). The shared service holds one plugin instance per project: `ctx.location.directory` is that project. Tool names and inputs differ from v1: `write` takes `{path, content}`, `edit` `{path, oldString, newString}`, the shell tool is `shell` (not `bash`), and `path` is relative to the project. `claude-guards.js` uses the v2 shape (`claude-guards.test.ts` loads it through a stand-in context). Session hooks are `ctx.session.hook("context", cb)` (also `compaction`, `generate`): the event carries `model` (`.id`), `system` (an array of `{type: "text", text}`) and `messages` (`{role, content: [{type: "text", text}]}`), changes apply to that request only. An `execute.before` hook may replace `event.input` (`claude-guards.js` does, for `test-slot`). The service resolves a plugin path once: a plugin file that did not exist when it first looked stays "Cannot find module" (service log) until `opencode service restart`, so restart it after a deploy that adds or renames a plugin (safe when `opencode api GET /api/session/active` is empty).

**OpenCode under `rd` (retired 2026-10-24):** `rd` no longer starts OpenCode — Herdr work is Max-only. The old terminal setup evaluated `_oc_env` (claude.zsh) first so `IU_*`
is in its shell without touching argv. Default model is the `model` key in `config/opencode/opencode.json`.


**The shared service needs the credentials too (2026-10-14).** OpenCode v2 attaches `oc` and
`opencode run` to one per-user background service (`opencode serve --service`) that is started
*without* the pane's environment, so every `{env:IU_*}` placeholder resolved empty there and the
first message failed with `Route.model(openai-compatible-chat) requires an endpoint baseURL`.
`_oc_env` now ends by running `scripts/opencode-service-env.sh`, which merges `IU_KEY`,
`IU_OPENAI_BASE` and `IU_ANTHROPIC_BASE` into the service's own
`~/.config/opencode/service.json` (`env` map, mode 0600, local — that directory is not the
symlinked `config/opencode`) and restarts the service when a value changed and no session is
running. Values travel by environment only; `opencode service set env K V` would put the key
on argv. Re-running is a no-op. agent-workflows' agent steps do not depend on this: they run on
its own OpenCode server (`packages/opencode-host` in agent-workflows).

**Telemetry resource attributes (issue 2076).** The same service map carries
`OTEL_RESOURCE_ATTRIBUTES=service.namespace=opencode,deployment.environment.name=prod,host.name=<mini|macbook>`,
because the exporter lives in that service, not in the pane. `host.name` comes from the secrets
backend marker (`cache` = mini, `op` = MacBook) and is omitted when the marker is missing or is neither value. A value
already in `service.json` is only overwritten by a launch; the service picks it up on its next restart,
which `opencode-service-env.sh` does when idle. The contract is vps `docs/observability.md`.

**One OpenCode build on the machine (2026-10-15).** Homebrew's `opencode` is uninstalled (it
lagged the npm releases and a `brew upgrade` once broke every agent run). `~/.local/bin/opencode`
links to agent-workflows' `scripts/opencode` shim (`make install-opencode` there), which execs the pinned
npm build under `~/.local/share/agent-workflows/opencode-bin/current` — the same binary agw's server runs. `oc`,
agent terminals in herdr-core and the shared per-user service
(`opencode service restart` after a pin bump) therefore all run one version. A pin bump: first run `make opencode-guard-probe ARGS="--bin <new build>"` against the new build, before `current` moves; a non-zero exit stops the bump (a plugin that never loads removes every guard in silence). Then:
bump `OPENCODE_VERSION` (`packages/opencode-host/src/server.ts`) in agent-workflows, then `make install-opencode` in its
main checkout (never from a linked worktree) and `make deploy`.
The first start on a new version shows a one-time release-notes dialog that swallows the terminal's
initial prompt — press Enter once, then `rd say` it again.

**No MCP server is wired in** (the last, `chrome-devtools`, went with Issue 1615: the browser path is the `browser` agent and its CLI
tools). OpenCode reaches everything like Claude Code does: the `agw` CLI. External skills load natively from `~/.claude/skills`, so `/review` and friends resolve to real tools on the mini.

**Yolo is the default here, deliberately** — `permission: "allow"` (normalized by v2 into an allow-all `permissions` rule), so `oc`
never stops to ask. It is also what makes the lane usable headlessly: `run`
**ends the session** on an `ask` rather than prompting, so a worker with a
leftover `ask` rule is not slow, it is broken. This is the one config file
agent-workflows does *not* share — its OpenCode host sets its own permissions in its own server config, so
widening this one cannot loosen an agw step.

**Config is two files, and the split is enforced.** `opencode.json` is
`additionalProperties: false`, so `theme` there is a `ConfigInvalidError` — and
`tui-migrate.ts` silently *moves* a `theme`/`keybinds`/`tui` key into a sibling
`tui.json` instead, which is how a hand-written `theme` vanishes rather than
fails. TUI keys go in `tui.json`; themes are `themes/*.json`, globbed with
`symlink: true` (hence the dir symlink) and parsed with strict `JSON.parse` —
**no comments in a theme file**, unlike every other config here.

**One theme, both modes.** `one-zinc.json` holds the Ghostty palette as `defs`
(`d*`/`l*` = dark/light, ANSI-indexed so it stays auditable against
`config/ghostty/themes/one-zinc-*`), each token a `{dark, light}` pair — so
`/theme`'s Dark/Light/Auto toggle switches the whole UI, and opencode persists
that pick, so it **overrides** `tui.json` on later launches. Panels invert
(lighter than the dark bg, darker than the light one): on a near-white surface a
lifted panel is invisible and a white one glares — why this repo never uses
`#ffffff`.

**It follows the system appearance — via the same push Claude Code uses.** The
dual mode only selects when opencode hears the terminal's mode; an unattached
herdr-core terminal answers fixed dark colours and pushes nothing on a switch, so it sat dark forever. opentui ignores the
`CSI ?997;Nn` report on its own — it only re-queries, and then needs **both** the
OSC 11 (background) and OSC 10 (foreground) answers to infer a mode, so sending
OSC 11 alone (the old form) still left it dark. `scripts/claude-appearance.sh`
sends all three to every `claude` **and** `opencode` terminal (raw input over `terminal.attach`), and `oc` replays it into
its own terminal at 0.4 s — early enough to beat opencode's first paint, unlike the
old 3 s send. The push applies both locally (this machine's own core terminals run
opencode too) and on the mini. A `/theme` Dark/Light/Auto pick still persists into
`theme_mode_lock` and wins, so leave it on **Auto** to follow the host.

**A missing `opencode.json` is a silent failure, not an error** — 2026-09-30: the
symlink was gone, `opencode.jsonc` held only `$schema`, and opencode started
happily with no model, no provider, no rules. `make status` lists all three
opencode links for exactly this; run it when `oc` looks unconfigured.

**v2 schema (2026-10-14).** `opencode.json` uses the v2 keys (`providers` with `package`/`settings`, model `cost.cache.read`, variants as an array, `agents.title`). The `providers` block is hand-maintained against `agw routes` and holds only the rows the config uses. `iu-anthropic` (Haiku 5.5, native `/anthropic` leg) appends `/v1` to the `IU_ANTHROPIC_BASE` that `_oc_env` exports.

## Prompt cache history (gpt-6.2-sol)

2026-12-03: OpenCode 2.0.32 sent the system prompt as the Responses `instructions` field, which the upstream never cached for `gpt-6.2-sol` (about 17K tokens billed uncached every turn). A workaround plugin moved it into a leading developer message until the upstream fix.
2.3.2 (18 November, upstream changelog): OpenCode sends the system prompt as a leading developer message on every Responses route, cached from the second step on.
2026-12-18: measured on the installed build, v2.6.3, with no workaround plugin: the second turn of one session read 18,389 tokens from cache (threshold 10,000).
2026-12-18: `plugins/sol-cache.js` deleted; the 2026-12-03 measurement table is in this file's git history.

## A factory lead

A factory lead may run on OpenCode on an open model through the gateway; every other agent session stays on the
subscriptions (`docs/agent-platform.md`). The factory's profile starts it with one executable, a plain bash script on
PATH (`make setup` links `~/.local/bin/oc-lead`), because herdr-core starts a program by argv and `oc` is a zsh function:

```
oc-lead --tier open --effort high --session ses_<id> "<prompt>"
```

It reads the `oc` door token as `_oc_env` does (the token never rides an argv; no token means exit 69, so the mini only),
then execs `opencode --standalone --auto --session <id> --prompt <prompt>`. `--standalone` is the point: the private
server's shell tool and hooks inherit the terminal's environment (`FACTORY_SESSION`, `FACTORY_ROLE`, PATH), which the shared
service never does. `--session` creates the session when unknown and continues it when known, so a restart resumes with the
same line; OpenCode requires the id to start with `ses`. Exit codes: 64 usage, 66 a plugin directory missing, 69 no token.

**A start on an unavailable model.** `oc-lead` starts a new lead session that hit one a second time, on a fresh database. A slow start can send the `--prompt` on OpenCode's default model; `disabled_providers` refuses it, the log says `SessionRunnerModel.ModelUnavailableError: Model unavailable: opencode/big-pickle`, and the lead sits idle. The session database keeps that model, so restarting on it leaves the prompt unsent and logs nothing.

`oc-lead` watches `opencode.log` for 30 s for this session's `ModelUnavailableError`. On a match it SIGKILLs the TUI and its server (an orderly exit would report the session as ended to the factory), renames the database to `<session>.db.failed` and starts once more at the same path, where transcript and resume find it. A second failure is not retried. Only new sessions are watched; a resume is exec'd as before, keeping its model and history. For that first attempt the launcher stays as OpenCode's parent, re-executed without `FACTORY_SESSION`, because the factory counts a tagged parent's children as the lead's running work. OpenCode still gets `FACTORY_SESSION`.

The interactive start has no `--model` flag, so `oc-lead` sets everything through `OPENCODE_CONFIG_CONTENT` (never written to disk):

| What | How |
|-|-|
| Model | `--tier` maps through `config/opencode/lead-tiers.json`, the one place. The words follow the Claude role ladder (since 2026-12-02): `open-light` is the light rung, Terra `medium` at the factory's `high` (`open`, the word the factory sends until Issue 4402, is the same row); `open-lead` is Sol `low`, `open-strong` Sol `medium` (the why is in the file's `_` and modelpick's `docs/decisions/agent-gateway-tiers.md` §2026-12-02); the row names the model. An unknown word exits 64 and lists the words. Re-check modelpick before editing the row; a test fails when the model is not a row of `opencode.json` |
| Effort | `--effort` becomes the row's `reasoningEffort` through the tier's `efforts` map (the factory's `high` is the rung's effort; a word lower or higher moves one step). A `variant` key in the config does not reach the session on 2.0.32; the setting does (checked against a capture server) |
| Attribution | `x-agw-session` (`FACTORY_SESSION`) and `x-agw-project` (the repo behind the worktree) on every request of `iu`, `iu-responses` and `iu-anthropic`; the gateway's record then carries both. No header when `FACTORY_SESSION` is unset |
| Providers | `disabled_providers: ["opencode"]`: an id the config lacks fails instead of reaching OpenCode's free route with the whole system prompt |
| Plugins | each directory of `OC_LEAD_PLUGINS` (colon-separated) loads as a plugin, beside the global guards |
| Instructions, skills | the worktree's `AGENTS.md`, `.claude/rules/*.md` and `.claude/skills` by absolute path, with `OPENCODE_DISABLE_PROJECT_CONFIG=1` (project discovery off): the parent checkout's `AGENTS.md` is not loaded beside the worktree's |
| Database | `OPENCODE_DB` is `<OC_LEAD_DB_DIR, default ~/.local/share/opencode/lead>/<session>.db`: no `database is locked` between concurrent leads, and a resume finds its history by the same id |

Verified on the mini: a TUI session started through it under `FACTORY_SESSION=probe` printed `probe` from the shell tool, and
the gateway's record has rows with `lane_detail.caller = oc`, `session = probe` and the repo. What the factory's
profile still has to supply (hooks into the factory, notes, cost reads, the reviewer step) is in the spike's Report,
`factory plan show software-factory` row `ren-opencode-by-hand`. `scripts/oc-lead.test.sh` (`make oc-lead-test`) covers
the argv, the gateway variables, the database path, the config and that no token is on an argv.
