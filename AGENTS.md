# dotfiles — Agent Instructions

This file stays under 12,000 bytes (`make context-load` measures it). A new fact goes where `rules/writing-for-agents.md` puts it, almost never here.

## What this repo is

The source of truth for Johannes's Claude Code setup and both Macs' bootstrap. Everything is symlinked outward: edit at either end, git sees the change here, so commit here after every edit. What links where, and what is rendered or copied instead: `docs/symlink-map.md`.

The MacBook (`iumac`) is a thin client: editing, the Herdr app, biometric 1Password, a few Mac-only apps and repos. The Mac mini is the always-on dev host (agents, LaunchAgents, dev servers), reached through the Herdr app and `rd`.

`docs/architecture.md` is the map of every machine, repo, launchd job, inbound door and secrets flow. Anything that runs on a machine appears there, or `scripts/architecture-check.sh` (run by `make doctor`) exits 1.

A nested `AGENTS.md` loads when you Read a file in its directory. On Claude Code an Edit or a Write there gets it from a hook; a shell command gets nothing. Read the one for a directory before you change anything in it: `hooks/`, `scripts/`, `config/`, `config/mini/`, `config/postgres/`, `config/zsh/`, `colima/`, `kuma-door/`, `skills/`.

## Validate

`make check` runs every target in `CHECK_SERIAL` (four at a time, `CHECK_JOBS`) and `CHECK_SLOW` whose recorded inputs changed since its last green run (`ALL=1`: all; `docs/check-selection.md`) and stops at the first red one; the next run puts the suites that were red, then those named like a changed file, then the quickest rest, first (order only). Every suite in `CHECK_ALWAYS` (Makefile) runs every time, unchanged inputs or not. All are hermetic except two of those: `mini-registry-lint`, which fails on a clash with another repo's `mini-services.yaml`, and `cli-refs`, which asks the installed CLIs for `--help` and fails on a quoted command or flag they lack, on a `rules/clis.md` row whose CLI or list command is gone, and on a skill's injected `!` command that fails with or without its CLI. Mark a deliberate historical mention `<!-- cli-refs: ignore -->`. `make -k check` lists all failures; `make check-linux` is the subset CI runs, and `make check` runs it too as the factory's step `linux` (`project.yaml`, `scripts/check-linux.sh`).

- Run a check as the bare `make <target>`: a slot name typed by hand is no step of `project.yaml`.
- After any edit to `hooks/`, run `make hooks-test`.
- After any edit to `scripts/secrets-run`, run the full guardrail in §Secrets.
- The repo contract for `AGENTS.md` sections: `docs/agents-md.md`.

## Deploy

`make deploy` is `make setup`: idempotent, run it on both machines from the main checkout (`setup` and every `*-setup` refuse inside a linked worktree: the LaunchAgent plists and host links would embed the worktree path). Nothing deploys from CI (it only runs `make check-linux`) and there is no release: a merged commit is live once symlinked. Every make target: `make help`, `docs/make-targets.md`.

## Verify & Monitor

`make verify` is `make doctor` with host conditions and other leads' drift as WARN, so it fails only on what a change to this repo can break; `make doctor` fails all of it. `make logs` prints a bounded log tail. This repo runs no service and has no health URL; `jobrun` exports as `service.name` `jobrun` (`docs/background-jobs.md` §Telemetry). Kuma: `MacMini Dev Host - Push` (liveness: tailnet, sshd, core socket; mini only) and `MacMini Secret Seed - Push` (8-day mtime). Detail: `docs/devhost-health.md`.

## Gotchas

- Edit symlinked files at either end, but never the live `~/.claude/settings.json`: it is merged from `config/settings.template.json` (`config/AGENTS.md`).
- A new always-on rule also goes into `config/opencode/opencode.json` `instructions`.
- Logs go to `~/Library/Logs/<name>.{log,err}`, never `/tmp`: macOS sweeps `/tmp` and launchd opens a log once, so a sweep silently loses the output (`docs/background-jobs.md` §Agent logs).
- `op read` and `op run` hang on the mini: use `secrets-run`.

## Machines & remote dev

Agents run on the mini and outlive the MacBook. The stack is Tailscale (reach), herdr-core (persistence, the Herdr app is its UI) and Caddy (service exposure); no layer substitutes for another. Detail: `docs/remote-dev.md`, `docs/herdr-core.md`, skill `/herdr`.

- Never run `ssh mini 'claude …'` and never start a core from ssh. The Max credential lives in the login keychain, which ssh cannot reach: claude comes up `Not logged in`, falls back to API billing, and still looks healthy. `rd work` spawns through the launchd core to avoid this.
- The core is updated only by `make herdr-core-update`: an agent may run it in a quiet window, never with `FORCE=1`, and never on the core its own session runs in (a MacBook session updates the mini with `hc run --on mini`). A core restart or a kill of the core keeps the terminals; a reboot or the death of the holder loses them. `hooks/herdr-core-guard.ts` denies every other restart, stop or update.
- Choose the Claude account on the command (`CLAUDE_CONFIG_DIR`, unset means `iu`), never by inheritance: a core's env is every terminal's env and `hc run` forwards nothing.
- Commands take a repo name, never a path; the host resolves it.
- An agent reaches an agent on the other machine with `agent-note <mini|macbook>:<terminal> "<text>"` (reply the same way), never by asking the owner to carry it: skill `/herdr`, `docs/remote-dev.md` §Agent notes. `ask-human` works from a MacBook session too.
- A file dropped on the MacBook goes into its `~/Inbox/mini` or a named folder: `macbook-file put`, `docs/remote-dev.md` §Files.
- `ssh -t iumac` opens a shell on the MacBook.
- Work that needs a present human (biometric `op`, Touch ID, a physical action, an ACL push): `ask-human ask "…" [--cmd … | --need secret|hands|place]`, which pushes a dialog to the MacBook. Detail: `docs/remote-dev.md` §human-queue.
- Work for another repo goes through `factory issue new` (skill `factory`); an edit in this tree goes to `@implementer`.

