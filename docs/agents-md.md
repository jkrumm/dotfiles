# AGENTS.md as the shared instruction file

One instruction file per directory that Claude Code and OpenCode both read,
without losing anything Claude Code has today. Proven 2026-09-23 on Claude Code
2.1.280, OpenCode 1.18.30 with a canary repo (a unique marker per
file, each agent asked which markers are in its context), plus an interactive
`/memory` check in a core terminal.

## The pattern

```
AGENTS.md            ← all content, tool-neutral, no @imports
sub/AGENTS.md        ← nested content
.claude/rules/*.md   ← unchanged
.claude/skills/*/    ← unchanged
```

**AGENTS.md is the only per-repo instruction file.** No `CLAUDE.md`, root or
nested: any `CLAUDE.md` in cwd or above suppresses Claude Code's direct
AGENTS.md reading (root and nested alike). That includes `CLAUDE.local.md` —
**never commit one**, and keep personal notes out of repo roots (`sc-note.md` is
gitignored for that reason).

What belongs in the root file, what goes to a nested one, and the byte budgets: `rules/writing-for-agents.md`; the
measurements behind them: `docs/writing-for-agents.md`.

Global: `~/.claude/CLAUDE.md` stays as is — Claude and OpenCode both load it (OpenCode natively on build 2.6.3, measured once on 2026-12-18).
OpenCode gets the rules through `instructions` globs in its global config.

## When AGENTS.md does not load

Claude Code reads AGENTS.md only while the cached feature flag `tengu_agents_md_mod` is true in the config dir's
`.claude.json` (measured 2026-10-10 on 2.1.296: a cold `CLAUDE_CONFIG_DIR` loads the global CLAUDE.md only). Every lane here
runs on a warm config dir; the heartbeat's `check_agents_md_flag` WARNs when the flag in `~/.claude.json` flips.
A new lane with its own config dir must
either copy `cachedGrowthBookFeatures` or keep a `CLAUDE.md` → `@AGENTS.md` shim
for its repos. OpenCode reads AGENTS.md natively and never depended on
this.

Hooks: `InstructionsLoaded` does not fire for directly-read AGENTS.md. None is in
use today.

## Permissions in checked-in settings

A repo's checked-in `.claude/settings.json` carries **no `ask` rules**. An `ask`
rule still prompts under `--dangerously-skip-permissions`, so it stalls every
unattended agent (push, glab) with nobody to answer. Hard stops go in `deny`;
personal prompts belong in the untracked `settings.local.json`. Swept
2026-10-10: no SourceRoot repo had any.

## Measured matrix

| Source | Claude (all lanes) | OpenCode |
|-|-|-|
| root AGENTS.md | yes | yes |
| `@imports` inside AGENTS.md | no (not needed — none in use) | **no** |
| nested `sub/AGENTS.md` | yes (2.1.296, no CLAUDE.md anywhere) | yes, lazily |
| nested `sub/AGENTS.md` reached by an Edit or a Write | yes, Claude only, via `hooks/nested-agents.ts` (canary 2026-12-20: Read, Edit and Write each got it; a Bash `cat` and the REPL `file()` did not) | not measured |
| `.claude/rules/*.md` | yes (`paths:` honoured) | only via `instructions` glob — loaded always, `paths:` ignored |
| `.claude/skills/` + `~/.claude/skills/` | yes | yes, natively (symlinks fine) |
| global | `~/.claude/CLAUDE.md` | `~/.claude/CLAUDE.md` (natively on build 2.6.3: measured once on 2026-12-18) |
| subagents | `general-purpose`/`implementer` see it; `Explore` skips project instructions (as with CLAUDE.md today) | — |

## OpenCode global config (the rules half)

Verified with `OPENCODE_CONFIG`; relative globs resolve from subdirectories too.
List only the always-on global rules — a `paths:`-scoped rule would load on
every turn.

