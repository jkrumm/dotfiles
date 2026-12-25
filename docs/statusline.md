# Claude Code Statusline

## Overview

A 2-line custom statusline rendered by `~/.claude/statusline.sh`, configured
in `~/.claude/settings.json` as:

```json
"statusLine": { "type": "command", "command": "~/.claude/statusline.sh" }
```

The script receives a JSON payload on stdin with session context and prints
2 lines to stdout. Each line becomes a separate statusline row.

## Output Format

```
MAX ME · Opus 5.5 · high | 120k/970k 12% | Σ594k | ⚡93% | 25min | iu 2/90 · me 43/17 ↺90m · ∑76%
dotfiles | * master
```

**Line 1** — Session metrics:
- Lane (`MAX`/`IU`) · model · effort — effort is stdin `.effort.level` (per-model
  since 2.1.251, so `settings.json`'s `effortLevel` is not what runs); `·no-think`
  when `.thinking.enabled` is false
- Context: `{used}k/{usable}k {color-coded %}` — usable = the auto-compact point (`autoCompactWindow`, 600k) or, unset, total minus a 30k buffer
- Total tokens (main loop + subagents, cache reads excluded, each model call once), formatted as `308k` or `1.2M`
- Prompt cache: `⚡{hit ratio}` from stdin `.prompt_cache`, `cold` once the TTL lapsed
- Session duration
- Accounts, one final segment (Max only): `iu 2/90 · me 41/22 ↺90m · ∑76%` — every enabled
  account as `<id> <5h%>/<wk%>` in registry order, then `∑<pool>%` (weekly use weighted by
  plan multiple, `ultra` 20 / `max` 5 (legacy `max20x` / `max5x` the same), all 1 when one is unknown; the formula of Tinycast's
  `usage/summary.ts`; only with more than one account). Numbers are coloured by the context
  thresholds (green < 50, yellow < 75, red). The session's own account is **bold** and shows
  the live `rate_limits` numbers from stdin; the others come from `usage_accounts.json` and go
  grey when their sample is over 30 min old (a window whose own sample is that old greys its figure alone), plus `✗login` when their login failed (omitted
  without figures). A single account shows `<id> 5h/wk` and no `∑`. The own 5h reset countdown
  ` ↺90m` follows the own entry only while line 1 stays within 130 visible columns (typical
  line: about 105 with it). `⚠ claude.ai login` (fallback fetch failed) stays as its own segment.
  A mode mark follows the id (`me2↓ 4/0`): drain ↓, reserve ◆, paused ‖; normal shows none. The routing reason (`CLAUDE_ACCOUNT_REASON`) and any pace hint are not rendered.

**Line 2** — Location:
- CWD: the last path segment (`~` at home), no worktree prefix
- Git branch + status: `✓` clean, `*` dirty, `!!` merge conflicts

### Accounts segment (files only)

The render reads `usage_accounts.json` for the other accounts and the pool, and never spawns `claude-account` or touches the network. On Max, a background step in `scripts/statusline.sh` (`_refresh_accounts`) rewrites that file at most once a minute (`usage_accounts.stamp`), from `claude-account usage --json` and `claude-account status --json`, each bounded to 20 s and replaced atomically; a failed read keeps the last good file.

Per account: `plan`, `freshness` (`fresh` up to 10 min, `aging` up to 30 min, `stale` beyond, `none` without a sample), `sampled_at`, `auth_ok`, `enabled`, and per window `value` (the last known figure), `value_resets_at_epoch` and `age_s`. `utilization` is the figure only while that window's own sample is at most 30 min old, otherwise null. Per account `mode` and `forecast` come from `status --json` (absent when that read fails; the mark above comes from `mode`). A window whose reset has passed counts as 0; a missing or unreadable file means no extras, no error. `CLAUDE_SL_DIR` relocates the render caches (test seam, `scripts/statusline.test.sh`, run by `make claude-launcher-test`).

## Context Color Coding

| Usage | Color |
|-|-|
| < 50% of usable | Green |
| 50–74% | Yellow |
| ≥ 75% | Red |

"Usable" = `autoCompactWindow` (env `CLAUDE_CODE_AUTO_COMPACT_WINDOW` wins) when below the model window, else `context_window_size - 30000`.

## Usage Stats Implementation

**Primary: stdin `.rate_limits`** (`five_hour`/`seven_day` → `used_percentage`,
`resets_at` epoch seconds). Max sessions only, and only from the first API
response on. Every render that has them also reports them to the agent-workflows host with
`agw quota-report` (throttled to once a minute per account via `/tmp/claude_sl/usage_push_<dir>.stamp`,
fire-and-forget; a silent no-op without `agw`, e.g. on the MacBook) — that is what keeps the host's quota view fed. The same throttled render also records a
per-account sample (`claude-account record`, account = registry id resolved from
`CLAUDE_CONFIG_DIR`, unset → `iu`) into `~/.cache/claude-accounts/<id>.sample.json`
(`docs/claude-accounts.md`). An `IU`/`ME` badge after the auth mode shows only when
more than one account is enabled.

**Fallback until then: the own row of `usage_accounts.json`.** Before the first API response the session reads its own row: `auth_ok: false` shows `⚠ claude.ai login`, and `utilization` gives the figures (none while the window's sample is over 30 min old or missing). An unresolved session reads the default account's row. No separate script, no `uv`, no spawn in the render: the refresh above fills the file, on every Max render once its stamp is over 60 s old.

- The usage endpoint is **rate-limited** (per-token 429s within a few requests/min), which is why only
  `claude-account refresh` calls it, under its budget and claim; the statusline never does.

## Cost

A render with nothing new starts two processes: the `jq` pass and one `stat` of the transcripts. The rest is shell builtins.

- Token totals: `tokens_<session>.json` in the render cache dir, one per session, keeps per transcript file the size seen, the bytes summed, their tokens and the last counted `message.id`. Claude Code writes one line per content block and repeats the call's usage on each, so a call counts once; a line that sums to 0 is left out first, and a line without an id always counts. A render reads only what a file gained, and only whole lines: a line still being written waits for its newline. A file that shrank is read from byte 0. A ledger untouched for a day is removed, with the temp files of killed renders (hourly background `find` over the names the script writes; `usage_accounts.json` stays).
- Git: one `git status --porcelain=v2 --branch` per worktree, reused for 5 s (`git_<cwd>` in the cache dir), with `GIT_OPTIONAL_LOCKS=0`, so a render never takes the index lock.
- The accounts refresh and the quota feed stay throttled to once a minute and run in the background. The feed uses the cached account id and asks `claude-account` again only without one or once it is over an hour old.

## Known Gotchas

- `grep -c` on macOS exits 1 when there are no matches, which can corrupt
  arithmetic via `|| echo 0` producing double output. Fixed with `${var:-0}` fallback.
- Script must end with `exit 0` — otherwise the last command's exit code
  leaks out and Claude Code may suppress the statusline display.
- stdin, settings.json, usage_accounts.json and the session's token ledger go through **one** `jq` pass,
  joined on `\x1f`, not tab: tab is IFS whitespace, so `read` would collapse an empty field and
  shift the rest. And never `.field // default` on a boolean — jq's `//` treats `false` as missing.
- Detached HEAD shows `HEAD`, and an unborn branch shows `HEAD` too, as the old `rev-parse` did.
