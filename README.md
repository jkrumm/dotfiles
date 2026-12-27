# dotfiles

Source of truth for Johannes's Claude Code setup and machine bootstrap. Config
files live here and are symlinked outward — `~/.zshrc`, `~/.gitconfig`,
`~/.claude/` hooks/scripts/skills/rules all point into this repo. Edit at
either end; git always sees the change here.

## Two machines

The Mac mini is the always-on dev host — agents run there and outlive any
client. The MacBook is a thin client: the Herdr app shows the mini's
herdr-core terminals over ssh, `rd` puts work on the mini with no terminal
needed at all. Full model, including the way back to the MacBook and the
secrets/access split between the two: `docs/architecture.md`.

## Bootstrap

```bash
git clone git@github.com:jkrumm/dotfiles.git ~/SourceRoot/dotfiles
cd ~/SourceRoot/dotfiles
make setup              # idempotent — safe to re-run after any change
```

`make setup` handles: symlinks, Homebrew tools (from `Brewfile`), 1Password
auth, Keychain API-key caching, `settings.json` merge.

After `git clone`, set up the new mini in this order:

1. Run `make secrets-backend-cache` and do the age-key step it prints before step 2.
2. Run `make setup`. It skips `claude-account` and its poller until a factory release exists.
3. Run `make herdr-core-setup remote-access git-headless`.
4. Deploy `software-factory`, then run `make setup` again.
5. Run `make devhost-health-setup lock-at-boot-setup obsidian-autostart brain-backup-setup brain-web-refresh-setup kuma-door-setup`.

## Everyday commands

| Command | Does |
|-|-|
| `make setup` | Converge this machine onto the tracked config. Idempotent. |
| `make status` | Read-only snapshot of this machine's state. |
| `make doctor` | Read-only health check — self-routes: on the MacBook it also runs the mini's doctor over ssh. |
| `make theme` | Apply the terminal/prompt theme and reload live. |

Machine-specific setup (remote access, battery limiter, backups, etc.) is
opt-in per target — see `docs/make-targets.md` for the full list.

## Layout

```text
dotfiles/
├── config/          global.CLAUDE.md, zshrc, zsh modules, gitconfig, ghostty, Caddyfile
├── scripts/         setup/health/maintenance scripts invoked by Makefile targets
├── skills/          Global Claude Code skills (→ ~/.claude/skills/)
├── .claude/skills/  Per-repo skills, committed here (e.g. iu-endpoint)
├── rules/           Global rules (→ ~/.claude/rules/)
├── agents/          Global subagents (→ ~/.claude/agents/), e.g. @implementer
├── hooks/           SessionStart/PreToolUse hooks (→ ~/.claude/hooks/)
├── docs/            Architecture, remote-dev, homebrew, theme, devhost-health
└── Makefile         Bootstrap + every idempotent setup/maintenance target
```

## Full reference

`AGENTS.md` is the source of truth for everything else: workspaces, machine
reach, secrets strategy, and skill routing. Loaded automatically in every
Claude Code session; read it directly for anything this file doesn't cover.