```json
{
  "$schema": "https://opencode.ai/config.json",
  "instructions": [
    ".claude/rules/*.md",
    "~/.claude/rules/attribution.md", "~/.claude/rules/clis.md",
    "~/.claude/rules/research-first.md", "~/.claude/rules/security.md"
  ]
}
```

Provider wiring: `config/opencode/opencode.json` (`providers.<id>.package`, `settings.baseURL`, `settings.apiKey`). Host and key are
`{env:IU_*}` placeholders, which keeps them out of git; `_oc_env` in `config/zsh/claude.zsh` fills them (the local gateway on the
mini, IU direct on the MacBook). Models and default: `docs/opencode.md`.

## Repo contract — how agents learn a repo

**This section is the authority** (rationale: `docs/agent-platform.md`). Every
repo with a runtime ships four Make targets and four AGENTS.md sections, so no
central component (agent-workflows, Hermes) holds per-repo knowledge.

| Make target | Contract |
|-|-|
| `make check` | all local validation; non-zero on failure; no side effects |
| `make deploy` | ships the merged default branch; CI-deployed repos print `deployed by CI on push` and exit 0; self-hosting repos (agent-workflows, hermes-agent) roll back to the previous commit if their own health check fails |
| `make verify` | probes production; exit 0 = live and healthy |
| `make logs` | bounded tail of production logs, then exits |

Aliases and thin wrappers around existing scripts are fine; the names are the
interface. AGENTS.md carries exactly these sections, in this order, among its own:

| Section | Holds |
|-|-|
| `## Validate` | what `make check` runs, and anything it does not cover |
| `## Deploy` | how the default branch ships (CI, RollHook, `make deploy`) and the rollback story |
| `## Verify & Monitor` | the **full** health URL, the Kuma monitor name, the OTel `service.name` |
| `## Gotchas` | the traps every task in the repo can meet, inside the root file's 12,000 bytes; a trap of one directory goes to that directory's `AGENTS.md`, a feature's design to `docs/` (`rules/writing-for-agents.md`) |

Repos without a runtime (`brain`, `kobo-mods`, `dotfiles-private`) need `check`
only, and only if trivial. A signal is routed to a repo by its own label (Kuma
tag, OTel `service.name`, GitHub repo); the fallback is triage reading candidate
repos' `## Verify & Monitor`. Never put hostnames or secrets in these sections
for repos that are public (`rules/security.md`).

## Rules per repo

1. Content lives in `AGENTS.md`, root and nested. Never add a `CLAUDE.md` or
   `CLAUDE.local.md` to a repo.
2. No `@path` imports (OpenCode ignores them). A design-system file gets a
   plain pointer in AGENTS.md ("read `DESIGN.md` before UI work").
3. Wording: say "agents", not "Claude", where the fact is tool-neutral. Skill
   names (`/review`, `/commit`) stay — OpenCode loads the same skills.
4. Exception: `basalt-ui/packages/basalt-ui/AGENTS.md` ships in the
   NPM package; maintainer-only content must not land in it.
5. Keep `.claude/rules` and `.claude/skills` where they are.
6. basalt-ui's managed `<!-- basalt:begin -->` block is placed in **AGENTS.md**
   (basalt-ui ≥ the Wave 11 release); the CLI migrates an old CLAUDE.md block out.

## Reproduce

Canary repo: `AGENTS.md`, an `@import`, `sub/AGENTS.md`, `.claude/rules/poc.md`,
`.claude/skills/poc-skill/`, each carrying a `CANARY-*` marker. Ask with no
tools: "list every `CANARY-[A-Z-]+` string in your context". Cold lane:
`CLAUDE_CONFIG_DIR=$(mktemp -d)` + the IU `ANTHROPIC_BASE_URL`/`AUTH_TOKEN`.
Nested: ask the agent to Read `sub/x.txt` first. OpenCode: `opencode debug skill`
lists discovered skills; `opencode run -m <model> '<prompt>'`.
