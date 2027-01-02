# Symlink map

What links where, and what is rendered or copied instead. Edit at either end of a symlink; git sees the change in the repo. `make status` checks the main links, not every row (`rd`, `hl`, `jobrun` and most other `~/.local/bin` tools are not covered); `make setup` relinks them, except the herdr rows (`make herdr-core-setup`, `make herdr-app-setup`) and `paper` on the mini (Argo's deploy).

| File here | Live path | Notes |
|-|-|-|
| `hooks/`, `skills/`, `agents/`, `rules/`, output styles, global CLAUDE.md, settings | a lead container's `~/.claude` and account dir | **Copied**, not linked: `scripts/lead-bundle.sh <out-dir> --factory <checkout>`, minus what needs the mini |
| `config/global.CLAUDE.md` | `~/.claude/CLAUDE.md` | Global instructions (single source — no per-workspace layer). Claude Code and OpenCode both load it; the per-repo file is `AGENTS.md` alone, no `CLAUDE.md` — `docs/agents-md.md` |
| `config/zshrc` | `~/.zshrc` | Thin loader — sources all modules in conf.d |
| `config/zsh/*.zsh` | `~/.zsh/conf.d/` (dir symlink) | aliases, brew, claude, claude-auth, git, keybindings, path, prompt, remote-dev, secrets, secrets-cache, ssh-agent, tools |
| `config/gitconfig{,-personal,-work}` | `~/.gitconfig*` | `includeIf` per workspace; 1Password commit signing |
| `config/bunfig.toml` | `~/.bunfig.toml` | Supply-chain `minimumReleaseAge` cooldown (Bun is every SourceRoot repo's package manager) |
| `config/npmrc` | `etc/npmrc` of every Node install (Homebrew, each fnm version); `NPM_CONFIG_GLOBALCONFIG` from zsh | npm runs no lifecycle scripts, and a 3-day release cooldown; global so Bun does not read it (the file says why). `~/.npmrc` holds tokens and is not managed |
| `config/gitignore_global` | `~/.gitignore_global` | sc-note.md, CLAUDE.local.md |
| `config/starship.toml` | `~/.config/starship.toml` | Prompt. ANSI color names, never hex, so it follows the light/dark switch |
| `config/opencode/opencode.json` | `~/.config/opencode/opencode.json` | The **file** only — the dir holds opencode's plugin `node_modules`. Rules via `instructions`, IU provider via `{env:IU_*}`, yolo via `permission` |
| `config/opencode/tui.json` | `~/.config/opencode/tui.json` | TUI-only keys. `theme` lives **here**, not in `opencode.json` |
| `config/opencode/themes/` | `~/.config/opencode/themes/` (dir symlink) | `one-zinc.json` — the dark/light palette shared with Ghostty + the Herdr app |
| `config/opencode/plugins/claude-hooks.js` | `~/.config/opencode/plugins/` (the **file**) | Runs a repo's `.claude/settings.json` Pre/PostToolUse command hooks after OpenCode's edit, write and patch (`docs/opencode.md`) |
| `config/opencode/plugins/claude-guards.js` | `~/.config/opencode/plugins/` (the **file**) | Feeds every shell, write, edit and patch call to the PreToolUse guards of `~/.claude/settings.json` (for a shell call `bash-guard`, which runs the seven Bash guards); a deny is a thrown error (`docs/opencode.md`) |
| `agents/*.md` | `~/.config/opencode/agent/*.md` — **rendered**, not linked | `scripts/opencode-agents.py` rewrites Claude's frontmatter (OpenCode rejects `tools: A, B` and `color: green`, and one bad file fails the whole config) |
| `config/herdr-app/` | `~/.config/herdr-app/` (per item, by `make herdr-app-setup`) | Layout `jk`, mods, themes `one-zinc-*`, `groups.json` (sidebar folders, one line per repo); link per item, never the dir (it holds the app's shipped mods) |
| `config/herdr-core/config.toml` | `~/.config/herdr-core/config.toml` | Core settings (`restore_screen`); linked by `make herdr-core-setup`, read at the next core start |
| `config/ghostty/config` | `~/.config/ghostty/config` | The one terminal config. Themes under `config/ghostty/themes/` are **copied**, not symlinked (Ghostty theme names are exact filenames) |
| `config/Caddyfile` | `$(brew --prefix)/etc/Caddyfile` | Local HTTPS proxy + the single app registry — edit here, then `make caddy-tailnet` on the mini (a plain reload leaves the tailnet door missing) or `caddy reload --config "$(brew --prefix)/etc/Caddyfile"` on the MacBook |
| `config/pr-required-repos.json` | `~/.claude/pr-required-repos.json` | Source of truth for PR-required repos — read by `protect-branches.ts` **and** `scripts/github-config.sh` |
| `rules/` | `~/.claude/rules/` (dir symlink) | All global rules. No `paths:` frontmatter → always on; with `paths:` → lazy. `make context-load` lists which rules are always on. |
| `agents/` | `~/.claude/agents/` (dir symlink) | Global subagents — `implementer.md`, `verifier.md`, `browser.md` (playwright-cli plus the `chrome-devtools` CLI; no MCP), `Explore.md` and `general-purpose.md` (replace the built-ins; the Explore one inherits the caller's model otherwise), `writer.md` (sonnet, read-only, called by the prose skill), and the read-only `reviewer.md` + `review-verifier.md` that `/review` calls (`Agent(type)` restrictions are ignored in subagents, so "spawn only review-verifier" is prose). Frontmatter carries `model`/`effort`/`color`/`permissionMode`. |
| `config/output-styles/` | `~/.claude/output-styles/` (dir symlink) | `Direct.md`, activated by `outputStyle` in settings.json |
| `skills/{name}/` | `~/.claude/skills/{name}/` | **Global skills** — load in every session, symlinked individually |
| `hooks/*.ts` except tests, one link each (`_setup-hooks` in the Makefile: a new hook needs its line) | `~/.claude/hooks/` | Live symlinks — an edit applies on the next tool call; what each does: `docs/hooks.md` (`web-fetch-route`: `docs/opencode.md`) |
| `config/settings.template.json` | merged into `~/.claude/settings.json` | Never edit the live file (`config/AGENTS.md` §settings.json merge) |
| `scripts/statusline.sh` | `~/.claude/` | Statusline; a render reads caches that `claude-account` refreshes in the background — `docs/statusline.md` |
| `scripts/shared-chrome.ts` | `~/.local/bin/shared-chrome` | `ensure`/`devtools`/`status`/`stop` for the one headless Chrome behind `/browse` (and the one chrome-devtools daemon on it); its supervisor is `com.jkrumm.shared-chrome` (`make shared-chrome-setup`, in `make setup`) |
| `scripts/secrets-run` | `~/.local/bin/secrets-run` | Drop-in `op` shim (`AGENTS.md` §Secrets, `scripts/AGENTS.md` §Secrets) |
| `scripts/remote-dev.sh` | `~/.local/bin/rd` | Place work on the mini — `rd work\|agents\|read\|say` (`AGENTS.md` §Machines & remote dev) |
| `scripts/epos-vpn-ask-hook.sh` | `~/.config/epos-vpn/ask-hook.sh` (mini only, `_setup-epos-vpn-ask-hook`) | The `VPN_ASK_HUMAN` hook of epos-tool-athena's VPN supervisor: a needed Okta login goes to `ask-human` (`--key epos-vpn-okta`). The epos repo ships no hook. Its gitignored `.env.local` on the mini holds `VPN_DISPLAY=none` and `VPN_ASK_HUMAN=~/.config/epos-vpn/ask-hook.sh` |
| `scripts/ask-human-local.sh` | `~/.local/bin/ask-human` | Queue / push a request that needs a present human; `ask-human.sh` on the mini, the dialog local on the MacBook (`docs/remote-dev.md` §human-queue) |
| `scripts/macbook-file.sh` | `~/.local/bin/macbook-file` | List, fetch and drop files on the MacBook from the mini (`docs/remote-dev.md` §Files) |
| `scripts/rollhook.sh` | `~/.local/bin/rollhook` | The RollHook CLI launcher: tokens through `secrets-run`, the pinned binary from `scripts/rollhook-install.sh` in `~/.local/libexec/rollhook` (skill `rollhook`) |
| `scripts/mac-guest.sh` | `~/.local/bin/mac-guest` | A GUI check in a throwaway macOS guest (`docs/mac-guest.md`) |
| `scripts/agent-note.sh` | `~/.local/bin/agent-note` | Agent to agent across the mini and the MacBook (`docs/remote-dev.md` §Agent notes) |
| `scripts/forklift-zed` | `~/.local/bin/forklift-zed` | ForkLift's "Open in Zed" tool: a local path opens in Zed, a path on an SFTP connection over Zed's SSH remoting (`docs/macbook.md` §ForkLift) |
| `apps/paper/bin/paper` of `argo` (mini: of the live Argo release, linked by Argo's deploy; MacBook: of the `~/SourceRoot/argo` checkout, cloned or fast-forwarded by `scripts/paper-link.sh`) | `~/.local/bin/paper` | The scanner, printer and document-inbox CLI on both Macs (`make paper-link` on the MacBook, a no-op for the link on the mini); on the MacBook `~/.config/paper/config.json` sets `host` to the mini. Retires the old `~/.local/bin/print` link (`rules/clis.md`, skill `documents`) |
| `scripts/oc-lead` | `~/.local/bin/oc-lead` | Starts a factory lead on OpenCode, one executable for herdr-core (`docs/opencode.md` §A factory lead) |
| `scripts/keyprobe.py` | `~/.local/bin/keyprobe` | Raw-byte key probe — the only unambiguous test that Caps-Lock-as-Hyper works. Run it in a **bare** terminal. |
| `skills/img/scripts/imgcli` | `~/.local/bin/imgcli` | `/img` CLI |
| `scripts/runner-mode.sh` | `~/.local/bin/runner-mode` | MacBook only (`make runner-mode-setup`): the MacBook as a factory test runner (`docs/macbook.md` §Runner mode) |
| `scripts/hl` | `~/.local/bin/hl` | HomeLab files over S3 — rclone with an env-defined `homelab:` remote + `presign`/`mount`; key per machine (`docs/storage.md` §HomeLab files) |
| `scripts/cargo-target-seed.sh` | `~/.local/bin/cargo-target-seed` | The one warm-cargo-`target/` tool for every Rust repo (`key`/`clone`/`build`/`jobs`; seeds under `~/cache/<repo>/seed`; the touch rule lives only here) — `docs/cargo-target-seed.md` |
| `~/.software-factory/current/packages/accounts/bin/claude-account.ts` (mini) · `~/.local/share/claude-account/claude-account` (MacBook, `scripts/claude-account-sync.sh`) | `~/.local/bin/claude-account` | The factory's accounts package: account picker + quota cache over the registry (`make claude-account-link`); `claude-account expiry` says when each login ends — `docs/claude-accounts.md` §Package |
| `config/claude-accounts.json` | `~/.config/claude-accounts/registry.json` | The owner's account registry, at the path the package reads (both machines); `make claude-accounts-setup` builds the extra account dirs; `make claude-accounts-verify` (in `make doctor`) and `make claude-accounts-e2e` prove routing + attribution; the hourly keepalive agent keeps logins alive — `docs/claude-accounts.md` §Operate |
| `scripts/claude-relogin.sh` (+ `claude-login-browser.sh`) | `~/.local/bin/claude-relogin` | One-click re-login on the machine that owns the credential: `claude-relogin <id> [--machine mini\|macbook] [--ask] [--visible] [--dry-run]`; the owner only approves in the account's browser (never automated) — `docs/claude-accounts.md` §Re-login |
| `scripts/jobrun.ts` · `scripts/lib/jobs-grade.ts` | `~/.local/bin/jobrun` · `~/.local/bin/jobs-grade` | bun/TS job recorder and the only job-grading logic (`docs/background-jobs.md` §Pattern; alerts in `docs/ops-signals.md`); `make jobs-test`; the 300 s `com.jkrumm.jobrun-canary` is the chain probe; the dotfiles jobs run under `jobrun` in their plists |
| `scripts/wakeup.sh` | `~/.wakeup` | sleepwatcher hook — `caddy reload`, Colima socket heal, `jobs-grade --notify` 2 min after wake (staleness judged against awake time) and `claude-account health --wake` after 30 s |

**Not symlinked:** `~/.ssh/config` (copied from `config/ssh_config` — colima
appends its own `Include`; all four hosts are MagicDNS short names, so it installs
identically on a headless machine, no secret and no `op` call) ·
`config/tinycast/defaults.json` (applied to Tinycast's defaults domain by
`scripts/tinycast-config.py`, never on the mini; live wins, `make tinycast-check`) ·
`~/.claude/settings.json` (merged, `config/AGENTS.md`) · `~/.gitconfig-headless` (written only
by `make git-headless` on the mini) · `scripts/doctor.sh` (invoked by `make
doctor`).

**Per-repo skills** are committed, not symlinked, and load only inside their repo.
This repo ships one: `.claude/skills/iu-endpoint/` — validates the IU unified
endpoint and diffs the live catalog against `models.txt`.