## Secrets

Two 1Password accounts: `tkrumm` (personal, `~/SourceRoot/`) and `careerpartner` (work, `~/IuRoot/`). Always pass `--account`; `op_account_for_cwd` and `op_run` in `config/zsh/secrets.zsh` resolve it from the cwd. `secrets-run` is a drop-in `op` shim whose backend differs per machine (`~/.config/secrets/backend`, injected each session by `hooks/machine-role.ts`): `op` on the MacBook, a SOPS+age cache on the mini. A personal ref that cache lacks, in a vault of `headless.refs`, is read once through the mini's 1Password service account and kept; any other miss fails closed and names why.

```bash
secrets-run read op://vault/item/field
secrets-run run [--env-file=<tpl>]... -- <cmd>
printf '%s\n' "$value" | secrets-run put op://vault/item/field    # or --generate; --replace overwrites
```

- Never export `ANTHROPIC_API_KEY`: Claude Code then bills API credits instead of the Max subscription.
- A secret that does not exist yet: `secrets-run put` creates the item or field (stdin or `--generate`, never argv, exit 3 when a value is already there); the work account, a vault outside `headless.refs` and one `service-account.grants` cuts to `read` or `none` stay an Errand for the owner.
- A ref the cache lacks: a personal one needs nothing (the first `secrets-run read` fetches and keeps it); a work-account ref, or one the service account cannot read: `make secrets-reseal-request`, never a hand-written ask. The seed, reseal rules and 1Password traps: `scripts/AGENTS.md` §Secrets.
- Any edit to `scripts/secrets-run` is the sole secret path on the mini, so it takes `make secrets-test`, `make secrets-lint` (shellcheck), `design.md` and `security-review.md` updated in the same change, and an adversarial `/review`.
- The data half (`headless.refs`, the encrypted cache, `.sops.yaml`, ACL and serve declarations) lives in `~/SourceRoot/dotfiles-private`. Operations: skill `/secrets`.

## Claude Code launchers

`config/zsh/claude.zsh`. An open shell keeps what it loaded at startup: `source ~/.zshrc` after an edit.

- `c` / `ch`: Opus on the Max subscription, effort medium / high. `cs`: Sonnet medium. `cf`: Fable medium, on the account every other pick holds back. Bare `claude` picks the account with `claude-account pick`.
- `oc`: OpenCode, through the inference gateway on the mini (IU direct on the MacBook).
- The full table, `CLAUDE_ACCOUNT_PICKED`, the orchestrator principal and the token fallback: `config/zsh/AGENTS.md`. Model-choice rationale: `brain/wiki/engineering/model-routing.md`.

## Host topics

Each row holds the rule that applies before you read the file.

| Working on | Rule | Read |
|-|-|-|
| Caddy, `.test` doors, tailnet ACL, OpenCode config | `config/Caddyfile` is the one app registry; `make caddy-dns-build` after any `brew upgrade caddy`, which reverts the DNS module silently | `config/AGENTS.md` |
| A job, container or door on the mini | Register it in the same commit as its plist; `make mini-ps` and `make doctor` fail on a breach | `config/mini/AGENTS.md`, `rules/run-on-mini.md`, skill `mini-service` |
| Colima | The mini runs no Docker VM: stopped is normal, only `make colima-start` starts it, never `brew services` | `colima/AGENTS.md` |
| Postgres | The mini's one bare Homebrew server, never Docker; `make pg-plan` / `make pg-apply` (`--config` for another server) | `config/postgres/AGENTS.md`, `docs/postgres.md` |
| Brewfile | Edit it by hand; `make brew-diff` shows what is missing; auto-upgrade stays off | `docs/homebrew.md` |
| Heartbeat, drift, boot posture | The doctor and heartbeat are read-only views; `pmset -a autorestart 1` must stay on, its absence is silent | `docs/devhost-health.md`, `docs/make-targets.md` |
| The Kuma door | Monitors are generated, never hand-edited | `kuma-door/AGENTS.md` |
| MacBook-only jobs (opbackup, battery, db-tunnel, smb-keepalive) | They cost every mini agent context for no benefit, so they stay out of mini docs | `docs/macbook.md` |
| Disk, external volume, storage, HomeLab files (`hl`) | Never format or erase the external drive; one home per data class; the budget is `config/mini/disk-budget.yaml`, an over-cap row files a signal on its owner | `docs/disk.md`, `docs/external-ssd.md`, `docs/storage.md` |
| Theme | Zinc `#1f1f23` / `#f2f2f5`, never black or white; `make theme` | `docs/theme.md` |
| Obsidian on the mini | It must keep running, or `/brain` and Hermes lose their door | `docs/brain-access.md` |
| MCP servers | None at user scope: each costs an `npx` and `node` pair in every session; the browser is `shared-chrome` | `docs/browser.md` §MCP servers |
| Host waste | `make host-waste-check` WARNs only | `docs/host-waste.md` |
| Hooks, debug logs | Hooks apply on the next tool call; `make hooks-test` | `hooks/AGENTS.md` |
